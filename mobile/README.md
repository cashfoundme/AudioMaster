# AudioMaster Remote (iOS / iPadOS prototype)

This independent fork keeps mastering, verification, Matchering and Python on the Mac. The native SwiftUI client uses the AudioMaster palette and workflow with system Liquid Glass controls (iOS 26+). It does not contain a second DSP engine, stem mixer, embedded Python or an LLM.

## Start on the Mac

From this branch's repository root, build the CLI (a one-time build):

```bash
cargo build -p mastering-cli --release --locked
```

Keep your existing AudioMaster Python environment and FFmpeg on PATH. The Mac's AudioMaster config must point at the correct Matchering interpreter; existing provider settings and API keys stay on the Mac. For example:

```bash
export PATH="$HOME/.venvs/audiomaster/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
./target/release/mastering backends
python3 mobile/server/server.py --bind 0.0.0.0 --allow-insecure-lan
```

The bridge prints a random pairing token on each launch. To bind only the Mac's private interface, replace 0.0.0.0 with its LAN/VPN IP. Use the printed token and the Mac's actual address (e.g. `http://your-mac.local:8765`) in the client Mac tab. iOS will request local network permission. A token can be supplied via the environment variable AUDIOMASTER_REMOTE_TOKEN; do not place it on the command line, in Git or in shared logs.

**Trusted network only.** Plain HTTP does not encrypt audio or the pairing token. Do not expose this service to the public internet or forward the port from a router. For remote use, use a private VPN; for HTTPS start the bridge with `--cert /path/to/certificate.pem --key /path/to/key.pem` and use a hostname covered by a certificate trusted by iOS. The client does not bypass certificate validation or follow redirects. The server uses a single owner token, not a multi-user account system.

The bridge owns temporary copies of submitted inputs and outputs, never arbitrary Mac paths. It supports up to 20 songs per job, 512 MiB per file and 2 GiB total input per job; only one rendering job runs at a time. Download/save your masters and report before clearing a job or stopping the server. Restarting the server clears temporary jobs. No public cloud storage is required. Selecting an external AI provider uses that provider as configured on the Mac.

## Build the iPhone app

The source requires **macOS with Xcode 26 or newer and its iOS SDK**. Your older Mac can be the server even if it cannot build an iOS 26 app. Use a compatible Mac or the fork-only macOS GitHub Actions workflow to compile.

```bash
bash mobile/ios/build-ipa.sh
```

Output: `mobile/ios/dist/AudioMasterRemote-unsigned.ipa`. This is an **unsigned** arm64 app archive; install only after signing with a valid development/distribution profile or your chosen sideload signing tool. It is not an App Store release. With Xcode, open the shared AudioMasterRemote scheme and configure your own signing team to run on a device.

## Workflow

1. Pair the Mac. Import songs from Files on iPhone or iPad.
2. Analyze all; inspect loudness, dynamics, frequency balance and local playback.
3. Select a backend, preset or custom LUFS target, bit depth and format. With Matchering, choose a reference track. Album continuity supports per-song adjustments.
4. Start mastering. The app uploads inputs to the Mac, polls job status, and displays before/after metrics, warnings and album verification.
5. Download finished tracks, play them, and use the system share sheet to save to Files. Download the album report where applicable. Clear the Mac job after saving.

Prototype limitations: no offline mastering on the phone, no stem mixing, no background upload guarantee, no persisted job recovery after application termination, no Bonjour auto-discovery, and no live LM Studio model selector. The Mac must stay on and reachable; provider model settings live on the Mac. The UI shows actual source/verified output analysis, not simulated loudness readings.

## Verification

```bash
python3 -m unittest discover -s mobile/server -v
cargo test -p mastering-core --locked
```

The HTTP contract tests use a deterministic CLI stub; the real CLI smoke script runs the actual native, album and Matchering pipelines. The standard integration tests cover verified codec delivery separately. See `mobile/server/smoke.py`.
