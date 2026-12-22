#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
arch=$(uname -m)
npm_arch=$arch
if [[ "$arch" == x86_64 ]]; then npm_arch=x64; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
runtime="$tmp/studio"
mkdir -p "$runtime/bin" "$runtime/server"
uv python install 3.11
python=$(uv python find --managed-python 3.11)
ditto "$("$python" -c 'import sys;print(sys.prefix)')" "$runtime/python"
py="$runtime/python/bin/python3"
version=2.6.0
if [[ "$arch" == x86_64 ]]; then version=2.2.2; fi
uv pip install --break-system-packages --python "$py" --link-mode copy --only-binary :all: numpy==1.26.4 numba==0.61.2 llvmlite==0.44.0 scipy==1.13.1 scikit-learn==1.5.2 "torch==$version" "torchaudio==$version" pedalboard==0.9.17 matchering==2.0.6 certifi
npm install --prefix "$tmp/tools" --no-audit --no-fund "@ffmpeg-installer/darwin-$npm_arch" "@ffprobe-installer/darwin-$npm_arch"
cp "$tmp/tools/node_modules/@ffmpeg-installer/darwin-$npm_arch/ffmpeg" "$runtime/bin/"
cp "$tmp/tools/node_modules/@ffprobe-installer/darwin-$npm_arch/ffprobe" "$runtime/bin/"
chmod +x "$runtime/bin/"*
cp mobile/server/{desktop,studio,server,catalogue,bakuage}.py "$runtime/server/"
curl -fLSs --retry 3 https://download.pytorch.org/torchaudio/models/hdemucs_high_trained.pt -o "$runtime/server/hdemucs.pt"
echo "a004b2790d73ffeaa535db458a1a79b539dfdbafbccc31f275d07e632ebd7816  $runtime/server/hdemucs.pt" | shasum -a 256 -c -
export PATH="$runtime/bin:$PATH"
cargo build -p mastering-cli --release --locked
cp target/release/mastering "$runtime/bin/"
npm run tauri build -- --bundles app
image="$tmp/image"
mkdir "$image"
app="$image/AudioMaster.app"
ditto target/release/bundle/macos/AudioMaster.app "$app"
mv "$runtime" "$app/Contents/Resources/studio"
runtime="$app/Contents/Resources/studio"
export PATH="$runtime/bin:$runtime/python/bin:$PATH"
export PYTHONDONTWRITEBYTECODE=1
codesign --force --deep --sign - "$app"
codesign --verify --deep "$app"
ffprobe -version
python3 -I -B -c 'import torch,torchaudio,matchering,pedalboard,certifi'
ffmpeg -v error -f lavfi -i 'sine=frequency=220:duration=3' -ac 2 "$tmp/tone.wav"
python3 -I -B "$runtime/server/desktop.py" <<EOF
{"mode":"studio","source":"$tmp/tone.wav","output":"$tmp/studio.wav","settings":{"presence":2,"bass":3,"space":12,"target":-10,"depth":24}}
EOF
mastering analyze "$tmp/studio.wav" --json
python3 -I -B "$runtime/server/desktop.py" --serve </dev/null
# Exercise the packaged bridge with the same real renders the iOS client requests.
# Run outside the checkout so a missing bundled resource cannot pass via a source fallback.
cp mobile/server/smoke.py "$tmp/smoke.py"
(
  cd "$tmp"
  export MASTERING_PROJECT_DIR="$app/Contents/Resources"
  export PYTHONPATH="$runtime/server"
  "$runtime/python/bin/python3" -B "$tmp/smoke.py" --cli "$runtime/bin/mastering" --matchering
)
ln -s /Applications "$image/Applications"
dmg="AudioMaster-Studio-$arch.dmg"
hdiutil create -volname "AudioMaster Studio" -srcfolder "$image" -format UDZO -ov "$dmg"
hdiutil verify "$dmg"
