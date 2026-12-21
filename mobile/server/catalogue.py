"""Private, read-only audio catalogue; editable release metadata is separate from files."""
import errno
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


def display_title(value):
    title = re.sub(r"\.(wav|m4a|mp3|flac|aac|aiff?|ogg|opus|alac|wma)$", "", value, flags=re.I)
    title = re.sub(r"\s+", " ", title.replace("_", " ")).strip(" *")
    title = re.sub(r"^(?:kankan\s*[-–—]\s*)", "", title, flags=re.I)
    title = re.sub(r"(?i)(?:[ -]+(?:mastered|converted|from (?:m4a|mp3|wav|aac|flac|aiff?|ogg|opus|alac)))+$", "", title)
    title = re.sub(r"(?i)\s+[\[(]?prod\.\s+.*$", "", title)
    return title.strip() or value


def packaging_stem(value):
    """Remove only file packaging/conversion markers, preserving recording names."""
    stem = unicodedata.normalize("NFKC", str(value)).casefold().strip()
    stem = re.sub(r"\.(?:wav|flac|mp3|m4a|aac|aiff?|ogg|opus|alac|wma)$", "", stem)
    stem = stem.replace("_", " ")
    stem = re.sub(r"(?<!un)mastered", " ", stem).strip(" -")
    stem = re.sub(r"(?:[\s-]+(?:mastered|from[\s-]+(?:m4a|mp3|wav|flac|aac|aiff?|ogg|opus|alac)|converted))+$", "", stem)
    return re.sub(r"\s+", " ", stem).strip()


def compact(value):
    return "".join(c for c in value if c.isalnum())


def title_forms(value, artist=""):
    """Match underscore/dash-separated downloads, titles and producer credits."""
    stem = packaging_stem(value)
    stem = re.sub(r"\s*[([]\s*prod(?:uced by|\.?\s+by|\.?)\s+[^)\]]+[)\]]", "", stem)
    stem = re.sub(r"\s+prod\.?\s+.+$", "", stem)
    parts = re.split(r"\s+[–—-]\s+", stem)
    variants = [stem]
    if len(parts) >= 3:
        variants.append(" - ".join(parts[2:]))
    if len(parts) >= 2:
        variants.append(" - ".join(parts[1:]))
    return {compact(x) for x in variants if compact(x)}


def normalized(relative):
    return compact(packaging_stem(Path(relative).name))


def forms(record):
    name_forms = title_forms(record["name"], record.get("artist", ""))
    title = record.get("title", "")
    # Numeric track-number tags such as "1" are not reliable song titles.
    return name_forms | (title_forms(title, record.get("artist", "")) if not compact(title).isdigit() else set())


VERSION_PATTERN = r"\b(?:v\s*\d+|version\s*\d+|remix|demo|snippet|extended|edit|live|acoustic|instrumental|clean|explicit|sped up|slowed)\b"


def version_markers(record):
    # The name + metadata may contain the version even if a producer suffix was stripped.
    return {re.sub(r"\s+", "", m) for value in (record["name"], record.get("title", ""))
            for m in re.findall(VERSION_PATTERN, packaging_stem(value))}


def broad_forms(record):
    # A differently labelled version can be reviewed, but not silently paired.
    return forms(record) | title_forms(re.sub(VERSION_PATTERN, "", packaging_stem(record["name"])))


def compare(a, b, af, bf):
    da, db = a.get("duration"), b.get("duration")
    duration_known = da is not None and db is not None
    close = duration_known and abs(da - db) <= max(1.5, da * .015)
    exact = af & bf
    same_raw = normalized(a["name"]) == normalized(b["name"])
    if version_markers(a) != version_markers(b):
        return (0.85, False) if exact or broad_forms(a) & broad_forms(b) else (0.0, False)
    if duration_known and not close:
        return (0.85, False) if exact else (0.0, False)
    if exact:
        # A full packaging name is stronger than an identical tag or stripped title.
        return (1.0 if same_raw else .97 if len(max(exact, key=len)) >= 4 else .89), close
    # Download credits often follow the title without a producer tag.
    if close:
        source = re.split(r"\s+[–—-]\s+", packaging_stem(a["name"]))[-1]
        words = re.findall(r"[^\W_]+", source)
        if words and words[0] == "kankan":
            words = words[1:]
        prefix = ""
        for word in words:
            prefix += word
            if len(prefix) >= 5 and prefix in bf and not prefix.isdigit():
                return .93, True
    if not close:
        return 0.0, False
    similarity = max((SequenceMatcher(None, x, y, autojunk=False).ratio()
                      for x in af for y in bf if min(len(x), len(y)) >= 6
                      and abs(len(x)-len(y)) <= max(len(x),len(y)) * .3), default=0.0)
    return (similarity * .96 if similarity >= .82 else 0), close


