"""Private stdin interface for the desktop app. No network listener for desktop jobs."""
import json
from pathlib import Path
import signal
import sys
import threading
import os

if getattr(sys.flags, "isolated", False):
    import certifi
    os.environ.setdefault("SSL_CERT_FILE", certifi.where())

sys.path.insert(0, str(Path(__file__).resolve().parent))
import bakuage
import studio
from catalogue import Catalogue, atomic_json


def main():
    if sys.argv[1:] == ["--serve"]:
        import server
        cli = Path(__file__).resolve().parents[1] / "bin" / "mastering"
        sys.argv = ["server", "--cli", str(cli), "--bind", "0.0.0.0", "--allow-insecure-lan"]
        server.main(desktop=True)
        return
    job = json.load(sys.stdin)
    if job["mode"] == "folders":
        roots = [Path(job[field]).resolve(strict=True) for field in ("original", "mastered")]
        if not all(root.is_dir() for root in roots):
            raise ValueError("Select two folders")
        config = Path.home() / ".audiomaster-remote" / "library.json"
        Catalogue(*roots, config.parent / "validation-unused.json")
        atomic_json(config, dict(original=str(roots[0]), mastered=str(roots[1])))
        return
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    source, output = Path(job["source"]), Path(job["output"])
    if job["mode"] == "bakuage":
        client = bakuage.Client(stop, 512 * 1024**2)
        reference = Path(job["reference"]) if job.get("reference") else None
        client.render(source, reference, job["settings"], output, print)
    elif job["mode"] == "studio":
        studio.render(source, output, job["settings"], stop, print, job.get("reference"))
    else:
        raise ValueError("Unknown mastering option")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(str(exc)[:300], file=sys.stderr)
        sys.exit(1)
