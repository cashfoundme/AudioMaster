#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
command -v xcodebuild >/dev/null || { echo "Xcode 26 or later on macOS is required." >&2; exit 1; }
python3 check-mastering-contract.py
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
xcrun --sdk macosx swiftc -swift-version 5 AudioMasterRemote/AudioImport.swift AudioMasterRemote/AnalysisPresentation.swift AudioMasterRemote/LibraryQueue.swift tests/ImportTests.swift -o "$build_dir/test-import"
"$build_dir/test-import"
xcodebuild -project AudioMasterRemote.xcodeproj -scheme AudioMasterRemote -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$build_dir/Derived" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
mkdir -p "$build_dir/Payload" dist
cp -R "$build_dir/Derived/Build/Products/Release-iphoneos/AudioMasterRemote.app" "$build_dir/Payload/"
out="$PWD/dist/AudioMasterRemote-unsigned.ipa"
(cd "$build_dir" && /usr/bin/zip -qry "$out" Payload)
unzip -tq "$out"
echo "$out (unsigned; sign before installing on a device)"
