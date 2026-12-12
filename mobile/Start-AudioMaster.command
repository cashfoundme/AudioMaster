#!/bin/bash
# Double-click on macOS after obtaining this branch. Keep the window open.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.venvs/audiomaster/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
if [[ ! -x target/release/mastering ]]; then
  cargo build -p mastering-cli --release --locked
fi
echo "AudioMaster Remote — trusted local network only. Keep this Mac awake."
echo "Open the iPhone app's Mac tab and select this Mac."
exec python3 mobile/server/server.py --bind 0.0.0.0 --allow-insecure-lan