def conversion_equivalent(a, b):
    """Explicit conversion variants, not arbitrary duplicate titles or recordings."""
    if not a.get("available") or not b.get("available") or version_markers(a) != version_markers(b):
        return False
    da, db = a.get("duration"), b.get("duration")
    if da is None or db is None or abs(da-db) > max(.5, da*.005):
        return False
    if normalized(a["name"]) != normalized(b["name"]) or Path(a["relative"]).parent != Path(b["relative"]).parent:
        return False
    def conversion(record):
        return re.search(r"[_ -]from[_ -](m4a|mp3|flac|wav|aac|aiff?|ogg|opus|alac)(?:\.[^.]+)?$", record["name"], re.I)
    for converted, source in ((a,b),(b,a)):
        marker = conversion(converted)
        if marker and Path(source["name"]).suffix.casefold() == "." + marker.group(1).casefold():
            return True
    return False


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
            proc = subprocess.run(["ffprobe", "-v", "error", "-protocol_whitelist", "file", "-format_whitelist", "wav,flac,mp3,mov,mp4,m4a,3gp,3g2,mj2,aac,aiff,ogg,asf", "-show_entries", "format=duration:format_tags=title,artist",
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
        self.scan_requested = 0
        self.scan_completed = 0
        self.match_requested = 0
        self.match_completed = 0
        self.cached_match_rows = None
        self.state = dict(revision=0, scanned_at=None, files={}, releases=[], matches={})
        if self.state_path.exists():
            self.state = json.loads(self.state_path.read_text())
        self.state.setdefault("measurements", {})
        self.state.setdefault("track_metadata", {})
        self.state.setdefault("root_status", {})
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

    def request_scan(self, match=False):
        with self.lock:
            self.scan_requested += 1
            if match:
                self.match_requested = self.scan_requested
            self.wake.set()
        return self.snapshot()

    def start(self, worker):
        def loop():
            while not self.stop.is_set():
                self.wake.clear()
                if not worker.locked():
                    self.scan(worker)
                with self.lock:
                    waiting = self.scan_completed < self.scan_requested
                self.wake.wait(3 if waiting else 45)
        self.thread = threading.Thread(target=loop, daemon=True)
        self.thread.start()

    def scan(self, worker=None):
        if not self.scan_lock.acquire(blocking=False):
            return
        with self.lock:
            self.scanning = True
            previous = dict(self.state["files"])
            request_id = self.scan_requested
        try:
            found = {key: dict(item, available=False, unavailable_reason="File not found in latest scan") for key, item in previous.items() if (not Path(item["relative"]).name.startswith(".") or item["relative"].endswith(".icloud")) and ".audiomaster-" not in item["name"]}
            notices = []
            root_status = {}
            for kind, root in self.roots.items():
                root_status[kind] = "complete"
                if not root.is_dir() or root.is_symlink():
                    root_status[kind] = "unavailable"
                    notices.append(f"{kind.capitalize()} folder unavailable")
                    continue
                count = 0
                def walk_error(error):
                    if isinstance(error, PermissionError):
                        notices.append(f"Allow Terminal access to the {kind} folder in Mac Privacy & Security, then refresh.")
                    root_status[kind] = "incomplete"
                for folder, dirs, files in os.walk(root, followlinks=False, onerror=walk_error):
                    dirs[:] = [d for d in dirs if not d.startswith(".") and not (Path(folder) / d).is_symlink()]
                    for filename in sorted(files):
                        if self.stop.is_set() or worker is not None and worker.locked():
                            # Pause indexing instead of delaying mastering. Keep last complete snapshot.
                            return
                        path = Path(folder) / filename
                        placeholder = filename.startswith(".") and filename.endswith(".icloud") and Path(filename[1:-7]).suffix.lower() in AUDIO
                        if not placeholder and (filename.startswith(".") or ".audiomaster-" in filename or path.suffix.lower() not in AUDIO):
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
                            reason = ("iCloud file not downloaded" if placeholder or getattr(info, "st_flags", 0) & getattr(stat, "SF_DATALESS", 0x40000000)
                                      else "Empty audio file" if info.st_size <= 0
                                      else "File exceeds audio transfer limit" if info.st_size > MAX_AUDIO
                                      else "File still being written" if time.time() - info.st_mtime < 2 else None)
                            available = reason is None
                            if available:
                                try:
                                    with safe_open(root, relative):
                                        pass
                                except OSError:
                                    available, reason = False, "File cannot be read"
                            cached = previous.get(key)
                            signature = [info.st_size, info.st_mtime_ns]
                            if available and cached and cached.get("signature") == signature and cached.get("duration") is not None:
                                meta = {k: cached[k] for k in ("title", "artist", "duration")}
                            else:
                                meta = probe(root, relative) if available else dict(title=path.stem[:240], artist="", duration=None)
                            shown_name = filename[1:-7] if placeholder else filename
                            role = "mastered" if re.search(r"(?<!un)mastered", shown_name, re.I) else kind
                            found[key] = dict(id=key, kind=role, root_kind=kind, relative=relative, name=shown_name, signature=signature,
                                              available=available, unavailable_reason=reason, size=info.st_size, **meta)
                        except OSError:
                            root_status[kind] = "incomplete"
                            continue
                    if count > MAX_FILES:
                        root_status[kind] = "incomplete"
                        notices.append(f"{kind.capitalize()} scan limited to {MAX_FILES} files")
                        break
                if root_status[kind] == "incomplete":
                    notices.append(f"{kind.capitalize()} folder scan incomplete")
                    # A provider can refuse enumeration but still allow direct reads.
                    for key, old in previous.items():
                        if old.get("root_kind", old["kind"]) != kind or key not in found or found[key]["unavailable_reason"] != "File not found in latest scan":
                            continue
                        if old["relative"].endswith(".icloud"):
                            continue
                        try:
                            with safe_open(root, old["relative"]) as stream:
                                info = os.fstat(stream.fileno())
                                if (0 < info.st_size <= MAX_AUDIO and time.time() - info.st_mtime >= 2
                                        and not getattr(info, "st_flags", 0) & getattr(stat, "SF_DATALESS", 0x40000000)
                                        and identity(kind, info, old["relative"]) == key
                                        and old["signature"] == [info.st_size, info.st_mtime_ns]):
                                    found[key] = dict(old, available=True, unavailable_reason=None)
                        except OSError:
                            pass
            for record in found.values():
                if not record["available"] and root_status.get(record.get("root_kind", record["kind"])) != "complete" and record.get("unavailable_reason") == "File not found in latest scan":
                    record["unavailable_reason"] = "Folder scan incomplete; file not verified"
            # An iCloud placeholder disappears on materialization. Do not count the
            # old placeholder as missing if its actual audio file now exists.
            local_paths = {(f["kind"], f["relative"]) for f in found.values() if f["available"]}
            with self.lock:
                assigned = {k for r in self.state["releases"] for k in r["track_ids"]}
                found = {k:f for k,f in found.items() if not (f["relative"].endswith(".icloud") and
                    (f["kind"], str(Path(f["relative"]).with_name(f["name"]))) in local_paths and k not in assigned)}
                self.state["files"] = found
                self.state["scanned_at"] = time.time()
                self.state["root_status"] = root_status
                self.cached_match_rows = None
                self.notice = "; ".join(notices)
                atomic_json(self.state_path, self.state)
                self.scan_completed = max(self.scan_completed, request_id)
                if self.match_requested <= request_id:
                    self.match_completed = self.match_requested
        except (OSError, ValueError) as exc:
            with self.lock:
                self.notice = "Catalogue scan could not be saved; check the Mac folders."
                self.state["root_status"] = {"original": "incomplete", "mastered": "incomplete"}
                self.scan_completed = max(self.scan_completed, request_id)
                if self.match_requested <= request_id:
                    self.match_completed = self.match_requested
            print(f"Catalogue scan: {type(exc).__name__}", flush=True)
        finally:
            with self.lock:
                self.scanning = False
            self.scan_lock.release()

    def snapshot(self):
        with self.lock:
            files = self.state["files"]
            cache_key = (self.state["revision"], self.state["scanned_at"])
            if self.cached_match_rows is None or self.cached_match_rows[0] != cache_key:
                self.cached_match_rows = (cache_key, self.match_rows(files))
            rows = self.cached_match_rows[1]
            return dict(enabled=True, scanning=self.scanning or self.scan_completed < self.scan_requested,
                        matching=self.match_completed < self.match_requested, match_run=self.match_completed,
                        notice=self.notice, scanned_at=self.state["scanned_at"], root_status=self.state["root_status"],
                        revision=self.state["revision"], tracks=rows, releases=self.state["releases"])

    def match_rows(self, files):
        originals = [f for f in files.values() if f["kind"] == "original"]
        masters = [f for f in files.values() if f["kind"] == "mastered"]
        by_form, by_id = {}, {m["id"]: m for m in masters}
        name_forms = {f["id"]: forms(f) for f in originals + masters}
        for m in masters:
            for form in broad_forms(m):
                by_form.setdefault(form, set()).add(m["id"])
        timed = sorted((m["duration"], m["id"]) for m in masters if m["duration"] is not None)
        durations = [d for d, _ in timed]
        manual_matches = self.state["matches"]
        manually_assigned = set(manual_matches.values())
        ranked_by_original, proposals = {}, {}
        for f in originals:
            key = f["id"]
            manual = manual_matches.get(key)
            if manual is not None:
                candidate = files.get(manual)
                ranked_by_original[key] = [candidate] if candidate else []
                if candidate and candidate["available"] and f["available"]:
                    proposals[key] = (2.0, candidate)
                continue
            candidates = set()
            for form in broad_forms(f):
                candidates.update(by_form.get(form, ()))
            if f["duration"] is not None:
                d = f["duration"]
                tolerance = max(1.5, d * .015)
                candidates.update(k for _, k in timed[bisect_left(durations, d-tolerance):bisect_right(durations, d+tolerance)])
            ranked = []
            for mkey in candidates:
                m = by_id[mkey]
                score, duration_ok = compare(f, m, name_forms[key], name_forms[mkey])
                if score:
                    ranked.append((score, duration_ok and m["available"] and mkey not in manually_assigned, m))
            ranked.sort(key=lambda pair: (-pair[0], not pair[1], pair[2]["id"]))
            ranked_by_original[key] = [m for _, _, m in ranked[:12]]
            if ranked and ranked[0][1] and ranked[0][0] >= .91 and f["available"]:
                # Prefer a unique full filename over a stripped-title match;
                # otherwise competing near-equal candidates remain in Review.
                margin = .025 if ranked[0][0] == 1.0 else .055
                if len(ranked) == 1 or ranked[0][0] - ranked[1][0] >= margin:
                    proposals[key] = (ranked[0][0], ranked[0][2])
        grouped = {}
        for key, (score, master) in proposals.items():
            grouped.setdefault(master["id"], []).append((score, key))
        confirmed = {}
        for master_id, group in grouped.items():
            manual_keys = [key for _, key in group if key in manual_matches]
            if manual_keys:
                confirmed.update({key: by_id[master_id] for key in manual_keys})
                continue
            group.sort(key=lambda item: (-item[0], item[1]))
            score, winner = group[0]
            # Exact/manual provenance can beat a weaker contender. Equal names
            # across folders still need review, except explicit conversion pairs.
            independent = [pair for pair in group[1:] if not conversion_equivalent(files[winner], files[pair[1]])]
            if independent and score - independent[0][0] < .025:
                continue
            confirmed[winner] = by_id[master_id]
            for _, other in group[1:]:
                if conversion_equivalent(files[winner], files[other]):
                    confirmed[other] = by_id[master_id]
        # A manually assigned or already confirmed source can safely cover its
        # explicit same-folder conversion variant. Don't override other choices.
        alias_groups = {}
        for original_id, m in confirmed.items():
            f = files[original_id]
            alias_groups.setdefault((normalized(f["name"]), str(Path(f["relative"]).parent)), []).append((f, m))
        for f in originals:
            key = f["id"]
            if key in confirmed or key in manual_matches:
                continue
            possible = alias_groups.get((normalized(f["name"]), str(Path(f["relative"]).parent)), ())
            equivalent = {m["id"]: m for original, m in possible if conversion_equivalent(f, original)}
            if len(equivalent) == 1:
                confirmed[key] = next(iter(equivalent.values()))
        rows, used = [], {m["id"] for m in confirmed.values()}
        for f in originals:
            candidates = ranked_by_original.get(f["id"], [])
            match = confirmed.get(f["id"])
            status = "unavailable" if not f["available"] else "mastered" if match else "review" if candidates else "unmastered"
            row = self.public_row(f, status, match)
            row["candidate_ids"] = [c["id"] for c in candidates]
            rows.append(row)
        rows.extend(self.public_row(f, ("counterpart" if f["id"] in used else "unassigned") if f["available"] else "unavailable", None)
                    for f in masters)
        for row in rows:
            metadata = self.state["track_metadata"].get(row["id"], {})
            row["title"] = metadata.get("title", display_title(row["title"]))
            row["notes"] = metadata.get("notes", "")
            row["lyrics"] = metadata.get("lyrics", "")
            measured_id = row["master_id"] or row["id"]
            measured = self.state["measurements"].get(measured_id)
            if measured and files.get(measured_id, {}).get("signature") == measured.get("signature"):
                row["measurement"] = measured["values"]
        return sorted(rows, key=lambda r: (r["title"].casefold(), r["id"]))

    @staticmethod
    def public_row(f, status, match):
        return {**{k: f[k] for k in ("id", "kind", "name", "relative", "title", "artist", "duration", "available")},
                "status": status, "unavailable_reason": f.get("unavailable_reason"), "master_id": match["id"] if match else None,
                "master_name": match["name"] if match else None}

    def open_audio(self, key):
        with self.lock:
            record = self.state["files"].get(key)
            if not record or not record["available"]:
                raise CatalogueError(404, "Audio unavailable")
            try:
                f = safe_open(self.roots[record.get("root_kind", record["kind"])], record["relative"])
                info = os.fstat(f.fileno())
                if identity(record.get("root_kind", record["kind"]), info, record["relative"]) != key or [info.st_size, info.st_mtime_ns] != record["signature"]:
                    f.close()
                    raise OSError("File changed")
                return f
            except OSError:
                raise CatalogueError(409, "File changed or unavailable; refresh the catalogue")

    def import_audio(self, source, name, release_id):
        try:
            return self._import_audio(source, name, release_id)
        except PermissionError as exc:
            raise CatalogueError(403, "Allow Terminal to read and write the Tracks folder in Mac Privacy & Security, then retry.") from exc
        except OSError as exc:
            raise CatalogueError(409, f"Mac cannot save to Tracks: {exc.strerror}. Check the folder and free space.") from exc

    def _import_audio(self, source, name, release_id):
        if (not name or name.startswith(".") or Path(name).name != name or
                len(name.encode()) > 240 or Path(name).suffix.lower() not in AUDIO or
                any(ord(c) < 32 for c in name) or ".audiomaster-" in name):
            raise CatalogueError(400, "Invalid audio filename")
        meta = probe(source.parent, source.name)
        if not meta["duration"]:
            raise CatalogueError(400, "Cannot read audio. Check the file and FFprobe on your Mac.")
        if meta["title"] == source.stem:
            meta["title"] = Path(name).stem
        with self.scan_lock, self.lock:
            draft = json.loads(json.dumps(self.state))
            release = next((r for r in draft["releases"] if r["id"] == release_id and r["kind"] != "folder"), None)
            if release is None:
                raise CatalogueError(404, "Project unavailable")
            for entry in draft["files"].values():
                if entry.get("root_kind", entry["kind"]) != "original" or entry["relative"] != name or not entry["available"]:
                    continue
                with self.open_audio(entry["id"]) as existing, source.open("rb") as incoming:
                    while True:
                        block = existing.read(1024 * 1024)
                        if block != incoming.read(1024 * 1024):
                            raise CatalogueError(409, "Different audio already uses this filename. Rename the incoming file.")
                        if not block:
                            break
                if entry["id"] not in release["track_ids"]:
                    release["track_ids"].append(entry["id"])
                    draft["revision"] += 1
                    atomic_json(self.state_path, draft)
                    self.state = draft
                return self.snapshot()
            if len(draft["files"]) >= MAX_FILES:
                raise CatalogueError(413, "Library is full")
            root = os.open(self.roots["original"], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            temp = ".audiomaster-" + uuid.uuid4().hex
            try:
                fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=root)
                with os.fdopen(fd, "wb") as out, source.open("rb") as audio:
                    shutil.copyfileobj(audio, out, length=1024*1024)
                    out.flush()
                    os.fsync(out.fileno())
                try:
                    try:
                        os.link(temp, name, src_dir_fd=root, dst_dir_fd=root, follow_symlinks=False)
                    except OSError as exc:
                        if exc.errno not in (errno.EPERM, errno.ENOTSUP, errno.EXDEV, errno.ENOSYS):
                            raise
                        # Cloud-backed folders may reject hard links. Reserve the
                        # destination exclusively while holding the scan lock.
                        dest = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=root)
                        try:
                            with os.fdopen(dest, "wb") as out, source.open("rb") as audio:
                                shutil.copyfileobj(audio, out, length=1024*1024)
                                out.flush()
                                os.fsync(out.fileno())
                        except Exception:
                            os.unlink(name, dir_fd=root)
                            raise
                except FileExistsError:
                    raise CatalogueError(409, "Filename already exists. Choose it from Library or rename the incoming copy.")
                try:
                    os.unlink(temp, dir_fd=root)
                    info = os.stat(name, dir_fd=root, follow_symlinks=False)
                    key = identity("original", info, name)
                    role = "mastered" if re.search(r"(?<!un)mastered", name, re.I) else "original"
                    draft["files"][key] = dict(id=key, kind=role, root_kind="original", relative=name,
                        name=name, signature=[info.st_size, info.st_mtime_ns], available=True,
                        unavailable_reason=None, size=info.st_size, **meta)
                    release["track_ids"].append(key)
                    draft["revision"] += 1
                    atomic_json(self.state_path, draft)
                except Exception:
                    os.unlink(name, dir_fd=root)
                    raise
                self.state = draft
                self.cached_match_rows = None
            finally:
                try:
                    os.unlink(temp, dir_fd=root)
                except FileNotFoundError:
                    pass
                os.close(root)
        return self.snapshot()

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
                        self.cached_match_rows = None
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
                    draft["matches"][original] = master
            elif action in ("rename_track", "track_notes", "lyrics"):
                if not isinstance(key, str) or key not in draft["files"]:
                    raise CatalogueError(404, "Track not found")
                field = {"rename_track": "title", "track_notes": "notes", "lyrics": "lyrics"}[action]
                value = data.get(field)
                if not isinstance(value, str) or len(value) > {"title": 240, "notes": 4000, "lyrics": 12000}[field] or (field == "title" and not value.strip()):
                    raise CatalogueError(400, "Invalid track metadata")
                draft["track_metadata"].setdefault(key, {})[field] = value.strip()
            elif action in ("set_projects", "create_and_save"):
                ids = data.get("project_ids")
                if (not isinstance(key, str) or key not in draft["files"] or
                    not isinstance(ids, list) or len(ids) > MAX_RELEASES or
                    any(not isinstance(r, str) or r not in lookup or lookup[r]["kind"] == "folder" for r in ids) or
                    len(set(ids)) != len(ids)):
                    raise CatalogueError(400, "Invalid project membership")
                selected = set(ids)
                if action == "create_and_save":
                    title, kind = data.get("title"), data.get("kind")
                    if not isinstance(title, str) or not title.strip() or len(title) > 120 or kind not in ("album", "ep", "single"):
                        raise CatalogueError(400, "Invalid project")
                    if len(releases) >= MAX_RELEASES:
                        raise CatalogueError(413, "Collection limit reached")
                    new_id = uuid.uuid4().hex
                    releases.append(dict(id=new_id, title=title.strip(), kind=kind, parent=None, track_ids=[], cover=None))
                    selected.add(new_id)
                # One revision-checked transaction; keep every other track and its order.
                for release in releases:
                    if release["kind"] == "folder":
                        continue
                    tracks = release["track_ids"]
                    if release["id"] in selected:
                        if key not in tracks:
                            if len(tracks) >= 500:
                                raise CatalogueError(413, "Track limit reached")
                            tracks.append(key)
                    elif key in tracks:
                        tracks.remove(key)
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
