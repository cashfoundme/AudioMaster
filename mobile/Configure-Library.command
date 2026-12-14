#!/bin/bash
# Explicit local opt-in: no network/API endpoint can change the exposed folders.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.venvs/audiomaster/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
original="$(osascript -e 'POSIX path of (choose folder with prompt "Select your ORIGINAL audio tracks folder")')" || exit 0
mastered="$(osascript -e 'POSIX path of (choose folder with prompt "Select your MASTERED audio tracks folder")')" || exit 0
PYTHONPATH="$PWD/server" python3 - "$original" "$mastered" <<'PY'
import sys
from pathlib import Path
from catalogue import Catalogue, atomic_json
config = Path.home() / ".audiomaster-remote" / "library.json"
roots = [Path(p).resolve() for p in sys.argv[1:]]
assert all(p.is_dir() for p in roots), "Select existing folders"
Catalogue(*roots, config.parent / "validation-unused.json")
atomic_json(config, dict(original=str(roots[0]), mastered=str(roots[1])))
print("Library folders saved. Restart AudioMaster Remote to begin indexing.")
PY
osascript -e 'display notification "Restart AudioMaster Remote to begin indexing." with title "AudioMaster Library"'
