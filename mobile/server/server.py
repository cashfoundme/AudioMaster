#!/usr/bin/env python3
"""Single-owner, authenticated AudioMaster HTTP bridge. No third-party Python modules."""
import argparse
import bakuage
import hmac
import json
import math
import os
import re
import secrets
import shutil
import signal
import ssl
import subprocess
import tempfile
import threading
import time
import socket
import sys
import stat
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit, unquote
from catalogue import Catalogue, CatalogueError

API = 1
MAX_FILE = 512 * 1024 * 1024
MAX_TOTAL = 2 * 1024 * 1024 * 1024
MAX_TRACKS = 20
MAX_JOBS = 8
MAX_JSON = 64 * 1024
FORMATS = {"wav": "wav", "aiff": "aiff", "flac": "flac", "mp3": "mp3", "aac": "m4a"}
INPUTS = {"wav", "aiff", "aif", "flac", "mp3", "aac", "m4a", "ogg", "wma"}
BACKENDS = {"bakuage", "auto", "native", "matchering", "ai", "local-ml"}
PROVIDERS = {"ollama", "lmstudio", "keyhanstudio", "openai", "anthropic"}
PROJECT = Path(os.environ.get("MASTERING_PROJECT_DIR") or Path(__file__).resolve().parents[2])


class APIError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def number(value, low, high):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or not low <= value <= high:
        raise APIError(400, f"Expected a finite number between {low} and {high}")
    return value


def name(value):
    if not isinstance(value, str) or not 1 <= len(value) <= 180 or value in {".", ".."} or "/" in value or "\\" in value or any(ord(c) < 32 for c in value):
        raise APIError(400, "Invalid file name")
    if Path(value).suffix.lower().lstrip(".") not in INPUTS:
        raise APIError(400, "Unsupported audio extension")
    return value


def validate(data):
    if not isinstance(data, dict):
        raise APIError(400, "Expected a JSON object")
    tracks = data.get("tracks")
    if not isinstance(tracks, list) or not 1 <= len(tracks) <= MAX_TRACKS:
        raise APIError(400, f"Select 1–{MAX_TRACKS} tracks")
    tracks = [name(t) for t in tracks]
    mode = data.get("mode")
    if mode not in ("analyze", "batch", "album") or mode == "album" and len(tracks) < 2:
        raise APIError(400, "Invalid job mode")
    reference = data.get("reference")
    if reference is not None:
        reference = name(reference)
    backend, fmt = data.get("backend", "native"), data.get("format", "wav")
    provider = data.get("provider")
    if not isinstance(backend, str) or backend not in BACKENDS or not isinstance(fmt, str) or fmt not in FORMATS:
        raise APIError(400, "Invalid backend or format")
    if provider is not None and (not isinstance(provider, str) or provider not in PROVIDERS):
        raise APIError(400, "Invalid AI provider")
    if mode != "analyze" and backend == "matchering" and reference is None:
        raise APIError(400, "Matchering requires a reference track")
    depth = data.get("bit_depth", 24)
    if type(depth) is not int or depth not in (16, 24, 32):
        raise APIError(400, "Invalid bit depth")
    mix = None
    if backend == "native" and data.get("native_mix") is not None:
        values = data["native_mix"]
        if not isinstance(values, dict):
            raise APIError(400, "Invalid Native mix")
        mix = {key: number(values.get(key), 0, limit)
               for key, limit in (("bass", 5), ("presence", 4), ("space", 25))}
    custom = None
    if backend == "bakuage":
        if mode != "batch":
            raise APIError(400, "Bakuage requires batch mode")
        try:
            custom = bakuage.validate(data.get("bakuage"))
        except ValueError as exc:
            raise APIError(400, str(exc)) from None
        if custom["output_format"] != fmt or custom["bit_depth"] != depth:
            raise APIError(400, "Inconsistent Bakuage output settings")
    offsets = data.get("offsets", [0] * len(tracks))
    if not isinstance(offsets, list) or len(offsets) != len(tracks):
        raise APIError(400, "One offset required per track")
    return dict(native_mix=mix, bakuage=custom, tracks=tracks, reference=reference, mode=mode, backend=backend, format=fmt,
                provider=provider, bit_depth=depth, target_lufs=number(data.get("target_lufs", -14), -24, -5),
                max_relative_offset_lu=number(data.get("max_relative_offset_lu", 1.5), 0, 3),
                offsets=[number(v, -3, 3) for v in offsets])


