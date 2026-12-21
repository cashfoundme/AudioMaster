# AudioMaster Remote (iOS / iPadOS prototype)

This independent fork keeps native mastering, verification, Matchering and Python on the Mac. The native SwiftUI client uses the AudioMaster palette and workflow with system Liquid Glass controls (iOS 26+). It does not contain a second DSP engine, stem mixer, embedded Python or an LLM.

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

On macOS you can instead double-click `mobile/Start-AudioMaster.command` in Finder. It builds the CLI if it is missing, sets PATH, and starts the same bridge.

The Mac advertises `_audiomaster._tcp` over Bonjour and prints a six-digit pairing code (single use, five attempts, five-minute expiry). Open Device Setup in the iOS app, allow Local Network access, select the actual Mac and enter its displayed code. The app verifies its credential and stores it in Keychain. The Mac stores a randomly generated owner-only bearer credential at `~/.audiomaster-remote/token`; restarting the bridge preserves this credential and opens a new code window. Use `--no-pair-code` to disable code exchange and `--no-discovery` to disable Bonjour. To revoke a credential, stop the server, remove that private token file, and restart; pair again. An explicit AUDIOMASTER_REMOTE_TOKEN overrides that file. Never share codes, tokens or the file.

Developer Mode and LocalDevVPN pair with iPhone developer services, not the Mac mastering process. Neither is needed for AudioMaster. If discovery is unavailable, enter the Mac's actual address (e.g. `http://your-mac.local:8765`) and the manual fallback token under Device Setup. For a VPN connection, use the private VPN address or trusted HTTPS hostname. To bind only to a particular Mac interface, replace 0.0.0.0 with its private LAN/VPN IP.

**Trusted network only.** Plain HTTP does not encrypt audio or the pairing token. Do not expose this service to the public internet or forward the port from a router. For remote use, use a private VPN; for HTTPS start the bridge with `--cert /path/to/certificate.pem --key /path/to/key.pem` and use a hostname covered by a certificate trusted by iOS. The client does not bypass certificate validation or follow redirects. The server uses a single owner token, not a multi-user account system. A short code over HTTP is not cryptographic channel authentication; a hostile local network could intercept pairing or impersonate a service. Verify the service name, use trusted LAN only, and prefer authenticated HTTPS when possible.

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

Prototype limitations: no offline mastering on the phone, no stem mixing, no background upload guarantee, no persisted job recovery after application termination, no live LM Studio model selector. The Mac must stay on and reachable; provider model settings live on the Mac. The UI shows actual source/verified output analysis, not simulated loudness readings.

## iOS interface (0.2.0)

The desktop AudioMaster brand, icon, dark grid canvas and workspace controls are adapted for native iOS. Tracks scroll horizontally, the analysis panel shows sampled waveform, measured loudness, frequency bands and detailed metrics, and mastered downloads support attenuated, same-position A/B comparison. Connection Health performs authenticated CLI readiness checks and shares redacted diagnostics only on request. Settings includes saved local mastering defaults, AI provider choice, hardware guidance, onboarding replay, privacy and about information, and UI-only update/feedback actions. The Mac remains the source of provider endpoints, model selection, API keys and Python paths; they are not duplicated on the phone.

## iOS interface (0.2.3)

Workspace is the home for track selection, compact source waveform, monitor and analysis. Master has its own loudness, backend, album offset, delivery and level-matched A/B controls. Completed tracks appear in Workspace with tap-to-play, pause, download-all and native export. Cached files open the export sheet without another Mac download. Local notifications report observed job completion or failure while iOS allows the app to monitor the Mac; they are not APNs push notifications and cannot guarantee delivery when the app is suspended or terminated.

To enable faster album processing, stop the Mac bridge, update the feature branch, and rebuild the CLI once (the launcher alone only builds a missing binary):

```bash
git pull --ff-only
cargo build -p mastering-cli --release --locked
```

Then restart the launcher. The bridge reuses the verified pre/post analysis already produced by the album pipeline instead of launching two additional analysis commands per track. Older CLI builds remain supported via the existing fallback. Transfers are bounded to two concurrent downloads; the rendering pipeline and delivery safety checks are unchanged.

## iOS interface (0.2.4)

Master reuses Workspace's native contextual Liquid Glass help. Tap an information button for plain-language explanations and suggested settings, then optionally apply a supported recommendation. Source-dependent recommendations use the Mac's measured source loudness and true peak and mirror the current album median, bounded relative offset, manual offset and final target clamp. Target/offset ranges are generated from the Rust desktop/CLI core constants and checked by the IPA build. They require no AI provider or API key. They estimate constant gain, not the result of Matchering, EQ, compression or encoding. The −2 dBTP and +6 dB suggestions are advisory; the current bridge has no independent controls for reference loudness matching, normalization direction, maximum gain, limiter reduction, peak ceiling, disabling limiting or creative processing. No changes to the Mac rendering algorithm are required for this release. Master follows system light/dark appearance; Workspace and Mac retain their existing dark presentation.

## Verification

```bash
python3 -m unittest discover -s mobile/server -v
cargo test -p mastering-core --locked
```

The HTTP contract tests use a deterministic CLI stub; the real CLI smoke script runs the actual native, album and Matchering pipelines. The standard integration tests cover verified codec delivery separately. See `mobile/server/smoke.py`.


### Library (iOS v0.2.7)

Library is a separate native tab. To opt in, double-click `mobile/Configure-Library.command` on your Mac, select the original and mastered folders (they must be separate), then relaunch `Start-AudioMaster.command`. This selects the only audio roots exposed to the paired iPhone. Existing workspaces and mastering settings are unchanged. No website, [untitled] account, cloud API, or repeated filename exports are required.

