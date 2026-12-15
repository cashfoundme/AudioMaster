"""Private, read-only audio catalogue; editable release metadata is separate from files."""
import hashlib
from difflib import SequenceMatcher
from bisect import bisect_left, bisect_right
import json
import math
import os
import re
import stat
import shutil
import subprocess
import tempfile
import threading
import time
import unicodedata
import uuid
from pathlib import Path

AUDIO = {".wav", ".flac", ".mp3", ".m4a", ".aac", ".aiff", ".aif", ".ogg", ".opus", ".alac", ".wma"}
MAX_AUDIO = 512 * 1024 * 1024
MAX_FILES = 5000
MAX_RELEASES = 200
MAX_COVER = 48 * 1024  # base64-encoded thumbnail, not original photo


class CatalogueError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def atomic_json(path, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=path.parent)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(value, f, ensure_ascii=False, allow_nan=False)
            f.flush()
            os.fsync(f.fileno())
        os.replace(temp, path)
    finally:
        Path(temp).unlink(missing_ok=True)


def title_forms(value, artist=""):
    """Retain alternate mix/version qualifiers; strip only known packaging noise."""
    stem = unicodedata.normalize("NFKC", str(value)).casefold().strip()
    stem = re.sub(r"\.(?:wav|flac|mp3|m4a|aac|aiff?|ogg|opus|alac|wma)$", "", stem)
    stem = re.sub(r"(?:[\s_-]+(?:mastered|from[\s_-]+(?:m4a|mp3|wav|flac|aac|aiff?|ogg|opus)|converted))+$", "", stem)
    stem = re.sub(r"\s*[([]\s*prod(?:uced by|\.?\s+by|\.?)\s+[^)\]]+[)\]]", "", stem)
    stem = re.sub(r"\s+prod\.?\s+.+$", "", stem)
    parts = re.split(r"\s+[–—-]\s+", stem)
    # Channel/uploader and artist prefixes are common in downloaded files.
    variants = [stem]
    if len(parts) >= 3:
        variants.append(" - ".join(parts[2:]))
    if len(parts) >= 2:
        variants.append(" - ".join(parts[1:]))
        if artist and parts[0].strip() == artist.casefold().strip():
            variants.append(" - ".join(parts[1:]))
    return {''.join(c for c in x if c.isalnum()) for x in variants if any(c.isalnum() for c in x)}


def normalized(relative):
    return max(title_forms(Path(relative).name), key=len, default="")


def forms(record):
    return title_forms(record["name"], record.get("artist", "")) | title_forms(record.get("title", ""), record.get("artist", ""))


def version_markers(record):
    value = unicodedata.normalize("NFKC", record["name"]).casefold()
    return set(re.findall(r"\b(?:v\s*\d+|version\s*\d+|remix|demo|snippet|live|acoustic|instrumental|clean|explicit|sped up|slowed)\b", value.replace("_", " ")))


def compare(a, b, af, bf):
    if version_markers(a) != version_markers(b):
        return (0.85, False) if af & bf else (0.0, False)
    da, db = a.get("duration"), b.get("duration")
    duration_known = da is not None and db is not None
    close = duration_known and abs(da - db) <= max(1.0, da * .01)
    exact = af & bf
    if duration_known and not close:
        return (0.85, False) if exact else (0.0, False)
    if exact:
        return (0.99 if len(max(exact, key=len)) >= 3 or normalized(a["name"]) == normalized(b["name"]) else 0.90), close
    # Fuzzy typo matching requires measured duration and nontrivial titles.
    if not close:
        return 0.0, False
    similarity = max((SequenceMatcher(None, x, y, autojunk=False).ratio()
                      for x in af for y in bf if min(len(x), len(y)) >= 6
                      and abs(len(x)-len(y)) <= max(len(x),len(y)) * .3), default=0.0)
    return (similarity if similarity >= .82 else 0), close


def identity(kind, info, relative):
    # Inodes persist through normal same-volume renames; distinguish hardlinks.
    return hashlib.sha256(f"{kind}:{info.st_dev}:{info.st_ino}:{getattr(info, 'st_birthtime', 0)}:{relative if info.st_nlink > 1 else ''}".encode()).hexdigest()[:32]


def safe_open(root, relative):
    """Never follow a symlink, including intermediary directories."""
    parts = Path(relative).parts
    if not parts or any(p in {".", "..", "/"} for p in parts):
        raise OSError("Invalid relative path")
    flags = os.O_RDONLY | os.O_NOFOLLOW
    fd = os.open(root, flags | os.O_DIRECTORY)
    try:
        for part in parts[:-1]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
        audio = os.open(parts[-1], flags | os.O_NONBLOCK, dir_fd=fd)
        if not stat.S_ISREG(os.fstat(audio).st_mode):
            os.close(audio)
            raise OSError("Not a regular file")
        return os.fdopen(audio, "rb")
    finally:
        os.close(fd)