class Job:
    def __init__(self, root, spec):
        self.id = uuid.uuid4().hex
        self.root = root / self.id
        self.root.mkdir(mode=0o700)
        (self.root / "in").mkdir()
        (self.root / "out").mkdir()
        self.spec = spec
        names = spec["tracks"] + ([spec["reference"]] if spec["reference"] else [])
        self.inputs = [self.root / "in" / f"{i:02d}_{n}" for i, n in enumerate(names)]
        self.uploaded = set()
        self.uploading = set()
        self.bytes = 0
        self.state = "uploading"
        self.message = "Waiting for audio"
        self.results = []
        self.files = {}
        self.report = None
        self.cancel = threading.Event()
        self.lock = threading.RLock()
        self.process = None
        self.progress_completed = None
        self.progress_total = None

    def snapshot(self):
        with self.lock:
            return dict(id=self.id, state=self.state, message=self.message, uploaded=len(self.uploaded),
                        expected=len(self.inputs), results=self.results.copy(), report=self.report,
                        progress_completed=self.progress_completed, progress_total=self.progress_total)

    def terminate(self):
        with self.lock:
            self.cancel.set()
            if self.state in ("uploading", "queued"):
                self.state, self.message = "cancelled", "Cancelled"
            if self.process and self.process.poll() is None:
                try:
                    os.killpg(self.process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass


class PairingWindow:
    """Short-lived, single-use code. Never advertise code or bearer in DNS-SD."""
    def __init__(self):
        self.code = f"{secrets.randbelow(1000000):06d}"
        self.deadline = time.monotonic() + 300
        self.attempts = 5
        self.lock = threading.Lock()

    def redeem(self, code, token):
        with self.lock:
            if self.attempts <= 0 or time.monotonic() >= self.deadline:
                raise APIError(403, "Pairing closed; restart the Mac server to open it again")
            self.attempts -= 1
            if not isinstance(code, str) or not hmac.compare_digest(code.encode(), self.code.encode()):
                raise APIError(401, "Incorrect pairing code")
            self.attempts = 0
            return token


def persistent_token(path):
    """Owner-only credential, reused across restarts; no following symlinks."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    flags = os.O_NOFOLLOW
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | flags, 0o600)
    except FileExistsError:
        fd = os.open(path, os.O_RDONLY | flags)
        with os.fdopen(fd, "r") as f:
            info = os.fstat(f.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                raise RuntimeError("Pairing credential must be a private owner-only file")
            token = f.read(256).strip()
        if len(token) < 24 or not re.fullmatch(r"[A-Za-z0-9_-]+", token):
            raise RuntimeError("Invalid saved pairing credential")
        return token
    with os.fdopen(fd, "w") as f:
        token = secrets.token_urlsafe(32)
        f.write(token + "\n")
    return token


def backend_status(cli, env):
    try:
        result = subprocess.run([cli, "backends"], cwd=PROJECT, env=env,
                                capture_output=True, text=True, timeout=20, check=True)
    except (subprocess.SubprocessError, OSError):
        return {}
    plain = re.sub(r"\x1b\[[0-9;]*m", "", result.stdout)
    statuses = {}
    for line in plain.splitlines():
        match = re.match(r"^\s*(native|matchering|ai|local[-_ ]ml)\s+\[(READY|NOT AVAILABLE)\]\s*$", line, re.I)
        if match:
            statuses[match[1].lower().replace("_", "-").replace(" ", "-")] = match[2].upper() == "READY"
    return statuses


class Bridge:
    def __init__(self, cli, root, token):
        self.cli = str(cli)
        self.root = root
        self.token = token
        self.pairing = None
        self.jobs = {}
        self.lock = threading.RLock()
        self.worker = threading.Lock()
        self.env = dict(os.environ, MASTERING_PROJECT_DIR=str(PROJECT), RUST_LOG="off", NO_COLOR="1")
        self.env.pop("BAKUAGE_TOKEN", None)
        self.album_json = None
        self.album_progress = False
        self.catalogue = None

    def get(self, job_id):
        with self.lock:
            if job_id not in self.jobs:
                raise APIError(404, "Unknown job")
            return self.jobs[job_id]

    def create(self, spec):
        with self.lock:
            if len(self.jobs) >= MAX_JOBS:
                raise APIError(409, "Delete an old job before adding another")
            job = Job(self.root, spec)
            self.jobs[job.id] = job
            return job

    @staticmethod
    def progress_event(job, line):
        if not line.startswith("AUDIOMASTER_PROGRESS "):
            return
        try:
            event = json.loads(line.split(" ", 1)[1])
            stage, done, total, track = (event[k] for k in ("stage", "completed", "total", "track"))
            n = len(job.spec["tracks"])
            if stage not in ("analyzing", "mastering", "verifying", "publishing") or type(done) is not int or type(total) is not int or type(track) is not int or total != 3*n+1 or not 0 <= done < total or not 0 <= track <= n:
                return
            with job.lock:
                if job.cancel.is_set() or (job.progress_completed is not None and done < job.progress_completed):
                    return
                job.progress_completed, job.progress_total = done, total
                labels = {"analyzing": "Analyzing", "mastering": "Mastering", "verifying": "Verifying", "publishing": "Preparing album report"}
                job.message = labels[stage] + (f" track {track} of {n}" if track else "")
        except (ValueError, TypeError, KeyError):
            pass

    def run_cli(self, job, args):
        with job.lock:
            if job.cancel.is_set():
                raise RuntimeError("Cancelled")
            env = self.env.copy()
            env.pop("AUDIOMASTER_NATIVE_MIX", None)
            if job.spec.get("native_mix"):
                env["AUDIOMASTER_NATIVE_MIX"] = json.dumps(job.spec["native_mix"])
            job.process = subprocess.Popen([self.cli, *map(str, args)], cwd=PROJECT, env=env,
                                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                           start_new_session=True)
            process = job.process
        # Drain both streams concurrently: progress is available while the CLI
        # runs, stdout JSON is unchanged, and full pipes cannot deadlock.
        output = []
        def read_output():
            with process.stdout as stream:
                output.append(stream.read())
        def read_progress():
            with process.stderr as stream:
                for line in stream:
                    self.progress_event(job, line)
        readers = [threading.Thread(target=read_output, daemon=True),
                   threading.Thread(target=read_progress, daemon=True)]
        for reader in readers:
            reader.start()
        try:
            process.wait(timeout=1800)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            raise RuntimeError("Mastering command timed out")
        finally:
            for reader in readers:
                reader.join()
            with job.lock:
                job.process = None
        stdout = "".join(output)
        if job.cancel.is_set():
            raise RuntimeError("Cancelled")
        if process.returncode != 0:
            # Do not relay raw CLI stderr: it may contain local paths or provider secrets.
            print(f"Job {job.id}: CLI exited {process.returncode} ({args[0]})", flush=True)
            raise RuntimeError(f"AudioMaster {args[0]} failed (exit {process.returncode}). Check the Mac configuration and audio format.")
        return stdout

    def options(self, job):
        s = job.spec
        args = [f"--backend={s['backend']}", f"--format={s['format']}",
                f"--bit-depth={s['bit_depth']}", f"--target-lufs={s['target_lufs']}"]
        if s["provider"] and s["backend"] == "ai":
            args += [f"--ai-provider={s['provider']}"]
        if s["reference"]:
            args += ["--reference", job.inputs[-1]]
        return args

    def begin(self, job):
        with job.lock:
            if job.state != "uploading" or len(job.uploaded) != len(job.inputs):
                raise APIError(409, "Upload all inputs before starting")
            job.state, job.message = "queued", "Waiting for Mac"
        threading.Thread(target=self.execute, args=(job,), daemon=True).start()

    def execute(self, job):
        with self.worker:
            try:
                with job.lock:
                    if job.cancel.is_set():
                        return
                    job.state, job.message = "running", "Analyzing audio"
                self.process_job(job)
                with job.lock:
                    if job.cancel.is_set():
                        raise RuntimeError("Cancelled")
                    job.state, job.message = "complete", "Complete"
                    if job.progress_total is not None:
                        job.progress_completed = job.progress_total
            except Exception as exc:
                with job.lock:
                    job.files.clear()
                    job.report = None
                    job.results = []
                    job.state = "cancelled" if job.cancel.is_set() else "failed"
                    job.message = "Cancelled" if job.cancel.is_set() else (str(exc) if isinstance(exc, RuntimeError) else "Invalid or incomplete engine response")
                print(f"Job {job.id}: {type(exc).__name__}", flush=True)

    def supports_album_json(self):
        if self.album_json is None:
            try:
                probe = subprocess.run([self.cli, "album", "--help"], cwd=PROJECT, env=self.env,
                                       capture_output=True, text=True, timeout=10)
                self.album_json = probe.returncode == 0 and bool(re.search(r"(?m)^\s*--json(?:\s|$)", probe.stdout))
                self.album_progress = probe.returncode == 0 and bool(re.search(r"(?m)^\s*--progress-json(?:\s|$)", probe.stdout))
            except (OSError, subprocess.TimeoutExpired):
                self.album_json = False
        return self.album_json

    def process_job(self, job):
        s = job.spec
        paths = job.inputs[:len(s["tracks"])]
        results, files = [], {}
        if s["mode"] == "album":
            with job.lock:
                job.message = "Mastering album and verifying delivery"
            modern = self.supports_album_json()
            raw = self.run_cli(job, ["album", *paths, "--output-directory", job.root / "out",
                               f"--max-relative-offset-lu={s['max_relative_offset_lu']}",
                               "--track-offsets-lu=" + ",".join(map(str, s["offsets"])), *self.options(job), *(["--json"] if modern else []), *(["--progress-json"] if self.album_progress else [])])
            measurements = json.loads(raw)["tracks"] if modern else None
            report_path = job.root / "out" / "audiomaster-album-report.json"
            report = json.loads(report_path.read_text())
            if len(report["tracks"]) != len(paths) or (modern and len(measurements) != len(paths)):
                raise RuntimeError("Incomplete album verification")
            for i, item in enumerate(report["tracks"]):
                out = job.root / "out" / f"{paths[i].stem}_mastered.{s['format']}"
                if modern:
                    measurement = measurements[i]
                    if Path(measurement["output_path"]).resolve() != out.resolve():
                        raise RuntimeError("Album verification order mismatch")
                    pre, post = measurement["pre_analysis"], measurement["post_analysis"]
                    if not isinstance(pre, dict) or not isinstance(post, dict):
                        raise RuntimeError("Incomplete album measurements")
                else:
                    pre = json.loads(self.run_cli(job, ["analyze", paths[i], "--json"]))
                    post = json.loads(self.run_cli(job, ["analyze", out, "--json"]))
                results.append(self.result(job, i, pre, post, item.get("warnings", []), files, out, item["assigned_target_lufs"]))
                # File paths in the album report are local implementation details.
                item["input_path"] = s["tracks"][i]
                item["output_path"] = results[-1]["output_name"]
            report_path.write_text(json.dumps(report, indent=2))
            files["report"] = (report_path, "audiomaster-album-report.json")
            with job.lock:
                job.report = report
        else:
            service = bakuage.Client(job.cancel, MAX_FILE) if s["backend"] == "bakuage" else None
            for i, path in enumerate(paths):
                with job.lock:
                    job.message = f"{'Analyzing' if s['mode'] == 'analyze' else 'Mastering'} track {i+1} of {len(paths)}"
                    job.progress_completed, job.progress_total = i, len(paths)
                if s["mode"] == "analyze":
                    pre = json.loads(self.run_cli(job, ["analyze", path, "--json"]))
                    results.append(self.result(job, i, pre, None, [], files, None, None))
                elif service:
                    def progress(message):
                        with job.lock:
                            job.message = f"{message} · {i+1} of {len(paths)}"
                    pre = json.loads(self.run_cli(job, ["analyze", path, "--json"]))
                    out = job.root / "out" / f"{path.stem}_mastered.{s['format']}"
                    custom = s["bakuage"]
                    service.render(path, job.inputs[-1] if s["reference"] else None, custom, out, progress)
                    progress("Analyzing returned master")
                    post = json.loads(self.run_cli(job, ["analyze", out, "--json"]))
                    target = custom["target_loudness"] if custom["target_loudness_mode"] == "loudness" else None
                    results.append(self.result(job, i, pre, post, [], files, out, target))
                else:
                    out = job.root / "out" / f"{path.stem}_mastered.{FORMATS[s['format']]}"
                    data = json.loads(self.run_cli(job, ["master", path, "--output", out, "--json", *self.options(job)]))
                    results.append(self.result(job, i, data["pre_analysis"], data["post_analysis"],
                                               data.get("warnings", []), files, out, s["target_lufs"]))
        with job.lock:
            job.results, job.files = results, files

    @staticmethod
    def result(job, index, pre, post, warnings, files, out, target):
        original = job.spec["tracks"][index]
        for value in (pre, post):
            if value and "metadata" in value:
                value["metadata"].pop("path", None)
        result = dict(index=index, name=original, source=pre, delivered=post, warnings=warnings, assigned_target_lufs=target)
        if out:
            if not out.is_file() or not post:
                raise RuntimeError("Output not verified")
            label = f"{Path(original).stem}_mastered{out.suffix}"
            files[str(index)] = (out, label)
            result.update(output_id=str(index), output_name=label)
        return result


class Handler(BaseHTTPRequestHandler):
    server_version = "AudioMasterRemote/1"
    protocol_version = "HTTP/1.0"

    def log_message(self, *_):
        pass

    def send_json(self, data, status=200):
        body = json.dumps(data, allow_nan=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def length(self, limit):
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            raise APIError(411, "Content-Length required")
        if self.headers.get("Transfer-Encoding") or not 0 <= length <= limit:
            raise APIError(413, "Invalid or excessive body length")
        return length

    def dispatch(self):
        bridge = self.server.bridge
        parts = urlsplit(self.path).path.strip("/").split("/")
        if self.command == "POST" and parts == ["v1", "pair"]:
            if bridge.pairing is None:
                raise APIError(403, "Pairing is not enabled on this server")
            try:
                body = json.loads(self.rfile.read(self.length(256)))
            except (ValueError, UnicodeError):
                raise APIError(400, "Invalid pairing request")
            if not isinstance(body, dict):
                raise APIError(400, "Invalid pairing request")
            return self.send_json({"token": bridge.pairing.redeem(body.get("code"), bridge.token)})
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(), ("Bearer " + bridge.token).encode()):
            raise APIError(401, "Invalid pairing token")
        if self.command == "GET" and parts == ["v1", "health"]:
            return self.send_json(dict(api=API, service="AudioMaster", max_tracks=MAX_TRACKS, max_file_bytes=MAX_FILE))
        if parts[:2] == ["v1", "library"]:
            catalogue = bridge.catalogue
            if catalogue is None:
                if self.command == "GET" and len(parts) == 2:
                    return self.send_json(dict(enabled=False, scanning=False, notice="Run Configure-Library.command on the Mac, then restart the server.", scanned_at=None, revision=0, tracks=[], releases=[]))
                raise APIError(404, "Library is not configured")
            if self.command == "GET" and len(parts) == 2:
                return self.send_json(catalogue.snapshot())
            if self.command == "PUT" and len(parts) == 4 and parts[2] == "import":
                size = self.length(MAX_FILE)
                if not size or shutil.disk_usage(bridge.root).free < 2*size + 512*1024*1024:
                    raise APIError(413, "Empty file or insufficient storage")
                name = unquote(self.headers.get("X-Audio-Name", ""))
                with tempfile.TemporaryDirectory(dir=bridge.root) as tmp:
                    source = Path(tmp) / "upload"
                    with source.open("xb") as out:
                        while size:
                            chunk = self.rfile.read(min(size, 1024*1024))
                            if not chunk:
                                raise APIError(400, "Incomplete audio upload")
                            out.write(chunk)
                            size -= len(chunk)
                    return self.send_json(catalogue.import_audio(source, name, parts[3]))
            if self.command == "POST" and parts[2:] == ["refresh"]:
                return self.send_json(catalogue.request_scan())
            if self.command == "POST" and parts[2:] == ["auto-match"]:
                return self.send_json(catalogue.request_scan(match=True))
            if self.command == "POST" and parts[2:] == ["edit"]:
                try:
                    data = json.loads(self.rfile.read(self.length(MAX_JSON)))
                except (ValueError, UnicodeError):
                    raise APIError(400, "Invalid edit JSON")
                return self.send_json(catalogue.edit(data))
            if self.command == "GET" and len(parts) == 4 and parts[2] == "audio":
                with catalogue.open_audio(parts[3]) as f:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(os.fstat(f.fileno()).st_size))
                    self.end_headers()
                    shutil.copyfileobj(f, self.wfile, length=256 * 1024)
                return
            raise APIError(404, "Unknown library route")
        if self.command == "GET" and parts == ["v1", "backends"]:
            # Serialize probes, avoid competing with a running mastering job.
            if not bridge.worker.acquire(blocking=False):
                raise APIError(409, "Backend check is busy; try again after mastering")
            try:
                return self.send_json({"backends": backend_status(bridge.cli, bridge.env)})
            finally:
                bridge.worker.release()
        if self.command == "POST" and parts == ["v1", "jobs"]:
            try:
                spec = validate(json.loads(self.rfile.read(self.length(MAX_JSON))))
            except (ValueError, UnicodeError):
                raise APIError(400, "Invalid JSON")
            return self.send_json(bridge.create(spec).snapshot(), 201)
        if len(parts) < 3 or parts[:2] != ["v1", "jobs"]:
            raise APIError(404, "Unknown route")
        job = bridge.get(parts[2])
        tail = parts[3:]
        if self.command == "GET" and not tail:
            return self.send_json(job.snapshot())
        if self.command == "PUT" and len(tail) == 2 and tail[0] == "inputs" and re.fullmatch(r"[0-9]{1,2}", tail[1]):
            index = int(tail[1])
            size = self.length(MAX_FILE)
            if not 0 <= index < len(job.inputs) or size == 0:
                raise APIError(400, "Invalid upload")
            with job.lock:
                if job.state != "uploading" or index in job.uploaded or index in job.uploading:
                    raise APIError(409, "Cannot replace an input")
                if job.bytes + size > MAX_TOTAL or shutil.disk_usage(job.root).free < size + 512*1024*1024:
                    raise APIError(413, "Job or disk capacity exceeded")
                job.bytes += size
                job.uploading.add(index)
            success = False
            try:
                with job.inputs[index].open("xb") as f:
                    left = size
                    while left:
                        if job.cancel.is_set():
                            raise APIError(409, "Cancelled")
                        chunk = self.rfile.read(min(left, 1024*1024))
                        if not chunk:
                            raise APIError(400, "Incomplete upload")
                        f.write(chunk)
                        left -= len(chunk)
                success = True
            finally:
                with job.lock:
                    job.uploading.discard(index)
                    if success:
                        job.uploaded.add(index)
                    else:
                        job.bytes -= size
                        job.inputs[index].unlink(missing_ok=True)
            return self.send_json(job.snapshot())
        if self.command == "POST" and tail == ["archive"]:
            if bridge.catalogue is None:
                raise APIError(404, "Configure the Library folders on the Mac first")
            with job.lock:
                if job.state != "complete" or job.spec["mode"] == "analyze":
                    raise APIError(409, "No completed masters to save")
                outputs = []
                for result in job.results:
                    output_id = result.get("output_id")
                    if output_id not in job.files:
                        continue
                    path, label = job.files[output_id]
                    delivered = result.get("delivered") or {}
                    measurements = {key: value for key, value in {
                        "lufs": delivered.get("lufs_integrated"), "true_peak": delivered.get("true_peak_db"),
                        "target": result.get("assigned_target_lufs")}.items()
                        if isinstance(value, (int, float)) and math.isfinite(value)}
                    outputs.append((path, label, measurements))
                return self.send_json(bridge.catalogue.archive(outputs))
        if self.command == "POST" and tail == ["start"]:
            bridge.begin(job)
            return self.send_json(job.snapshot(), 202)
        if self.command == "POST" and tail == ["cancel"]:
            job.terminate()
            return self.send_json(job.snapshot())
        if self.command == "DELETE" and not tail:
            with bridge.lock, job.lock:
                if job.state in ("queued", "running") or job.uploading:
                    raise APIError(409, "Cancel and wait for the job to stop first")
                shutil.rmtree(job.root)
                bridge.jobs.pop(job.id)
            return self.send_json({"deleted": True})
        if self.command == "GET" and len(tail) == 2 and tail[0] == "files":
            with job.lock:
                if job.state != "complete" or tail[1] not in job.files:
                    raise APIError(404, "Output unavailable")
                path, _ = job.files[tail[1]]
                f = path.open("rb")
            # An open file descriptor remains valid if the job is deleted on POSIX.
            # Do not hold the job lock during network I/O.
            with f:
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(os.fstat(f.fileno()).st_size))
                self.end_headers()
                shutil.copyfileobj(f, self.wfile, length=256 * 1024)
            return
        raise APIError(404, "Unknown route")

    def handle_request(self):
        self.connection.settimeout(60)
        try:
            self.dispatch()
        except (APIError, CatalogueError) as exc:
            self.send_json({"error": str(exc)}, exc.status)
        except (BrokenPipeError, ConnectionResetError, TimeoutError):
            pass
        except Exception as exc:
            print(f"Request failed: {type(exc).__name__}", flush=True)
            self.send_json({"error": "Server error"}, 500)

    do_GET = do_POST = do_PUT = do_DELETE = handle_request


class Server(ThreadingHTTPServer):
    daemon_threads = True


def main(desktop=False):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, default=PROJECT / "target/release/mastering")
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--cert", type=Path)
    parser.add_argument("--key", type=Path)
    parser.add_argument("--allow-insecure-lan", action="store_true", help="Explicitly permit HTTP on a trusted private LAN/VPN")
    parser.add_argument("--no-discovery", action="store_true", help="Do not announce a Mac service with Bonjour")
    parser.add_argument("--no-pair-code", action="store_true", help="Disable the temporary six-digit pairing window")
    parser.add_argument("--token-file", type=Path, default=Path.home() / ".audiomaster-remote" / "token")
    parser.add_argument("--library-config", type=Path, default=Path.home() / ".audiomaster-remote" / "library.json")
    args = parser.parse_args()
    if args.bind not in ("127.0.0.1", "localhost") and not args.cert and not args.allow_insecure_lan:
        parser.error("Non-loopback HTTP requires --allow-insecure-lan or TLS")
    if bool(args.cert) != bool(args.key):
        parser.error("Both --cert and --key are required")
    cli = args.cli.expanduser().resolve()
    if not cli.is_file() or not os.access(cli, os.X_OK):
        parser.error("Build the mastering CLI first or specify --cli")
    token = os.environ.get("AUDIOMASTER_REMOTE_TOKEN") or persistent_token(args.token_file.expanduser())
    if len(token) < 24:
        parser.error("Pairing token must contain at least 24 characters")
    with tempfile.TemporaryDirectory(prefix="audiomaster-remote-") as root:
        bridge = Bridge(cli, Path(root), token)
        try:
            bridge.catalogue = Catalogue.from_config(args.library_config.expanduser())
        except (OSError, ValueError, KeyError, TypeError) as exc:
            print(f"Library configuration unavailable ({type(exc).__name__}); mastering remains available.", flush=True)
        if bridge.catalogue:
            bridge.catalogue.start(bridge.worker)
        if not args.no_pair_code:
            bridge.pairing = PairingWindow()
        with Server((args.bind, args.port), Handler) as http:
            http.bridge = bridge
            if args.cert:
                ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                ctx.minimum_version = ssl.TLSVersion.TLSv1_2
                ctx.load_cert_chain(args.cert, args.key)
                http.socket = ctx.wrap_socket(http.socket, server_side=True)
            scheme = "https" if args.cert else "http"
            announcement = None
            if sys.platform == "darwin" and not args.no_discovery and args.bind not in ("127.0.0.1", "localhost"):
                announcement = subprocess.Popen(
                    ["/usr/bin/dns-sd", "-R", f"AudioMaster on {socket.gethostname().split('.')[0]}",
                     "_audiomaster._tcp", "local", str(http.server_port), f"scheme={scheme}"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if desktop:
                print(bridge.pairing.code, flush=True)
                def watch_owner():
                    sys.stdin.read()
                    http.shutdown()
                threading.Thread(target=watch_owner, daemon=True).start()
            else:
                print(f"AudioMaster Remote: {scheme}://{args.bind}:{http.server_port}", flush=True)
                if bridge.pairing:
                    print(f"Pairing code: {bridge.pairing.code} (one use, 5 minutes)", flush=True)
                print(f"Manual fallback token: {token}\nDo not expose this port to the public internet.", flush=True)
            try:
                http.serve_forever()
            except KeyboardInterrupt:
                pass
            finally:
                if announcement:
                    announcement.terminate()
                    announcement.wait()
                if bridge.catalogue:
                    bridge.catalogue.stop.set()
                    bridge.catalogue.wake.set()
                for job in list(bridge.jobs.values()):
                    job.terminate()


if __name__ == "__main__":
    main()