- The bridge indexes supported audio files recursively around every 45 seconds while idle; it remembers file identity, metadata, missing items, manual matches, release folders, ordered track assignments and artwork thumbnails in private JSON under `~/.audiomaster-remote/`. Only changed/new files need FFprobe. The catalogue is separate from temporary jobs.
- A unique high-confidence filename/metadata match and similar measured duration produce a **matched master**; that is not proof of recording identity or quality. Conversion and mastering suffixes, uploader prefixes, producer credits, and small typos are handled. Ambiguous names, missing durations, competing recordings and alternate versions require review; manual corrections persist. Source files, including iCloud placeholders, can be unavailable; downloading/materializing those files is left to macOS.
- Create and nest collections, add catalogue tracks, drag/reorder or use Edit, rename display titles, add notes, move collections, select cover photos or Files, search/filter by mastering status, and use the Library mini-player. Playback downloads one selected file to a temporary iPhone folder (up to 512 MiB), through the existing authenticated connection; iOS-supported codecs only. The expanded record player shows a measured waveform, supports a playback queue, and can switch original/master at the same position, without loudness matching. Master retains its level-matched A/B. Playback continues across tabs in 0.3.1.
- Use **Open in Workspace** to stage a new mastering input. On completion, **Save masters to Mac Library** explicitly copies delivered audio into the selected mastered folder, without overwriting an existing filename. Delivered LUFS/true-peak/target measurements are recorded privately for newly archived copies. No automatic file moves, renames, or deletion occur. Release organization edits metadata, not disk files.
- Last synced metadata and thumbnails are cached per pairing on the iPhone for offline browsing. Editing and downloads require the paired server. Choose Download original from a track menu for offline playback in Downloads. Remove download frees the local copy. Existing HTTP LAN security instructions still apply; do not expose the Mac server to the public internet.
- Release dates, distributor integrations, external site syncing, fingerprint-based matching, automatic cover extraction and continuous streaming from an offline Mac are not included in this first Library build.

- Import ordered release tracklists from a JSON array of objects with `title`, `kind` (album/ep/single) and `tracks` (array of titles). Unique local matches are assigned, ambiguous/missing names remain visible for review; existing manual track orders are preserved.
- Rebuild the Mac CLI for album progress: the bridge reads opt-in structured stderr events without altering stdout JSON. Stages report completed work units, not elapsed time. Older CLI builds retain indeterminate album progress.

- Auto Match All requests a complete catalogue scan (queued behind mastering); Review ambiguous matches opens a filtered list. Counts distinguish unavailable indexed files, missing duration metadata, and incomplete folder scans. Explicit same-folder format conversions with matching names and durations can share a matched master; other competing recordings stay in review. Manual corrections persist.
- Now Playing uses embedded artwork where supported, otherwise a static vinyl illustration. The mini-player and expanded player include the current iOS audio output and native route picker, a restrained artwork-derived gradient, and a live elapsed-progress display. Motion respects Reduce Motion. Waveform and slider scrubbing pause audio until the gesture ends, then restore the previous playback state. Track actions use a single sheet to avoid transient overlapping menus. The Saved in projects bookmark opens a multi-select project editor; saving applies all additions/removals in one authenticated, revision-checked catalogue operation and never deletes audio. Restart the Mac bridge after updating to support project membership changes.

- Library playback supports native iOS background audio, Lock Screen and Control Center Now Playing controls, and system-managed Dynamic Island media presentation on supported devices. The player preloads at most one upcoming temporary file, advances on audio completion, and pauses if headphones are disconnected. The editable Queue separates the current track from Up Next; reorder, remove or clear upcoming entries without modifying a release or the audio files. Playing audio survives app backgrounding and screen lock; starting Studio playback pauses Library audio to isolate mastering comparisons. If the Mac goes offline, playback can continue only for audio already downloaded.

### Remote 0.3.1 (build 17)

Library opens first. Search across tracks and collections, switch grid/list layout, pin projects by holding a cover, and favorite tracks in the action menu or player. Recents, favorites and pins are device-local per pairing. Tab changes keep playback going. Starting Studio audio or an A/B comparison pauses Library and retains the queue. Press play in the mini-player to return. Original/master switching in Library preserves playback time. Use Master for level-matched comparison.

#### Bakuage Custom Mastering

Update and restart the Mac bridge together with the phone app. In Master choose **Bakuage Custom**. Starting a render sends each source (or the excerpt for a preview) and any attached reference from the Mac to Bakuage over HTTPS. Remove unwanted references first. This also applies if automatic matching is disabled. Only use audio you can share with this service. Clearing a Mac job removes local temporary files only.

The Mac creates a random guest credential per job unless BAKUAGE_TOKEN is set in the server environment. Never enter that token on iOS or commit it. The Mac needs internet access and the normal local analysis CLI. Matchering remains a separate backend. Bakuage processes tracks individually without local album normalization or fallback. The bridge submits explicit custom settings, polls preparation and rendering, downloads the service file and runs only analysis on the source and delivery. Download the result in Master to enable full level-matched A/B or use normal export. The comparison gain is playback-only.

The initial controls use loudness −9 LUFS, low-pass true peak −0.5 dB, 1×, automatic mastering at 50%, V2, general preset, 20–20000 Hz, bass preservation enabled, noise reduction off and WAV 16-bit 44100 Hz. Choose WAV for a verifiable PCM bit depth. API contract at https://api.bakuage.com/api_spec.json.

### 0.3.2 (18)

Restart the updated Mac bridge before testing Library availability, artwork and Files imports. In All tracks, long-press a recording and choose Get Info to see its original filename and any scan warning.
