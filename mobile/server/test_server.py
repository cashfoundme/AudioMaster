"""HTTP contract tests with a deterministic CLI stub; opt-in real pipeline test."""
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch
from catalogue import Catalogue

from server import Bridge, Handler, Server, validate, APIError, PairingWindow, persistent_token, backend_status

TOKEN = "test-pairing-token-123456789"
STUB = """
import json, os, pathlib, sys, time
a = sys.argv[1:]
with open(os.environ["AM_TEST_CALL_LOG"], "a") as log:
    log.write(a[0] + "\\n")
def analysis():
    return {"metadata": {"path": "/private/location", "sample_rate": 44100, "channels": 2, "duration_secs": 2, "format": "WAV"}, "lufs_integrated": -14.0, "true_peak_db": -1.0, "frequency_bands": {}, "clipped_samples": 0}
if a[0] == "backends":
    print("  native [READY]\\n  matchering [NOT AVAILABLE]")
elif a[0] == "analyze":
    print(json.dumps(analysis()))
elif a[0] == "master":
    out = pathlib.Path(a[a.index("--output")+1])
    out.write_bytes(b"mastered")
    print(json.dumps({"pre_analysis": analysis(), "post_analysis": analysis(), "warnings": []}))
elif a[0] == "album":
    if "--help" in a:
        if os.environ.get("AM_TEST_ALBUM_JSON") == "1":
            print("      --json  Print verified results")
        if os.environ.get("AM_TEST_PROGRESS") == "1":
            print("      --progress-json  Emit progress events")
        sys.exit(0)
    out = pathlib.Path(a[a.index("--output-directory")+1])
    inputs = a[1:a.index("--output-directory")]
    if "--progress-json" in a:
        print("AUDIOMASTER_PROGRESS " + json.dumps({"stage":"analyzing","completed":1,"total":3*len(inputs)+1,"track":2}), file=sys.stderr, flush=True)
        time.sleep(.25)
        print("AUDIOMASTER_PROGRESS " + json.dumps({"stage":"mastering","completed":len(inputs),"total":3*len(inputs)+1,"track":1}), file=sys.stderr, flush=True)
        time.sleep(.25)
    tracks = []
    measurements = []
    offsets = next(x for x in a if x.startswith("--track-offsets-lu=")).split("=")[1].split(",")
    for i, v in enumerate(inputs):
        fmt = next(x for x in a if x.startswith("--format=")).split("=")[1]
        target = out / (pathlib.Path(v).stem + "_mastered." + fmt)
        target.write_bytes(b"mastered")
        measurements.append({"output_path": str(target), "pre_analysis": analysis(), "post_analysis": analysis()})
        tracks.append({"input_path": v, "output_path": str(target), "order": i + 1, "assigned_target_lufs": -14.0 + float(offsets[i]), "delivered_lufs": -14.0, "warnings": []})
    (out / "audiomaster-album-report.json").write_text(json.dumps({"album_target_lufs": -14.0, "source_median_lufs": -18.0, "delivered_loudness_spread_lu": 0, "tracks": tracks}))
    if "--json" in a:
        print(json.dumps({"tracks": measurements}))
else:
    sys.exit(2)
"""


class ContractTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        cli = root / "stub"
        cli.write_text("#!" + sys.executable + "\n" + STUB)
        cli.chmod(0o700)
        self.bridge = Bridge(cli, root, TOKEN)
        self.call_log = root / "calls.log"
        self.bridge.env["AM_TEST_CALL_LOG"] = str(self.call_log)
        self.server = Server(("127.0.0.1", 0), Handler)
        self.server.bridge = self.bridge
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.base = f"http://127.0.0.1:{self.server.server_port}/v1"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.tmp.cleanup()

    def request(self, route, method="GET", data=None, token=TOKEN, raw=False):
        if isinstance(data, dict):
            data = json.dumps(data).encode()
        req = urllib.request.Request(self.base + route, method=method, data=data, headers={"Authorization": "Bearer " + token})
        with urllib.request.urlopen(req, timeout=10) as response:
            result = response.read()
            return result if raw else json.loads(result)

    def rejected(self, code, *args, **kwargs):
        with self.assertRaises(urllib.error.HTTPError) as e:
            self.request(*args, **kwargs)
        self.assertEqual(e.exception.code, code)

    def create(self, **kwargs):
        body = {"tracks": ["song.wav"], "mode": "batch", **kwargs}
        return self.request("/jobs", "POST", body)["id"]

    def wait(self, job):
        for _ in range(100):
            value = self.request(f"/jobs/{job}")
            if value["state"] in ("complete", "failed", "cancelled"):
                return value
            time.sleep(0.05)
        self.fail("Job timed out")

    def test_library_http(self):
        self.rejected(401, "/library", token="invalid")
        self.assertFalse(self.request("/library")["enabled"])
        root = Path(self.tmp.name)
        original, mastered = root / "original", root / "mastered"
        original.mkdir(); mastered.mkdir()
        self.bridge.catalogue = Catalogue(original, mastered, root / "library.json")
        path = original / "a.wav"
        path.write_bytes(b"audio")
        os.utime(path, (time.time()-3, time.time()-3))
        with patch("catalogue.probe", return_value=dict(duration=2, title="a", artist="")):
            self.bridge.catalogue.scan()
        data = self.request("/library")
        self.assertTrue(data["enabled"])
        self.assertEqual(self.request("/library/audio/" + data["tracks"][0]["id"], raw=True), b"audio")
        self.rejected(401, "/library/audio/" + data["tracks"][0]["id"], token="invalid")
        self.rejected(404, "/library/audio/" + "x"*32)
        edit = self.request("/library/edit", "POST", {"action": "create", "revision": data["revision"], "title": "EP", "kind": "ep"})
        self.assertEqual(edit["releases"][0]["title"], "EP")
        project = edit["releases"][0]["id"]
        membership = {"action": "set_projects", "revision": edit["revision"], "id": data["tracks"][0]["id"], "project_ids": [project]}
        self.rejected(401, "/library/edit", "POST", membership, token="invalid")
        edit = self.request("/library/edit", "POST", membership)
        self.assertEqual(edit["releases"][0]["track_ids"], [data["tracks"][0]["id"]])
        self.rejected(409, "/library/edit", "POST", membership)
        self.rejected(401, "/library/auto-match", "POST", b"", token="bad")
        matching = self.request("/library/auto-match", "POST", b"")
        self.assertTrue(matching["matching"])
        self.assertTrue(matching["scanning"])
        with patch("catalogue.probe", return_value=dict(duration=2, title="a", artist="")):
            self.bridge.catalogue.scan()
        self.assertFalse(self.request("/library")["matching"])

        self.rejected(409, "/library/edit", "POST", {"action": "create", "revision": 0, "title": "stale", "kind": "ep"})

    def test_auth_and_validation(self):
        self.rejected(401, "/health", token="bad")
        self.assertEqual(self.request("/health")["api"], 1)
        for body in [
            {"tracks": ["../a.wav"], "mode": "batch"},
            {"tracks": ["a.wav"], "mode": "album"},
            {"tracks": ["a.wav"], "mode": "batch", "backend": "matchering"},
            {"tracks": ["a.wav"], "mode": "batch", "target_lufs": -30},
            {"tracks": ["a.wav"], "mode": "batch", "offsets": [True]},
            {"tracks": ["a.wav"], "mode": "batch", "format": ["wav"]},
        ]:
            self.rejected(400, "/jobs", "POST", body)

    def test_one_time_pairing(self):
        self.rejected(403, "/pair", "POST", {"code": "123456"}, token="")
        self.bridge.pairing = PairingWindow()
        code = self.bridge.pairing.code
        wrong = "000000" if code != "000000" else "111111"
        self.rejected(401, "/pair", "POST", {"code": wrong}, token="")
        self.assertEqual(self.request("/pair", "POST", {"code": code}, token="")["token"], TOKEN)
        self.rejected(403, "/pair", "POST", {"code": code}, token="")
        self.assertEqual(self.request("/health")["api"], 1)

    def test_pairing_expiry_and_attempt_limit(self):
        self.bridge.pairing = PairingWindow()
        code = self.bridge.pairing.code
        wrong = "000000" if code != "000000" else "111111"
        for _ in range(5):
            self.rejected(401, "/pair", "POST", {"code": wrong}, token="")
        self.rejected(403, "/pair", "POST", {"code": code}, token="")
        self.bridge.pairing = PairingWindow()
        self.bridge.pairing.deadline = time.monotonic() - 1
        self.rejected(403, "/pair", "POST", {"code": self.bridge.pairing.code}, token="")

    def test_backend_status_is_authenticated(self):
        self.rejected(401, "/backends", token="bad")
        self.assertEqual(self.request("/backends")["backends"], {"native": True, "matchering": False})

    def test_persistent_credential(self):
        path = Path(self.tmp.name) / "credential"
        token = persistent_token(path)
        self.assertEqual(persistent_token(path), token)
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        path.chmod(0o644)
        with self.assertRaises(RuntimeError):
            persistent_token(path)

    def test_single_job(self):
        job = self.create()
        self.rejected(409, f"/jobs/{job}/start", "POST", b"")
        self.rejected(404, f"/jobs/{job}/files/0", raw=True)
        self.request(f"/jobs/{job}/inputs/0", "PUT", b"audio")
        self.rejected(409, f"/jobs/{job}/inputs/0", "PUT", b"replace")
        self.request(f"/jobs/{job}/start", "POST", b"")
        final = self.wait(job)
        self.assertEqual(final["state"], "complete")
        self.assertEqual(final["results"][0]["delivered"]["lufs_integrated"], -14)
        self.assertNotIn("path", final["results"][0]["source"]["metadata"])
        self.assertEqual(self.request(f"/jobs/{job}/files/0", raw=True), b"mastered")
        self.request(f"/jobs/{job}", "DELETE")
        self.rejected(404, f"/jobs/{job}")

    def test_album_json_avoids_reanalysis(self):
        self.bridge.env["AM_TEST_ALBUM_JSON"] = "1"
        self.test_album_offsets_and_duplicate_names()
        self.assertEqual(self.call_log.read_text().splitlines().count("analyze"), 0)

    def test_album_live_progress(self):
        self.bridge.env["AM_TEST_ALBUM_JSON"] = "1"
        self.bridge.env["AM_TEST_PROGRESS"] = "1"
        job = self.create(mode="album", tracks=["a.wav", "b.wav"])
        for i in range(2):
            self.request(f"/jobs/{job}/inputs/{i}", "PUT", b"audio")
        self.request(f"/jobs/{job}/start", "POST", b"")
        seen = set()
        for _ in range(100):
            state = self.request(f"/jobs/{job}")
            if state["progress_completed"] is not None:
                seen.add(state["progress_completed"])
            if state["state"] == "complete":
                break
            time.sleep(.03)
        self.assertEqual(state["state"], "complete")
        self.assertEqual(state["progress_total"], 7)
        self.assertTrue({1, 2, 7}.issubset(seen), seen)

    def test_album_legacy_still_analyzes(self):
        self.test_album_offsets_and_duplicate_names()
        self.assertEqual(self.call_log.read_text().splitlines().count("analyze"), 4)

    def test_album_offsets_and_duplicate_names(self):
        job = self.create(mode="album", tracks=["same.wav", "same.wav"], offsets=[-0.5, 0.75], format="aac")
        for i in range(2):
            self.request(f"/jobs/{job}/inputs/{i}", "PUT", b"audio")
        self.request(f"/jobs/{job}/start", "POST", b"")
        final = self.wait(job)
        self.assertEqual(final["state"], "complete")
        self.assertEqual([x["assigned_target_lufs"] for x in final["results"]], [-14.5, -13.25])
        self.assertEqual(final["report"]["tracks"][0]["input_path"], "same.wav")
        with ThreadPoolExecutor(max_workers=2) as pool:
            downloads = list(pool.map(lambda i: self.request(f"/jobs/{job}/files/{i}", raw=True), [0, 1]))
        self.assertEqual(downloads, [b"mastered", b"mastered"])
        self.assertEqual(json.loads(self.request(f"/jobs/{job}/files/report", raw=True)), final["report"])

    def test_cancel_and_reference_upload(self):
        job = self.create(reference="ref.wav", backend="matchering")
        self.request(f"/jobs/{job}/inputs/0", "PUT", b"audio")
        self.rejected(409, f"/jobs/{job}/start", "POST", b"")
        result = self.request(f"/jobs/{job}/cancel", "POST", b"")
        self.assertEqual(result["state"], "cancelled")
        self.rejected(409, f"/jobs/{job}/inputs/1", "PUT", b"ref")
        self.request(f"/jobs/{job}", "DELETE")

    def test_analyze_only(self):
        job = self.create(mode="analyze")
        self.request(f"/jobs/{job}/inputs/0", "PUT", b"audio")
        self.request(f"/jobs/{job}/start", "POST", b"")
        final = self.wait(job)
        self.assertEqual(final["state"], "complete")
        self.assertIsNone(final["results"][0]["delivered"])
        self.rejected(404, f"/jobs/{job}/files/0", raw=True)


if __name__ == "__main__":
    unittest.main()

