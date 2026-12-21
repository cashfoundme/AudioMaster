"""Mac-only Bakuage Custom Mastering client. No audio processing or fallback."""
import json
import os
import secrets
import time
from urllib import error, request

API = "https://api.bakuage.com"
CHOICES = {
    "target_loudness_mode": ("loudness", "rms", "peak", "youtube_loudness"),
    "ceiling_mode": ("peak", "true_peak", "lowpass_true_peak"),
    "oversample": (1, 2),
    "mastering_algorithm": ("v1", "v2"),
    "preset": ("general", "pop", "jazz", "classical"),
    "sample_rate": (0, 44100, 48000, 88200, 96000),
    "output_format": ("wav", "mp3", "aac"),
    "bit_depth": (16, 24, 32),
}
FLAGS = ("mastering", "bass_preservation", "noise_reduction")
NUMBERS = ("target_loudness", "ceiling", "mastering_matching_level", "low_cut_freq", "high_cut_freq")


def validate(options):
    if not isinstance(options, dict) or set(options) != set(CHOICES).union(FLAGS, NUMBERS):
        raise ValueError("Expected complete Bakuage custom settings")
    for field, choices in CHOICES.items():
        if type(options[field]) is not type(choices[0]) or options[field] not in choices:
            raise ValueError("Invalid Bakuage " + field)
    for field in FLAGS:
        if type(options[field]) is not bool:
            raise ValueError("Invalid Bakuage " + field)
    for field in NUMBERS:
        value = options[field]
        if type(value) not in (int, float) or not -1e6 <= value <= 1e6:
            raise ValueError("Invalid Bakuage " + field)
    if not 0 <= options["mastering_matching_level"] <= 1:
        raise ValueError("Invalid Bakuage matching level")
    if not 0 <= options["low_cut_freq"] < options["high_cut_freq"]:
        raise ValueError("Low cut must be below high cut")
    return options.copy()


class NoRedirect(request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


class Client:
    def __init__(self, cancel, limit):
        self.cancel = cancel
        self.limit = limit
        self.token = os.getenv("BAKUAGE_TOKEN", "").strip() or "guest_" + secrets.token_hex(32)
        self.http = request.build_opener(NoRedirect)
        self.reference = None

    def check(self):
        if self.cancel.is_set():
            raise RuntimeError("Cancelled")

    def call(self, path, method="GET", fields=None, file=None, destination=None):
        if method != "PUT":
            self.check()
        headers = {"Authorization": "Bearer " + self.token.removeprefix("Bearer ")}
        body = None
        if file:
            boundary = secrets.token_hex(24)
            prefix = (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; '
                      f'filename="audio{file.suffix.lower()}"\r\nContent-Type: application/octet-stream\r\n\r\n').encode()
            suffix = f"\r\n--{boundary}--\r\n".encode()
            headers["Content-Type"] = "multipart/form-data; boundary=" + boundary
            headers["Content-Length"] = str(len(prefix) + file.stat().st_size + len(suffix))

            def chunks():
                yield prefix
                with file.open("rb") as stream:
                    while block := stream.read(256 * 1024):
                        self.check()
                        yield block
                yield suffix
            body = chunks()
        elif fields is not None:
            headers["Content-Type"] = "application/json"
            body = json.dumps(fields, allow_nan=False).encode()
        req = request.Request(API + path, data=body, headers=headers, method=method)
        try:
            with self.http.open(req, timeout=90 if method != "PUT" else 10) as response:
                if destination:
                    total = 0
                    with destination.open("xb") as stream:
                        while block := response.read(256 * 1024):
                            self.check()
                            total += len(block)
                            if total > self.limit:
                                raise RuntimeError("Bakuage output exceeds download limit")
                            stream.write(block)
                    if not total or int(response.headers.get("Content-Length", total)) != total:
                        raise RuntimeError("Incomplete Bakuage download")
                    return
                if method != "PUT":
                    return json.loads(response.read(1024 * 1024))
        except error.HTTPError as exc:
            raise RuntimeError(f"Bakuage {method} {path} failed (HTTP {exc.code})") from None
        except (OSError, ValueError):
            raise RuntimeError("Bakuage connection or response failed") from None

    @staticmethod
    def identifier(row, key="id"):
        value = row.get(key)
        if type(value) is not int or value < 1:
            raise RuntimeError("Missing Bakuage audio or mastering ID")
        return value

    def poll(self, path, row, pending, success):
        end = time.monotonic() + 1800
        while row.get("status") in pending:
            if time.monotonic() >= end:
                raise RuntimeError("Bakuage timed out")
            self.cancel.wait(2)
            self.check()
            row = self.call(path)
        if row.get("status") != success:
            raise RuntimeError("Bakuage preparation or mastering failed or was cancelled")
        return row

    def upload(self, file):
        row = self.call("/audios", "POST", file=file)
        audio = self.identifier(row)
        self.poll(f"/audios/{audio}", row, ("waiting", "preparing"), "prepared")
        return audio

    def render(self, source, reference, options, out, progress):
        fields = validate(options)
        progress("Uploading to Bakuage")
        fields.update(mode="custom", start_at=0, end_at=-1, input_audio_id=self.upload(source))
        if reference:
            if self.reference is None:
                self.reference = self.upload(reference)
            fields["reference_audio_id"] = self.reference
        progress("Bakuage is mastering")
        row = self.call("/masterings", "POST", fields=fields)
        path = "/masterings/" + str(self.identifier(row))
        try:
            row = self.poll(path, row, ("waiting", "processing"), "succeeded")
        except Exception:
            try:
                self.call(path + "/cancel", "PUT")
            except Exception:
                pass
            raise
        audio = self.identifier(row, "output_audio_id")
        progress("Downloading Bakuage master")
        self.call(f"/audios/{audio}/download", destination=out)
