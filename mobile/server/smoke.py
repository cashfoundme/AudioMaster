"""Exercise the real CLI through the HTTP bridge using synthetic audio only."""
import argparse
import json
import os
import subprocess
import tempfile
import threading
import time
import urllib.request
from pathlib import Path

from server import Bridge, Handler, Server

TOKEN = "smoke-token-not-for-production-12345"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", required=True, type=Path)
    parser.add_argument("--matchering", action="store_true", help="Requires configured Python interpreter and FFmpeg")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as root:
        root = Path(root)
        for name, gain, seed in [("first.wav", .15, 42), ("second.wav", .20, 17), ("reference.wav", .45, 123)]:
            subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i",
                            f"anoisesrc=color=pink:amplitude={gain}:duration=20:seed={seed}",
                            "-af", "pan=stereo|c0=c0|c1=0.8*c0", "-c:a", "pcm_s24le", str(root/name)], check=True)
        bridge = Bridge(args.cli.resolve(), root, TOKEN)
        server = Server(("127.0.0.1", 0), Handler)
        server.bridge = bridge
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base = f"http://127.0.0.1:{server.server_port}/v1"

        def call(path, method="GET", data=None, raw=False):
            if isinstance(data, dict):
                data = json.dumps(data).encode()
            request = urllib.request.Request(base+path, method=method, data=data, headers={"Authorization": "Bearer "+TOKEN})
            with urllib.request.urlopen(request, timeout=90) as response:
                body = response.read()
                return body if raw else json.loads(body)

        def run(mode, backend, names, reference=None, fmt="wav", offsets=None):
            spec = dict(mode=mode, backend=backend, tracks=names, reference=reference,
                        format=fmt, target_lufs=-14.0, offsets=offsets or [0]*len(names))
            if backend == "native" and mode != "analyze" and (args.cli.resolve().parents[1] / "server/hdemucs.pt").exists():
                spec["native_mix"] = {"bass": 2.5, "presence": 2, "space": 10}
            job = call("/jobs", "POST", spec)["id"]
            prefix = "/jobs/"+job
            for i, name in enumerate(names + ([reference] if reference else [])):
                call(prefix+f"/inputs/{i}", "PUT", (root/name).read_bytes())
            call(prefix+"/start", "POST", b"")
            for _ in range(600):
                status = call(prefix)
                if status["state"] in ("complete", "failed", "cancelled"):
                    break
                time.sleep(.5)
            assert status["state"] == "complete", status
            assert len(status["results"]) == len(names)
            for item in status["results"]:
                assert item["source"]["lufs_integrated"] is not None
                if mode != "analyze":
                    assert item["delivered"] and abs(item["delivered"]["lufs_integrated"] - item["assigned_target_lufs"]) <= 1.0, item
                    assert item["delivered"]["clipped_samples"] == 0, item
                    assert call(prefix+"/files/"+item["output_id"], raw=True)
            if mode == "album":
                assert status["report"]["max_relative_offset_lu"] == 1.5
                assert json.loads(call(prefix+"/files/report", raw=True)) == status["report"]
                assert status["report"]["tracks"][1]["manual_track_adjustment_lu"] == offsets[1]
            if mode != "analyze":
                print(mode, backend, fmt, [(x["name"], x["assigned_target_lufs"], round(x["delivered"]["lufs_integrated"], 2)) for x in status["results"]], flush=True)
            else:
                print("analyze: passed", flush=True)
            call(prefix, "DELETE")

        try:
            run("analyze", "native", ["first.wav"])
            run("batch", "native", ["first.wav"], reference="reference.wav", fmt="mp3")
            run("album", "native", ["first.wav", "second.wav"], fmt="aac", offsets=[-0.25, 0.5])
            if args.matchering:
                run("batch", "matchering", ["first.wav"], reference="reference.wav")
                run("album", "matchering", ["first.wav", "second.wav"], reference="reference.wav", offsets=[-0.25, 0.5])
        finally:
            for job in list(bridge.jobs.values()):
                job.terminate()
            server.shutdown()
            server.server_close()
            thread.join()


if __name__ == "__main__":
    main()