def probe(root, relative):
    try:
        with safe_open(root, relative) as f:
            proc = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration:format_tags=title,artist",
                                   "-of", "json", f"/dev/fd/{f.fileno()}"], pass_fds=(f.fileno(),),
                                  capture_output=True, timeout=15, check=True)
        data = json.loads(proc.stdout).get("format", {})
        duration = float(data.get("duration", 0))
        tags = {k.lower(): v for k, v in data.get("tags", {}).items()}
        return dict(duration=duration if math.isfinite(duration) and duration > 0 else None,
                    title=str(tags.get("title") or Path(relative).stem)[:240], artist=str(tags.get("artist") or "")[:240])
    except (OSError, ValueError, subprocess.SubprocessError, TypeError):
        return dict(duration=None, title=Path(relative).stem[:240], artist="")


class Catalogue:
    def __init__(self, original, mastered, state_path):
        self.roots = {"original": Path(original).expanduser().resolve(), "mastered": Path(mastered).expanduser().resolve()}
        a, b = self.roots.values()
        if a == b or a in b.parents or b in a.parents or any(p == Path.home() or p == Path("/") for p in (a, b)):
            raise ValueError("Choose two separate audio folders, not home or a parent folder")
        self.state_path = Path(state_path)
        self.lock = threading.RLock()
        self.scan_lock = threading.Lock()
        self.wake = threading.Event()
        self.stop = threading.Event()
        self.scanning = False
        self.notice = ""
        self.state = dict(revision=0, scanned_at=None, files={}, releases=[], matches={})
        if self.state_path.exists():
            self.state = json.loads(self.state_path.read_text())
        self.state.setdefault("measurements", {})
        self.state.setdefault("track_metadata", {})
        self.thread = None

    @classmethod
    def from_config(cls, config):
        config = Path(config)
        if not config.is_file():
            return None
        value = json.loads(config.read_text())
        roots = [Path(value[k]).expanduser().resolve() for k in ("original", "mastered")]
        key = hashlib.sha256(json.dumps([str(p) for p in roots]).encode()).hexdigest()[:20]
        return cls(*roots, config.parent / f"catalogue-{key}.json")

    def start(self, worker):
        def loop():
            while not self.stop.is_set():
                if worker.acquire(blocking=False):
                    worker.release()
                    self.scan(worker)
                self.wake.wait(45)
                self.wake.clear()
        self.thread = threading.Thread(target=loop, daemon=True)
        self.thread.start()

    def scan(self, worker=None):
        if not self.scan_lock.acquire(blocking=False):
            return
        with self.lock:
            self.scanning = True
            previous = dict(self.state["files"])
        try:
            found = {key: dict(item, available=False) for key, item in previous.items() if not Path(item["relative"]).name.startswith(".") and ".audiomaster-" not in item["name"]}
            notices = []
            for kind, root in self.roots.items():
                if not root.is_dir() or root.is_symlink():
                    notices.append(f"{kind.capitalize()} folder unavailable")
                    continue
                count = 0
                for folder, dirs, files in os.walk(root, followlinks=False):
                    dirs[:] = [d for d in dirs if not d.startswith(".") and not (Path(folder) / d).is_symlink()]
                    for filename in sorted(files):
                        if self.stop.is_set() or worker is not None and worker.locked():
                            # Pause indexing instead of delaying mastering. Keep last complete snapshot.
                            return
                        path = Path(folder) / filename
                        if filename.startswith(".") or ".audiomaster-" in filename or path.suffix.lower() not in AUDIO:
                            continue
                        count += 1
                        if count > MAX_FILES:
                            break
                        try:
                            info = path.lstat()
                            if not stat.S_ISREG(info.st_mode):
                                continue
                            relative = str(path.relative_to(root))
                            key = identity(kind, info, relative)
                            # iCloud dataless files and files still being written must not be opened.
                            available = (0 < info.st_size <= MAX_AUDIO and time.time() - info.st_mtime >= 2
                                         and not getattr(info, "st_flags", 0) & getattr(stat, "SF_DATALESS", 0x40000000))
                            cached = previous.get(key)
                            signature = [info.st_size, info.st_mtime_ns]
                            if cached and cached.get("signature") == signature and cached.get("duration") is not None:
                                meta = {k: cached[k] for k in ("title", "artist", "duration")}
                            else:
                                meta = probe(root, relative) if available else dict(title=path.stem[:240], artist="", duration=None)
                            found[key] = dict(id=key, kind=kind, relative=relative, name=filename, signature=signature,
                                              available=available, size=info.st_size, **meta)
                        except OSError:
                            continue
                    if count > MAX_FILES:
                        notices.append(f"{kind.capitalize()} scan limited to {MAX_FILES} files")
                        break
            with self.lock:
                self.state["files"] = found
                self.state["scanned_at"] = time.time()
                self.notice = "; ".join(notices)
                atomic_json(self.state_path, self.state)
        except (OSError, ValueError) as exc:
            with self.lock:
                self.notice = "Catalogue scan could not be saved; check the Mac folders."
            print(f"Catalogue scan: {type(exc).__name__}", flush=True)
        finally:
            with self.lock:
                self.scanning = False
            self.scan_lock.release()

    def snapshot(self):
        with self.lock:
            files = self.state["files"]
            originals = [f for f in files.values() if f["kind"] == "original"]
            masters = [f for f in files.values() if f["kind"] == "mastered" and f["available"]]
            proposed = {}
            manually_assigned = set(self.state["matches"].values())
            name_forms = {f["id"]: forms(f) for f in originals + masters}
            by_form = {}
            by_id = {m["id"]: m for m in masters}
            for m in masters:
                for form in name_forms[m["id"]]:
                    by_form.setdefault(form, set()).add(m["id"])
            timed = sorted((m["duration"], m["id"]) for m in masters if m["duration"] is not None)
            durations = [d for d, _ in timed]
            for f in originals:
                manual = self.state["matches"].get(f["id"])
                if manual is not None:
                    candidates = [files[manual]] if manual in files and files[manual]["available"] else []
                    proposed[f["id"]] = (candidates, bool(candidates))
                    continue
                ranked = []
                candidate_keys = set()
                for form in name_forms[f["id"]]:
                    candidate_keys.update(by_form.get(form, ()))
                if f["duration"] is not None:
                    d = f["duration"]
                    tolerance = max(1.0, d * .01)
                    candidate_keys.update(key for _, key in timed[bisect_left(durations, d-tolerance):bisect_right(durations, d+tolerance)])
                for key in candidate_keys:
                    m = by_id[key]
                    if m["id"] in manually_assigned:
                        continue
                    score, duration_ok = compare(f, m, name_forms[f["id"]], name_forms[m["id"]])
                    if score:
                        ranked.append((score, duration_ok, m))
                ranked.sort(key=lambda pair: (-pair[0], pair[2]["id"]))
                candidates = [m for _, _, m in ranked[:12]]
                confirmed = bool(ranked and ranked[0][1] and ranked[0][0] >= .94 and
                                 (len(ranked) == 1 or ranked[0][0] - ranked[1][0] >= .08))
                proposed[f["id"]] = (candidates, confirmed)
            counts = {}
            for candidates, ok in proposed.values():
                if ok:
                    counts[candidates[0]["id"]] = counts.get(candidates[0]["id"], 0) + 1
            rows, used = [], set()
            for f in originals:
                candidates, ok = proposed[f["id"]]
                match = candidates[0] if ok and counts[candidates[0]["id"]] == 1 else None
                if match:
                    used.add(match["id"])
                status = "unavailable" if not f["available"] else "mastered" if match else "review" if candidates else "unmastered"
                row = self.public_row(f, status, match)
                row["candidate_ids"] = [c["id"] for c in candidates]
                rows.append(row)
            rows.extend(self.public_row(f, ("counterpart" if f["id"] in used else "unassigned") if f["available"] else "unavailable", None)
                        for f in files.values() if f["kind"] == "mastered")
            for row in rows:
                metadata = self.state["track_metadata"].get(row["id"], {})
                row["title"] = metadata.get("title", row["title"])
                row["notes"] = metadata.get("notes", "")
                measured_id = row["master_id"] or row["id"]
                measured = self.state["measurements"].get(measured_id)
                if measured and files.get(measured_id, {}).get("signature") == measured.get("signature"):
                    row["measurement"] = measured["values"]
            return dict(enabled=True, scanning=self.scanning, notice=self.notice, scanned_at=self.state["scanned_at"],
                        revision=self.state["revision"], tracks=sorted(rows, key=lambda r: (r["title"].casefold(), r["id"])),
                        releases=self.state["releases"])

    @staticmethod
    def public_row(f, status, match):
        return {**{k: f[k] for k in ("id", "kind", "name", "relative", "title", "artist", "duration", "available")},
                "status": status, "master_id": match["id"] if match else None,
                "master_name": match["name"] if match else None}

    def open_audio(self, key):
        with self.lock:
            record = self.state["files"].get(key)
            if not record or not record["available"]:
                raise CatalogueError(404, "Audio unavailable")
            try:
                f = safe_open(self.roots[record["kind"]], record["relative"])
                info = os.fstat(f.fileno())
                if identity(record["kind"], info, record["relative"]) != key or [info.st_size, info.st_mtime_ns] != record["signature"]:
                    f.close()
                    raise OSError("File changed")
                return f
            except OSError:
                raise CatalogueError(409, "File changed or unavailable; refresh the catalogue")

    def archive(self, outputs):
        """Explicitly copy finished masters to the configured folder, never overwrite."""
        saved, skipped = 0, 0
        try:
            root = os.open(self.roots["mastered"], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        except OSError:
            raise CatalogueError(409, "Mastered folder unavailable")
        try:
            for source, name, values in outputs:
                if Path(name).name != name or Path(name).suffix.lower() not in AUDIO:
                    raise CatalogueError(400, "Invalid archive filename")
                temp = ".audiomaster-" + uuid.uuid4().hex
                fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=root)
                try:
                    with os.fdopen(fd, "wb") as target, source.open("rb") as audio:
                        shutil.copyfileobj(audio, target, length=1024 * 1024)
                        target.flush()
                        os.fsync(target.fileno())
                    # POSIX link publishes the complete file only if the name is unused.
                    try:
                        os.link(temp, name, src_dir_fd=root, dst_dir_fd=root, follow_symlinks=False)
                    except FileExistsError:
                        skipped += 1
                        continue
                    info = os.stat(name, dir_fd=root, follow_symlinks=False)
                    # After unlinking the temp hardlink, identity is based on the single inode.
                    os.unlink(temp, dir_fd=root)
                    info = os.stat(name, dir_fd=root, follow_symlinks=False)
                    key = identity("mastered", info, name)
                    with self.lock:
                        self.state["measurements"][key] = dict(signature=[info.st_size, info.st_mtime_ns], values=values)
                        atomic_json(self.state_path, self.state)
                    saved += 1
                finally:
                    try:
                        os.unlink(temp, dir_fd=root)
                    except FileNotFoundError:
                        pass
        finally:
            os.close(root)
            self.wake.set()
        return dict(saved=saved, skipped=skipped)

    def edit(self, data):
        if not isinstance(data, dict):
            raise CatalogueError(400, "Invalid edit")
        with self.lock:
            if data.get("revision") != self.state["revision"]:
                raise CatalogueError(409, "Catalogue changed; refresh and retry")
            # Edit a copy; failed validation or persistence leaves the prior state intact.
            draft = json.loads(json.dumps(self.state))
            releases = draft["releases"]
            lookup = {r["id"]: r for r in releases}
            action, key = data.get("action"), data.get("id")
            item = lookup.get(key) if isinstance(key, str) else None
            if action == "create":
                title, kind, parent = data.get("title"), data.get("kind"), data.get("parent")
                if not isinstance(title, str) or not title.strip() or len(title) > 120 or kind not in ("folder", "album", "ep", "single"):
                    raise CatalogueError(400, "Invalid collection")
                if parent is not None and (not isinstance(parent, str) or lookup.get(parent, {}).get("kind") != "folder"):
                    raise CatalogueError(400, "Invalid parent folder")
                if len(releases) >= MAX_RELEASES:
                    raise CatalogueError(413, "Collection limit reached")
                releases.append(dict(id=uuid.uuid4().hex, title=title.strip(), kind=kind, parent=parent,
                                     track_ids=[], cover=None))
            elif action == "match":
                original, master = data.get("original"), data.get("master")
                files = draft["files"]
                if not isinstance(original, str) or files.get(original, {}).get("kind") != "original" or (master is not None and
                    (not isinstance(master, str) or files.get(master, {}).get("kind") != "mastered")):
                    raise CatalogueError(400, "Invalid match")
                if master is None:
                    draft["matches"].pop(original, None)
                else:
                    if any(k != original and v == master for k, v in draft["matches"].items()):
                        raise CatalogueError(409, "Master already manually assigned")
                    draft["matches"][original] = master
            elif action in ("rename_track", "track_notes"):
                if not isinstance(key, str) or key not in draft["files"]:
                    raise CatalogueError(404, "Track not found")
                field = "title" if action == "rename_track" else "notes"
                value = data.get(field)
                if not isinstance(value, str) or len(value) > (240 if field == "title" else 4000) or (field == "title" and not value.strip()):
                    raise CatalogueError(400, "Invalid track metadata")
                draft["track_metadata"].setdefault(key, {})[field] = value.strip()
            elif action == "import_releases":
                imported = data.get("imports")
                if not isinstance(imported, list) or not 1 <= len(imported) <= 50:
                    raise CatalogueError(400, "Invalid release list")
                available = [r for r in self.snapshot()["tracks"] if r["available"] and r["status"] != "counterpart"]
                for entry in imported:
                    if not isinstance(entry, dict):
                        raise CatalogueError(400, "Invalid release")
                    title, kind, titles = entry.get("title"), entry.get("kind", "ep"), entry.get("tracks")
                    if not isinstance(title, str) or not title.strip() or len(title) > 120 or kind not in ("ep", "album", "single") or not isinstance(titles, list) or len(titles) > 500 or any(not isinstance(t,str) or not t.strip() or len(t)>240 for t in titles):
                        raise CatalogueError(400, "Invalid release")
                    existing = next((r for r in releases if r["title"].casefold() == title.casefold() and r["kind"] == kind), None)
                    if existing is None:
                        if len(releases) >= MAX_RELEASES:
                            raise CatalogueError(413, "Collection limit reached")
                        existing = dict(id=uuid.uuid4().hex, title=title.strip(), kind=kind, parent=None, track_ids=[], cover=None)
                        releases.append(existing)
                    ids, unresolved = [], []
                    for t in titles:
                        query = title_forms(t)
                        ranked = []
                        for r in available:
                            f = forms(r)
                            # Exact normalized title, or a very close typo. Short names
                            # require exact matches; no duration is supplied by a list.
                            if query & f:
                                score = 1.0
                            else:
                                score = max((SequenceMatcher(None,x,y,autojunk=False).ratio() for x in query for y in f if min(len(x),len(y))>=7), default=0)
                            if score >= .92:
                                ranked.append((score, r["id"]))
                        ranked.sort(reverse=True)
                        if ranked and (len(ranked)==1 or ranked[0][0]-ranked[1][0]>=.08) and ranked[0][1] not in ids:
                            ids.append(ranked[0][1])
                        else:
                            unresolved.append(t)
                    if not existing["track_ids"] or existing.get("imported_order") == existing["track_ids"]:
                        existing["track_ids"] = ids + [key for key in existing["track_ids"] if key not in ids]
                        existing["imported_order"] = list(existing["track_ids"])
                    else:
                        existing["track_ids"] = list(dict.fromkeys(existing["track_ids"] + ids))
                    existing["unresolved_titles"] = unresolved
            elif item is None:
                raise CatalogueError(404, "Collection not found")
            elif action == "rename":
                title = data.get("title")
                if not isinstance(title, str) or not title.strip() or len(title) > 120:
                    raise CatalogueError(400, "Invalid title")
                item["title"] = title.strip()
            elif action == "move":
                parent = data.get("parent")
                if parent is not None and (not isinstance(parent, str) or lookup.get(parent, {}).get("kind") != "folder"):
                    raise CatalogueError(400, "Invalid parent folder")
                ancestor = parent
                while ancestor is not None:
                    if ancestor == item["id"]:
                        raise CatalogueError(400, "A folder cannot contain itself")
                    ancestor = lookup[ancestor]["parent"]
                item["parent"] = parent
            elif action == "remove":
                if any(r["parent"] == item["id"] for r in releases):
                    raise CatalogueError(409, "Move nested collections before removing a folder")
                releases.remove(item)
            elif action == "tracks":
                ids = data.get("track_ids")
                if item["kind"] == "folder" or not isinstance(ids, list) or len(ids) > 500 or any(not isinstance(k, str) or k not in draft["files"] for k in ids) or len(set(ids)) != len(ids):
                    raise CatalogueError(400, "Invalid track order")
                item["track_ids"] = ids
            elif action == "cover":
                cover = data.get("cover")
                if item["kind"] == "folder" or not isinstance(cover, str) or len(cover) > MAX_COVER:
                    raise CatalogueError(400, "Invalid cover thumbnail")
                import base64, binascii
                try:
                    payload = base64.b64decode(cover, validate=True)
                except (ValueError, binascii.Error):
                    raise CatalogueError(400, "Invalid cover thumbnail")
                if not payload.startswith(b"\xff\xd8\xff") or not payload.endswith(b"\xff\xd9"):
                    raise CatalogueError(400, "Cover must be JPEG")
                item["cover"] = cover
            else:
                raise CatalogueError(400, "Unknown catalogue edit")
            draft["revision"] += 1
            atomic_json(self.state_path, draft)
            self.state = draft
            return self.snapshot()
