import SwiftUI
import PhotosUI
import AVFoundation
import AVKit
import MediaPlayer
import CryptoKit
import UIKit
import UniformTypeIdentifiers
import ImageIO

struct LibraryTrack: Codable, Identifiable, Hashable {
    let id: String
    let kind: String
    let name: String
    let relative: String
    let title: String
    let artist: String
    let duration: Double?
    let available: Bool
    let status: String
    let master_id: String?
    let master_name: String?
    let measurement: [String: Double]?
    let candidate_ids: [String]?
    let unavailable_reason: String?
    let lyrics: String?
    let notes: String?
    var isOriginal: Bool { kind == "original" }
    var statusLabel: String {
        switch status {
        case "mastered": return "Matched master"
        case "unmastered": return "No master matched"
        case "review": return "Needs match review"
        case "unassigned": return "Unassigned master"
        case "counterpart": return "Matched master file"
        default: return "Unavailable"
        }
    }
}

struct LibraryRelease: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let kind: String
    let parent: String?
    var track_ids: [String]
    let cover: String?
    let unresolved_titles: [String]?
    var folder: Bool { kind == "folder" }
}

struct LibrarySnapshot: Codable {
    let enabled: Bool
    let scanning: Bool
    let matching: Bool?
    let match_run: Int?
    let root_status: [String: String]?
    let notice: String
    let scanned_at: Double?
    let revision: Int
    let tracks: [LibraryTrack]
    let releases: [LibraryRelease]
}

struct ReleaseImport: Codable {
    let title: String
    let kind: String
    let tracks: [String]
}

struct LibraryEdit: Encodable {
    let revision: Int
    let action: String
    var id: String? = nil
    var title: String? = nil
    var kind: String? = nil
    var parent: String? = nil
    var track_ids: [String]? = nil
    var project_ids: [String]? = nil
    var cover: String? = nil
    var original: String? = nil
    var master: String? = nil
    var notes: String? = nil
    var lyrics: String? = nil
    var imports: [ReleaseImport]? = nil
}

private let playbackAccent = Color(red: 0.57, green: 0.96, blue: 0.61)
private let libraryAccent = Color(red: 0.72, green: 0.92, blue: 0.67)
private let librarySurface = Color(white: 0.115)
private let libraryBackground = Color(white: 0.055)

@MainActor
final class LibraryPlaybackProgress: ObservableObject {
    @Published var position = 0.0
}

private struct TrackActionTarget: Identifiable {
    let track: LibraryTrack
    let queue: [LibraryTrack]
    let release: LibraryRelease?
    var id: String { track.id }
}

@MainActor
final class LibraryModel: NSObject, ObservableObject, @preconcurrency AVAudioPlayerDelegate {
    var beforePlayback: (() -> Void)?
    private var deferredStart = false
    @Published private(set) var recent: [String] = []
    @Published private(set) var favorites: [String] = []
    @Published private(set) var pins: [String] = []

    @Published private(set) var downloads = Set<String>()
    @Published private(set) var saving = Set<String>()

    private func savedURL(_ id: String) -> URL? {
        guard let root = cacheURL?.deletingLastPathComponent() else { return nil }
        let file = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(key, isDirectory: true).appendingPathComponent(file)
    }

    func canPlay(_ track: LibraryTrack) -> Bool {
        downloads.contains(track.id) || (online && track.available)
    }

    func toggleDownload(_ track: LibraryTrack, api: RemoteAPI) async {
        guard let url = savedURL(track.id), !saving.contains(track.id) else { return }
        let expected = generation
        saving.insert(track.id)
        defer { if generation == expected { saving.remove(track.id) } }
        do {
            if downloads.contains(track.id) {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                downloads.remove(track.id)
            } else {
                let temp = try await api.libraryAudio(track.id, name: track.name)
                defer { removeAudio(temp) }
                guard expected == generation else { return }
                var folder = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var attrs = URLResourceValues()
                attrs.isExcludedFromBackup = true
                try folder.setResourceValues(attrs)
                try FileManager.default.moveItem(at: temp, to: url)
                downloads.insert(track.id)
            }
            UserDefaults.standard.set(Array(downloads), forKey: key + ".downloads")
        } catch {
            if expected == generation { self.error = error.localizedDescription }
        }
    }

    // The active player owns only a disposable hard link, never the saved original.
    private func playableURL(_ id: String, name: String, api: RemoteAPI) async throws -> URL {
        if downloads.contains(id), let url = savedURL(id), FileManager.default.fileExists(atPath: url.path) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let link = folder.appendingPathComponent("audio").appendingPathExtension((name as NSString).pathExtension)
            do {
                try FileManager.default.linkItem(at: url, to: link)
                return link
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
        return try await api.libraryAudio(id, name: name)
    }

    func favorite(_ id: String) {
        favorites = favorites.contains(id) ? favorites.filter { $0 != id } : [id] + favorites
        UserDefaults.standard.set(favorites, forKey: key + ".favorites")
    }

    func pin(_ id: String) {
        pins = pins.contains(id) ? pins.filter { $0 != id } : [id] + pins
        UserDefaults.standard.set(pins, forKey: key + ".pins")
    }

    func yieldPlayback() {
        guard current != nil else { return }
        deferredStart = loading
        pauseForSystem()
        removeRemoteCommands()
    }

    func advance() {
        if let api = playbackAPI { step(1, api: api) }
    }

    @Published var snapshot: LibrarySnapshot?
    @Published var online = false
    @Published var editing = false
    @Published var error: String?
    @Published var current: LibraryTrack?
    @Published var currentMaster = false
    @Published var playing = false
    @Published var loading = false
    let progress = LibraryPlaybackProgress()
    var position: Double {
        get { progress.position }
        set { if abs(progress.position - newValue) > 0.001 { progress.position = newValue } }
    }
    @Published var length = 0.0
    @Published var embeddedArtwork: UIImage?
    @Published private(set) var artworkColors = LibraryArtworkPalette.fallback
    @Published private(set) var routeName = "Audio output"
    @Published private(set) var routeIcon = "speaker.wave.2"

    func refreshOutputRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let name = outputs.map(\.portName).joined(separator: " · ")
        routeName = name.isEmpty ? "Audio output" : name
        switch outputs.first?.portType {
        case .some(.bluetoothA2DP), .some(.bluetoothLE), .some(.bluetoothHFP):
            let device = name.lowercased().filter { $0.isLetter }
            if device.contains("airpodspro") { routeIcon = "airpodspro" }
            else if device.contains("airpodsmax") { routeIcon = "airpodsmax" }
            else if device.contains("airpods") { routeIcon = "airpods" }
            else { routeIcon = "headphones" }
        case .some(.headphones): routeIcon = "headphones"
        case .some(.airPlay): routeIcon = "airplay.audio"
        case .some(.carAudio): routeIcon = "car"
        default: routeIcon = "speaker.wave.2"
        }
    }

    func handleRouteChange(_ notification: Notification) {
        refreshOutputRoute()
        if let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
           reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
            // Don't unexpectedly continue through the speaker after unplugging headphones.
            pauseForSystem()
            resumeAfterInterruption = false
        }
    }
    @Published var autoMatching = false
    private var artworkTask: Task<Void, Never>?
    private var scrubbing = false
    private var resumeAfterScrub = false
    @Published var waveform: WaveformEnvelope?
    private var waveformTask: Task<Void, Never>?
    var player: AVAudioPlayer?
    private var audioURL: URL?
    private var playbackTask: Task<Void, Never>?
    private var playbackAPI: RemoteAPI?
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    private var commandGeneration = UUID()
    private var resumeAfterInterruption = false
    private var transferTaskID = UIBackgroundTaskIdentifier.invalid
    private var prefetchTask: Task<Void, Never>?
    private var prefetchID = UUID()
    private struct CachedAudio {
        let trackID: String
        let master: Bool
        let url: URL
    }
    private var prefetched: CachedAudio?
    private var prefetchTarget: String?
    private var key = ""
    private var generation = UUID()
    @Published private(set) var queue: [LibraryTrack] = []
    enum Loop: String { case off = "Off", all = "All", one = "One" }
    @Published private(set) var loop: Loop = .off
    @Published private(set) var shuffleOn = false
    @Published private(set) var sleepUntil: Date?
    @Published private(set) var stopAfterTrack = false
    private var sleeper: Task<Void, Never>?
    private var originalOrder: [String] = []
    var canAdvance: Bool { upcoming.contains(where: \.available) || (loop == .all && queue.contains(where: \.available)) }
    func cycleLoop() {
        loop = loop == .off ? .all : (loop == .all ? .one : .off)
        refreshRemoteCommands()
    }
    func toggleShuffle() {
        var values = upcoming
        if shuffleOn {
            let ranks = Dictionary(originalOrder.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
            values.sort { ranks[$0.id, default: Int.max] < ranks[$1.id, default: Int.max] }
            originalOrder = []
        } else {
            guard values.count > 1 else { return }
            originalOrder = values.map(\.id)
            values.shuffle()
            if values.map(\.id) == originalOrder { values.swapAt(0, 1) }
        }
        shuffleOn.toggle()
        replaceUpcoming(values)
    }
    func setSleep(_ minutes: Int) {
        sleeper?.cancel()
        sleeper = nil
        stopAfterTrack = minutes == -1
        sleepUntil = nil
        guard minutes > 0 else { return }
        sleepUntil = Date().addingTimeInterval(Double(minutes * 60))
        sleeper = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.sleepUntil = nil
            self.pauseForSystem()
            if self.loading { self.stop() }
        }
    }
    func enqueue(_ track: LibraryTrack, next: Bool) {
        queue.removeAll { $0.id == track.id && $0.id != current?.id }
        guard track.id != current?.id else { return }
        if next, let index = queue.firstIndex(where: { $0.id == current?.id }) {
            queue.insert(track, at: index + 1)
        } else { queue.append(track) }
        queueChanged()
    }

    var upcoming: [LibraryTrack] {
        LibraryQueueOrder.upcoming(queue, current: current?.id)
    }

    func moveUpcoming(from offsets: IndexSet, to destination: Int) {
        replaceUpcoming(LibraryQueueOrder.moving(upcoming, from: offsets, to: destination))
    }

    func removeUpcoming(at offsets: IndexSet) {
        replaceUpcoming(LibraryQueueOrder.removing(upcoming, at: offsets))
    }

    func removeUpcoming(_ track: LibraryTrack) {
        replaceUpcoming(upcoming.filter { $0.id != track.id })
    }

    func clearUpcoming() { replaceUpcoming([]) }

    private func replaceUpcoming(_ next: [LibraryTrack]) {
        queue = LibraryQueueOrder.replacingUpcoming(queue, current: current?.id, with: next)
        queueChanged()
    }

    private func queueChanged() {
        refreshRemoteCommands()
        publishNowPlaying()
        prefetchNext()
    }

    private var cacheURL: URL? {
        guard !key.isEmpty, let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let directory = root.appendingPathComponent("LibraryCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(key + ".json")
    }

    func connect(_ token: String) {
        let next = token.isEmpty ? "" : SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        guard key != next else { return }
        stop()
        generation = UUID()
        online = false
        editing = false
        autoMatching = false
        key = next
        saving = []
        downloads = Set(UserDefaults.standard.stringArray(forKey: key + ".downloads") ?? [])
        recent = UserDefaults.standard.stringArray(forKey: key + ".recent") ?? []
        favorites = UserDefaults.standard.stringArray(forKey: key + ".favorites") ?? []
        pins = UserDefaults.standard.stringArray(forKey: key + ".pins") ?? []
        snapshot = cacheURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(LibrarySnapshot.self, from: $0) }
    }

    func apply(_ value: LibrarySnapshot) {
        // A slower refresh must not overwrite a newer release edit.
        if let previous = snapshot, value.enabled, previous.enabled {
            if value.revision < previous.revision { return }
            if value.revision == previous.revision,
               (value.scanned_at ?? 0) < (previous.scanned_at ?? 0) { return }
        }
        snapshot = value
        if let current {
            let rows = Dictionary(uniqueKeysWithValues: value.tracks.map { ($0.id, $0) })
            queue = queue.map { rows[$0.id] ?? $0 }
            if let updated = rows[current.id], updated != current {
                self.current = updated
                publishNowPlaying()
            }
        }
        if let url = cacheURL, let data = try? JSONEncoder().encode(value) {
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func fetch(_ api: RemoteAPI, refresh: Bool = false) async {
        let expected = generation
        do {
            let value: LibrarySnapshot
            if refresh { value = try await api.refreshLibrary() }
            else { value = try await api.library() }
            guard !Task.isCancelled, expected == generation else { return }
            apply(value)
            online = true
        } catch {
            guard !Task.isCancelled, expected == generation else { return }
            online = false
            if refresh || self.error == nil && snapshot == nil { self.error = error.localizedDescription }
        }
    }

    func edit(_ api: RemoteAPI, _ edit: LibraryEdit) async -> Bool {
        guard online, !editing else { return false }
        let expected = generation
        editing = true
        defer { if expected == generation { editing = false } }
        do {
            let value = try await api.editLibrary(edit)
            guard expected == generation else { return false }
            apply(value)
            return true
        } catch {
            guard expected == generation else { return false }
            self.error = error.localizedDescription
            return false
        }
    }

    func autoMatch(_ api: RemoteAPI) async {
        guard online, !autoMatching else { return }
        let expected = generation
        autoMatching = true
        defer { if expected == generation { autoMatching = false } }
        do {
            var value = try await api.autoMatchLibrary()
            guard expected == generation else { return }
            apply(value)
            // The Mac queues work behind active mastering, and publishes progress.
            // Continue regular background polling if the scan takes over two minutes.
            for _ in 0..<120 {
                if value.matching != true { return }
                try await Task.sleep(for: .seconds(1))
                value = try await api.library()
                guard expected == generation else { return }
                apply(value)
                if value.matching != true { return }
            }
        } catch is CancellationError {
        } catch {
            guard expected == generation else { return }
            self.error = "Auto match could not start. Check that the Mac server is updated. " + error.localizedDescription
        }
    }

    func play(_ track: LibraryTrack, master: Bool, api: RemoteAPI, queue tracks: [LibraryTrack]? = nil, resume: Double = 0) {
        deferredStart = false
        if let tracks { queue = tracks; shuffleOn = false; originalOrder = [] }
        // Maintain an actual queue even when starting a single song or changing versions.
        if !queue.contains(where: { $0.id == track.id }) { queue = [track]; shuffleOn = false; originalOrder = [] }
        playbackTask?.cancel()
        endTransferTask()
        let cached = prefetched.flatMap { $0.trackID == track.id && $0.master == master ? $0.url : nil }
        if cached != nil { prefetched = nil } // ownership moves to the active player
        cancelPrefetch()
        waveformTask?.cancel(); waveform = nil
        artworkTask?.cancel(); embeddedArtwork = nil; artworkColors = LibraryArtworkPalette.fallback
        scrubbing = false; resumeAfterScrub = false; resumeAfterInterruption = false
        let request = UUID()
        playbackID = request
        player?.delegate = nil
        player?.stop()
        player = nil
        cleanupAudio()
        current = track
        refreshOutputRoute()
        currentMaster = master
        playbackAPI = api
        playing = false
        position = 0
        length = 0
        loading = true
        refreshRemoteCommands()
        publishNowPlaying()
        let id = master ? track.master_id : track.id
        let name = master ? track.master_name : track.name
        guard let id, let name else {
            if let cached { removeAudio(cached) }
            playbackFailed(RemoteError(message: "The selected audio version is unavailable."))
            return
        }
        // A prefetched file starts synchronously rather than losing the audio
        // background assertion between tracks.
        if let cached {
            do { try startAudio(cached, resume: resume, request: request) }
            catch { playbackFailed(error) }
            return
        }
        beginTransferTask(request: request)
        playbackTask = Task {
            defer { if playbackID == request { endTransferTask() } }
            do {
                let url = try await playableURL(id, name: name, api: api)
                guard !Task.isCancelled, playbackID == request else { removeAudio(url); return }
                try startAudio(url, resume: resume, request: request)
            } catch {
                guard !Task.isCancelled, playbackID == request else { return }
                playbackFailed(error)
            }
        }
    }

    private func startAudio(_ url: URL, resume: Double, request: UUID) throws {
        audioURL = url
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback)
        try session.setActive(true)
        refreshOutputRoute()
        let next = try AVAudioPlayer(contentsOf: url)
        next.delegate = self
        next.prepareToPlay()
        player = next
        length = next.duration
        next.currentTime = min(max(0, resume), max(0, next.duration - 0.1))
        position = next.currentTime
        loading = false
        if deferredStart { return }
        beforePlayback?()
        guard next.play() else { throw RemoteError(message: "iOS could not start audio playback.") }
        playing = true
        rememberCurrent()
        installRemoteCommands()
        refreshRemoteCommands()
        publishNowPlaying()
        prefetchNext()
        artworkTask = Task {
            let asset = AVURLAsset(url: url)
            guard let metadata = try? await asset.load(.commonMetadata),
                  let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).first,
                  let data = try? await item.load(.dataValue),
                  data.count <= 20 * 1024 * 1024,
                  !Task.isCancelled, playbackID == request else { return }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 640
                  ] as CFDictionary) else { return }
            artworkColors = LibraryArtworkPalette.colors(from: image)
            embeddedArtwork = UIImage(cgImage: image)
            publishNowPlaying()
        }
        waveformTask = Task {
            let reader = Task.detached(priority: .utility) { try WaveformEnvelope.read(url, count: 120) }
            let envelope = await withTaskCancellationHandler(operation: { try? await reader.value }, onCancel: { reader.cancel() })
            guard !Task.isCancelled, playbackID == request else { return }
            waveform = envelope
        }
    }

    private func playbackFailed(_ failure: Error) {
        player?.delegate = nil
        player?.stop()
        player = nil
        loading = false
        playing = false
        cleanupAudio()
        cancelPrefetch()
        removeRemoteCommands()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        error = failure.localizedDescription
    }

    // Only one additional track is downloaded, into the same temporary,
    // authenticated file storage as the active track. There is no bulk cache.
    private func prefetchNext() {
        guard player != nil, let api = playbackAPI, let next = upcoming.first(where: \.available) else {
            cancelPrefetch()
            return
        }
        let master = currentMaster && next.master_id != nil
        let id = master ? next.master_id : next.id
        let name = master ? next.master_name : next.name
        guard let id, let name else { cancelPrefetch(); return }
        let target = next.id + (master ? ":master" : ":source")
        if prefetchTarget == target { return }
        cancelPrefetch()
        prefetchTarget = target
        let expected = prefetchID
        prefetchTask = Task {
            do {
                let url = try await playableURL(id, name: name, api: api)
                guard !Task.isCancelled, prefetchID == expected else { removeAudio(url); return }
                prefetched = CachedAudio(trackID: next.id, master: master, url: url)
            } catch {
                if prefetchID == expected { prefetchTarget = nil }
                // A failed look-ahead should not interrupt the current song.
            }
        }
    }

    private func cancelPrefetch() {
        prefetchID = UUID()
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchTarget = nil
        if let prefetched { removeAudio(prefetched.url) }
        prefetched = nil
    }

    private func beginTransferTask(request: UUID) {
        transferTaskID = UIApplication.shared.beginBackgroundTask(withName: "AudioMaster next audio") { [weak self] in
            Task { @MainActor in
                guard let self, self.playbackID == request, self.transferTaskID != .invalid, self.loading else { return }
                self.playbackTask?.cancel()
                self.playbackID = UUID()
                self.playbackFailed(RemoteError(message: "The next track could not finish downloading in the background."))
                self.endTransferTask()
            }
        }
    }

    private func endTransferTask() {
        guard transferTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(transferTaskID)
        transferTaskID = .invalid
    }

    private var playbackID = UUID()
    private func removeAudio(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func cleanupAudio() {
        if let audioURL { removeAudio(audioURL) }
        audioURL = nil
    }

    func stop() {
        let ownedSession = player != nil || !commandTargets.isEmpty
        playbackID = UUID()
        playbackTask?.cancel()
        endTransferTask()
        cancelPrefetch()
        waveformTask?.cancel(); waveform = nil
        artworkTask?.cancel(); embeddedArtwork = nil; artworkColors = LibraryArtworkPalette.fallback
        scrubbing = false; resumeAfterScrub = false; resumeAfterInterruption = false
        player?.delegate = nil
        player?.stop()
        player = nil
        cleanupAudio()
        current = nil
        loading = false
        playing = false
        position = 0
        length = 0
        setSleep(0); shuffleOn = false; originalOrder = []; loop = .off
        queue = []
        playbackAPI = nil
        removeRemoteCommands()
        if ownedSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func rememberCurrent() {
        guard let id = current?.id else { return }
        recent = Array(([id] + recent.filter { $0 != id }).prefix(12))
        UserDefaults.standard.set(recent, forKey: key + ".recent")
    }

    func toggle() {
        guard let player, !scrubbing else { return }
        if player.isPlaying { pauseForSystem() }
        else { resumePlayback() }
    }

    private func resumePlayback() {
        guard let player, !scrubbing, !loading else { return }
        resumeAfterInterruption = false
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if player.currentTime >= player.duration - 0.05 || position >= length - 0.05 {
                player.currentTime = 0
            }
            position = player.currentTime
            beforePlayback?()
            playing = player.play()
            if playing { installRemoteCommands(); rememberCurrent(); prefetchNext() }
        } catch { self.error = error.localizedDescription; playing = false }
        refreshRemoteCommands()
        publishNowPlaying()
    }

    private func pauseForSystem() {
        resumeAfterInterruption = false
        resumeAfterScrub = false
        player?.pause()
        playing = false
        if !scrubbing, let player { position = player.currentTime }
        refreshRemoteCommands()
        publishNowPlaying()
    }

    func handleInterruption(_ notification: Notification) {
        guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw), player != nil else { return }
        switch type {
        case .began:
            let shouldResume = playing && !scrubbing
            pauseForSystem()
            resumeAfterInterruption = shouldResume
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            let shouldResume = resumeAfterInterruption && options.contains(.shouldResume)
            resumeAfterInterruption = false
            if shouldResume { resumePlayback() }
        @unknown default: break
        }
    }

    func beginScrub() {
        guard let player, !scrubbing else { return }
        resumeAfterScrub = player.isPlaying
        scrubbing = true
        player.pause()
        refreshRemoteCommands()
        publishNowPlaying()
    }

    func previewScrub(_ value: Double) {
        guard value.isFinite, player != nil else { return }
        if !scrubbing { beginScrub() }
        position = min(max(0, value), length)
    }

    func endScrub() {
        guard scrubbing else { return }
        scrubbing = false
        let resume = resumeAfterScrub
        resumeAfterScrub = false
        guard let player else { return }
        player.currentTime = min(position, player.duration)
        if resume && player.currentTime < player.duration { playing = player.play() }
        else { playing = false }
        refreshRemoteCommands()
        publishNowPlaying()
    }

    private func remoteSeek(_ value: Double) {
        guard value.isFinite, let player, !loading, !scrubbing else { return }
        let wasPlaying = player.isPlaying
        player.currentTime = min(max(0, value), player.duration)
        position = player.currentTime
        if wasPlaying && player.currentTime >= player.duration {
            player.pause()
            playing = false
        }
        refreshRemoteCommands()
        publishNowPlaying()
    }

    func tick() {
        guard let player, !scrubbing else { return }
        if playing || position < length - 0.05 { position = player.currentTime }
        // Completion is delivered by AVAudioPlayerDelegate even with the screen
        // locked. The foreground timer only updates the visible playhead.
    }

    func audioPlayerDidFinishPlaying(_ ended: AVAudioPlayer, successfully flag: Bool) {
        guard player === ended else { return }
        if !flag {
            playbackFailed(RemoteError(message: "Audio playback ended with a decoding error."))
            return
        }
        if stopAfterTrack || (sleepUntil.map { $0 <= Date() } ?? false) {
            setSleep(0)
            playing = false
            position = length
            cancelPrefetch()
        } else if loop == .one {
            ended.currentTime = 0
            position = 0
            playing = ended.play()
        } else if canAdvance, let api = playbackAPI {
            step(1, api: api)
            return
        } else {
            playing = false
            position = length
            cancelPrefetch()
        }
        refreshRemoteCommands()
        publishNowPlaying()
    }

    func audioPlayerDecodeErrorDidOccur(_ ended: AVAudioPlayer, error failure: Error?) {
        guard player === ended else { return }
        playbackFailed(failure ?? RemoteError(message: "Could not decode this audio file."))
    }

    func previous(api: RemoteAPI) {
        guard let player, !loading, !scrubbing else { return }
        if player.currentTime > 3 || LibraryQueueOrder.adjacent(queue, current: current?.id, direction: -1, available: \.available) == nil {
            remoteSeek(0)
        } else { step(-1, api: api) }
    }

    func step(_ delta: Int, api: RemoteAPI) {
        let adjacent = LibraryQueueOrder.adjacent(queue, current: current?.id, direction: delta, available: \.available)
        let wrap = delta > 0 && loop == .all ? queue.first(where: \.available) : nil
        guard let track = adjacent ?? wrap else { return }
        play(track, master: currentMaster && track.master_id != nil, api: api)
    }

    // The shared iOS media session exposes the actual player to the OS.
    // Only the Library owns these targets, and releases them on Studio takeover.
    private func installRemoteCommands() {
        guard commandTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        let expected = commandGeneration
        func add(_ command: MPRemoteCommand, action: @escaping @MainActor (LibraryModel, MPRemoteCommandEvent) -> Void) {
            let target = command.addTarget { [weak self] event in
                guard self != nil else { return .commandFailed }
                Task { @MainActor [weak self] in
                    guard let self, self.commandGeneration == expected else { return }
                    action(self, event)
                }
                return .success
            }
            commandTargets.append((command, target))
        }
        add(center.playCommand) { model, _ in model.resumePlayback() }
        add(center.pauseCommand) { model, _ in model.pauseForSystem() }
        add(center.togglePlayPauseCommand) { model, _ in model.toggle() }
        add(center.nextTrackCommand) { model, _ in
            if let api = model.playbackAPI { model.step(1, api: api) }
        }
        add(center.previousTrackCommand) { model, _ in
            if let api = model.playbackAPI { model.previous(api: api) }
        }
        add(center.changePlaybackPositionCommand) { model, event in
            if let seek = event as? MPChangePlaybackPositionCommandEvent { model.remoteSeek(seek.positionTime) }
        }
    }

    private func refreshRemoteCommands() {
        guard !commandTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        let ready = player != nil && !loading && !scrubbing
        center.playCommand.isEnabled = ready && !playing
        center.pauseCommand.isEnabled = ready && playing
        center.togglePlayPauseCommand.isEnabled = ready
        center.changePlaybackPositionCommand.isEnabled = ready
        center.nextTrackCommand.isEnabled = ready && canAdvance
        center.previousTrackCommand.isEnabled = ready
    }

    private func removeRemoteCommands() {
        commandGeneration = UUID()
        guard !commandTargets.isEmpty else { return }
        for (command, target) in commandTargets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        commandTargets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private lazy var defaultSystemArtwork: UIImage = {
        let size = CGSize(width: 512, height: 512)
        return UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor(red: 0.025, green: 0.04, blue: 0.08, alpha: 1).cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            cg.setFillColor(UIColor(white: 0.055, alpha: 1).cgColor)
            cg.fillEllipse(in: CGRect(x: 16, y: 16, width: 480, height: 480))
            for i in 0..<12 {
                let inset = CGFloat(26 + i * 11)
                cg.setStrokeColor(UIColor(white: 1, alpha: i % 3 == 0 ? 0.16 : 0.07).cgColor)
                cg.strokeEllipse(in: CGRect(x: inset, y: inset, width: 512 - 2 * inset, height: 512 - 2 * inset))
            }
            cg.setFillColor(UIColor(libraryAccent).cgColor)
            cg.fillEllipse(in: CGRect(x: 179, y: 179, width: 154, height: 154))
            cg.setFillColor(UIColor.black.cgColor)
            cg.fillEllipse(in: CGRect(x: 247, y: 247, width: 18, height: 18))
        }
    }()

    private func publishNowPlaying() {
        guard !commandTargets.isEmpty, let current else { return }
        let cover = embeddedArtwork ?? defaultSystemArtwork
        let elapsed = player?.isPlaying == true ? (player?.currentTime ?? position) : position
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.title,
            MPMediaItemPropertyArtist: current.artist.isEmpty ? "AudioMaster" : current.artist,
            MPMediaItemPropertyPlaybackDuration: length,
            MPMediaItemPropertyArtwork: MPMediaItemArtwork(boundsSize: cover.size) { _ in cover },
            MPNowPlayingInfoPropertyElapsedPlaybackTime: min(max(0, elapsed), length),
            MPNowPlayingInfoPropertyPlaybackRate: player?.isPlaying == true ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyPlaybackQueueCount: queue.count
        ]
        if let index = queue.firstIndex(where: { $0.id == current.id }) {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

}

struct LibraryView: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var model: LibraryModel
    @Binding var expandedPlayer: Bool
    let active: Bool
    let sendToWorkspace: (URL) -> Void
    @AppStorage("libraryList") private var listLayout = false
    @AppStorage("librarySort") private var sort = "project"
    @State private var search = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [String] = []
    @State private var query = ""
    @State private var filter = "all"
    @State private var creation: String?
    @State private var parent: String?
    @State private var title = ""
    @State private var addTo: LibraryRelease?
    @State private var matchTrack: LibraryTrack?
    @State private var trackActions: TrackActionTarget?
    @State private var pendingTrackAction: (() -> Void)?
    @Namespace private var playerTransition
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var downloadInProgress = false
    @State private var importTask: Task<Void, Never>?
    @State private var focusedRelease: String?
    @State private var moveRelease: LibraryRelease?
    @State private var removeRelease: LibraryRelease?
    @State private var trackEditor: LibraryTrack?
    @State private var trackEditorNotes = false
    @State private var trackText = ""
    @State private var detailTrack: LibraryTrack?
    @State private var assignTrack: LibraryTrack?
    @State private var playerProjects: LibraryTrack?
    @State private var audioProject: LibraryRelease?
    @State private var uploading = false
    @State private var lyricTrack: LibraryTrack?
    @State private var delivery: DeliverySheet?
    @State private var fileImport = false
    @State private var coverRelease: String?
    @State private var pickingArtwork = false
    @State private var shareAudio: URL?
    @State private var showQueue = false
    @State private var queueHeight: PresentationDetent = .fraction(0.64)
    @AppStorage("libraryWaveform") private var showWaveform = true
    @State private var queueEditing: EditMode = .inactive
    @State private var matchSearch = ""
    @State private var edgeStartCount: Int?
    private let clock = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private var api: RemoteAPI? { try? RemoteAPI(address: workspace.address, token: workspace.token) }
    private var canEdit: Bool { model.online && !model.editing && model.snapshot?.enabled == true }
    private var tracks: [LibraryTrack] { model.snapshot?.tracks ?? [] }
    private var releases: [LibraryRelease] { model.snapshot?.releases ?? [] }
    private var originals: [LibraryTrack] { tracks.filter(\.isOriginal) }
    private var masteredCount: Int { originals.filter { $0.status == "mastered" }.count }
    private var matching: Bool { model.autoMatching || model.snapshot?.matching == true }
    private var reviewCount: Int { originals.filter { $0.status == "review" }.count }
    private var inventoryComplete: Bool {
        model.snapshot?.root_status?["original"] == "complete" && model.snapshot?.root_status?["mastered"] == "complete"
    }

    var body: some View {
        NavigationStack(path: $path) {
            overview
                .navigationTitle("Library")
                .navigationDestination(for: String.self) { id in
                    if id == "tracks" { catalogue }
                    else if let release = releases.first(where: { $0.id == id }) {
                        if release.folder { folderPage(release) }
                        else { releasePage(release) }
                    } else { ContentUnavailableView("Collection unavailable", systemImage: "folder.badge.questionmark") }
                }
        }
        .overlay(alignment: .leading) {
            if !path.isEmpty {
                Color.clear.frame(width: 18).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 24, coordinateSpace: .global)
            .onChanged { value in
                if value.startLocation.x < 25 && edgeStartCount == nil { edgeStartCount = path.count }
            }
            .onEnded { value in
                defer { edgeStartCount = nil }
                if let count = edgeStartCount, count == path.count, count > 0,
                   value.translation.width > 85, abs(value.translation.height) < 55 {
                    path.removeLast()
                }
            })
            }
        }
        .overlay(alignment: .bottom) { if model.current != nil { miniPlayer } }
        .overlay(alignment: .top) { if uploading { ProgressView("Importing audio…").padding().background(.regularMaterial, in: Capsule()) } }
        .background(libraryBackground)
        .tint(libraryAccent)
        .task(id: "\(active)-\(scenePhase == .active)-\(workspace.address)-\(workspace.token)") {
            model.connect(workspace.token)
            guard active, scenePhase == .active, let api else { return }
            while !Task.isCancelled {
                await model.fetch(api)
                let waiting = model.snapshot?.enabled == true && (model.snapshot?.scanning == true || model.snapshot?.matching == true || model.snapshot?.scanned_at == nil)
                try? await Task.sleep(for: .seconds(waiting ? 3 : 30))
            }
        }
        .onChange(of: workspace.token) { _, _ in path = [] }
        .onReceive(clock) { _ in if active, scenePhase == .active { model.tick() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { model.endScrub() }
        }
        .sheet(isPresented: $expandedPlayer) {
            if reduceMotion { fullPlayer.presentationDragIndicator(.visible) }
            else {
                fullPlayer.presentationDragIndicator(.visible)
                    .navigationTransition(.zoom(sourceID: "library-player", in: playerTransition))
            }
        }
        .sheet(item: $addTo) { release in
            TrackChooser(tracks: tracks, initial: release.track_ids) { ids in
                guard let api, let revision = model.snapshot?.revision else { return false }
                return await model.edit(api, LibraryEdit(revision: revision, action: "tracks", id: release.id, track_ids: ids))
            }
        }
        .sheet(item: $matchTrack) { track in matchPicker(track).onDisappear { matchSearch = "" } }
        .sheet(item: $trackActions, onDismiss: {
            let action = pendingTrackAction
            pendingTrackAction = nil
            action?()
        }) { target in
            trackActionSheet(target)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(libraryBackground)
        }
        .sheet(item: $detailTrack) { track in trackDetails(track) }
        .sheet(item: $assignTrack) { track in projectMembership(track) }
        .sheet(item: expandedPlayer ? .constant(nil) : $trackEditor) { track in editor(track) }
        .sheet(item: expandedPlayer ? .constant(nil) : $lyricTrack) { track in lyricView(track) }
        .sheet(item: expandedPlayer ? .constant(nil) : $delivery) { item in item }
        .sheet(item: $audioProject) { release in
            AudioDocumentPicker(multiple: true) { selection in
                let urls = selection ?? []
                audioProject = nil
                guard let api, !urls.isEmpty else { return }
                uploading = true
                Task {
                    defer { uploading = false }
                    var failures = [String]()
                    for url in urls {
                        do { model.apply(try await api.uploadToProject(url, release: release.id)) }
                        catch { failures.append(url.lastPathComponent + " — " + error.localizedDescription) }
                    }
                    if !failures.isEmpty { model.error = failures.joined(separator: "\n") }
                }
            }
        }
        .fileImporter(isPresented: $fileImport, allowedContentTypes: [.json]) { importDocument($0, release: nil) }
        .fileImporter(isPresented: $pickingArtwork, allowedContentTypes: [.image]) { result in
            importDocument(result, release: coverRelease)
            coverRelease = nil
        }
        .alert(creation == "rename" ? "Rename collection" : "New \(creation ?? "collection")", isPresented: Binding(
            get: { creation != nil }, set: { if !$0 { creation = nil } })) {
            TextField("Name", text: $title)
            Button("Save") { createOrRename() }
            Button("Cancel", role: .cancel) { creation = nil }
        }
        .alert("Library", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .sheet(isPresented: Binding(get: { shareAudio != nil && !expandedPlayer }, set: { if !$0 { clearShare() } })) {
            if let url = shareAudio { LibraryShareSheet(url: url) }
        }
        .sheet(item: $moveRelease) { release in movePicker(release) }
        .confirmationDialog("Remove collection?", isPresented: Binding(get: { removeRelease != nil }, set: { if !$0 { removeRelease = nil } })) {
            Button("Remove collection", role: .destructive) {
                guard let release = removeRelease, let api, let revision = model.snapshot?.revision else { return }
                removeRelease = nil
                Task {
                    if await model.edit(api, LibraryEdit(revision: revision, action: "remove", id: release.id)) {
                        if path.last == release.id { path.removeLast() }
                    }
                }
            }
        } message: { Text("Audio files are never deleted. Move nested collections first.") }
    }

    private func editor(_ track: LibraryTrack) -> some View {
            NavigationStack {
                Form {
                    if trackEditorNotes { TextEditor(text: $trackText).frame(minHeight: 180) }
                    else { TextField("Track title", text: $trackText) }
                    Text("Only the library metadata changes. Your audio file stays untouched.").font(.subheadline).foregroundStyle(.secondary)
                }.navigationTitle(trackEditorNotes ? "Track notes" : "Rename track")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { trackEditor = nil } }
                        ToolbarItem(placement: .confirmationAction) { Button("Save") {
                            guard let api, let revision = model.snapshot?.revision else { return }
                            let edit = trackEditorNotes
                                ? LibraryEdit(revision: revision, action: "track_notes", id: track.id, notes: trackText)
                                : LibraryEdit(revision: revision, action: "rename_track", id: track.id, title: trackText)
                            Task { if await model.edit(api, edit) { trackEditor = nil } }
                        }.disabled(!canEdit) }
                    }
            }.presentationDetents([.medium, .large])
        }
    private func importDocument(_ result: Result<URL, Error>, release: String?) {
            do {
                let url = try result.get()
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= (release == nil ? 48 * 1024 : 20 * 1024 * 1024) else { throw RemoteError(message: "File is too large") }
                let data = try Data(contentsOf: url)
                if let release { Task { await saveCover(data, release: release) } }
                else {
                    let items = try JSONDecoder().decode([ReleaseImport].self, from: data)
                    guard let api, let revision = model.snapshot?.revision else { return }
                    Task { _ = await model.edit(api, LibraryEdit(revision: revision, action: "import_releases", imports: items)) }
                }
            } catch { model.error = error.localizedDescription }
        }
    private var homeCollections: [LibraryRelease] {
        let items = releases.filter { search.isEmpty ? $0.parent == nil || model.pins.contains($0.id) : $0.title.localizedCaseInsensitiveContains(search) }
        return items.sorted { a, b in
            let pinned = model.pins.contains(a.id)
            if pinned != model.pins.contains(b.id) { return pinned }
            if sort == "title" { return a.title.localizedStandardCompare(b.title) == .orderedAscending }
            if sort == "count" { return a.track_ids.count > b.track_ids.count }
            return false
        }
    }

    private var libraryShortcuts: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                Button("All tracks", systemImage: "music.note.list") { filter = "all"; query = ""; path.append("tracks") }
                Button("Downloads", systemImage: "arrow.down.circle") { filter = "downloads"; query = ""; path.append("tracks") }
                Button("Favorites", systemImage: "heart.fill") { filter = "favorites"; query = ""; path.append("tracks") }
            }.buttonStyle(.bordered).tint(libraryAccent)
        }
    }

    @ViewBuilder private var recentShelf: some View {
        let recent = model.recent.compactMap { id in tracks.first { $0.id == id } }
        if !recent.isEmpty {
            Text("Recently played").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(recent) { track in
                        Button { play(track, master: false, queue: recent) } label: {
                            VStack(alignment: .leading) {
                                artwork(memberships(track).first).frame(width: 94, height: 94)
                                Text(track.title).lineLimit(1).font(.caption.bold())
                            }.frame(width: 94)
                        }.buttonStyle(.plain).disabled(!model.canPlay(track))
                    }
                }
            }
        }
    }

    private var searchResults: some View {
        let rows = tracks.filter { $0.status != "counterpart" && ($0.title.localizedCaseInsensitiveContains(search) || $0.artist.localizedCaseInsensitiveContains(search)) }
        return LazyVStack(spacing: 14) {
            ForEach(rows) { track in trackRow(track, number: nil, queue: rows) }
        }
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if model.snapshot?.enabled == true {
                    if !model.online || !inventoryComplete || model.snapshot?.notice.isEmpty == false || model.snapshot?.scanning == true { syncStatus }
                    HStack {
                        Image(systemName: "magnifyingglass")
                        TextField("Songs, artists, projects", text: $search)
                        if !search.isEmpty {
                            Button("Clear", systemImage: "xmark.circle.fill") { search = "" }.labelStyle(.iconOnly)
                        }
                    }.padding(12).background(librarySurface, in: Capsule())
                    if search.isEmpty {
                        libraryShortcuts
                        recentShelf
                    } else {
                        searchResults
                    }
                    HStack {
                        Text("Projects").font(.title2.bold())
                        Spacer()
                        Button("Layout", systemImage: listLayout ? "square.grid.2x2" : "list.bullet") { listLayout.toggle() }
                            .labelStyle(.iconOnly)
                        Menu {
                            Picker("Order", selection: $sort) {
                                Text("Library order").tag("project")
                                Text("Title").tag("title")
                                Text("Track count").tag("count")
                            }
                        } label: { Image(systemName: "arrow.up.arrow.down") }.accessibilityLabel("Sort")
                        createMenu(in: nil)
                    }
                    collectionGrid(homeCollections)
                    DisclosureGroup("Library management") {
                        syncStatus
                        autoMatchControls
                        summary
                        Button("Import release tracklists", systemImage: "list.bullet.rectangle") { coverRelease = nil; fileImport = true }.disabled(!canEdit)
                    }
                } else {
                    ContentUnavailableView("Set up your music library", systemImage: "rectangle.stack",
                        description: Text("On your Mac, open Configure-Library.command, select your original and mastered folders, then restart AudioMaster."))
                }
            }.padding(18).padding(.bottom, model.current == nil ? 20 : 100)
        }.background(libraryBackground)
            .refreshable { if let api { await model.fetch(api, refresh: true) } }
            .toolbar { ToolbarItem(placement: .topBarTrailing) { refreshButton } }
    }

    private var syncStatus: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(model.online ? "Mac connected" : "Offline · last synced library", systemImage: model.online ? "checkmark.circle.fill" : "wifi.slash")
                .font(.subheadline.weight(.medium)).foregroundStyle(model.online ? Color.green : .secondary)
            if let value = model.snapshot {
                if value.scanning { Label("Indexing audio…", systemImage: "arrow.trianglehead.clockwise.rotate.90").font(.subheadline) }
                if let date = value.scanned_at { Text("Synced " + Date(timeIntervalSince1970: date).formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                if !value.notice.isEmpty { Text(value.notice).foregroundStyle(.secondary).font(.subheadline) }
            } else if !model.online { Text("Pair with your Mac to load the catalogue.").font(.subheadline).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                countTile("Originals", originals.count, color: .primary)
                countTile("Matched", masteredCount, color: .green)
                countTile("No match", originals.filter { $0.status == "unmastered" }.count, color: .orange)
            }
            ProgressView(value: Double(masteredCount), total: Double(max(1, originals.count))).tint(libraryAccent)
            Text("\(reviewCount) need review · \(tracks.filter { $0.status == "unassigned" }.count) unassigned masters")
                .font(.subheadline).foregroundStyle(.secondary)
            if inventoryComplete {
                Text("\(tracks.filter { !$0.available }.count) unavailable indexed files · \(tracks.filter { $0.available && $0.duration == nil }.count) without duration metadata")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                Label("Availability not fully verified", systemImage: "exclamationmark.triangle")
                    .font(.subheadline).foregroundStyle(.orange)
                Text("Both Mac folders must finish indexing. Counts reflect indexed files only.").font(.subheadline).foregroundStyle(.secondary)
            }
            if !model.online { Text("Last synced counts; reconnect to verify.").font(.subheadline).foregroundStyle(.secondary) }
        }.padding(16).background(librarySurface, in: RoundedRectangle(cornerRadius: 22))
    }

    private var autoMatchControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                guard let api else { return }
                Task { await model.autoMatch(api) }
            } label: {
                HStack {
                    if matching { ProgressView().tint(libraryBackground) }
                    else { Image(systemName: "link.badge.plus") }
                    Text(matching ? "Auto matching…" : "Auto Match All").fontWeight(.semibold)
                    Spacer()
                }.padding(.vertical, 5)
            }.buttonStyle(.borderedProminent).tint(libraryAccent)
                .foregroundStyle(libraryBackground).disabled(!model.online || matching)
            if matching { Text("Rescanning the Mac folders and ranking matches. If mastering is running, this waits for the Mac.").font(.subheadline).foregroundStyle(.secondary) }
            else if (model.snapshot?.match_run ?? 0) > 0 {
                Text("Last auto-match: \(masteredCount) matched · \(reviewCount) to review" + (inventoryComplete ? "" : " · scan incomplete")).font(.subheadline).foregroundStyle(.secondary)
            }
            Button {
                query = ""; filter = "review"
                if path.last != "tracks" { path.append("tracks") }
            } label: {
                HStack {
                    Label("Review ambiguous matches", systemImage: "questionmark.circle")
                    Spacer()
                    Text("\(reviewCount)").monospacedDigit()
                    Image(systemName: "chevron.right")
                }.foregroundStyle(.primary).padding(12)
                    .background(librarySurface, in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain)
        }
    }

    private func countTile(_ name: String, _ count: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(count)").font(.title2.bold().monospacedDigit()).foregroundStyle(color)
            Text(name).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var refreshButton: some View {
        Button { if let api { Task { await model.fetch(api, refresh: true) } } } label: { Image(systemName: "arrow.clockwise") }
            .accessibilityLabel("Refresh library").disabled(api == nil)
    }

    private func createMenu(in folder: String?) -> some View {
        Menu {
            ForEach(["folder", "album", "ep", "single"], id: \.self) { kind in
                Button(kind == "ep" ? "New EP" : "New " + kind, systemImage: kind == "folder" ? "folder.badge.plus" : "plus") {
                    title = ""; parent = folder; creation = kind
                }
            }
        } label: { Label("New", systemImage: "plus.circle.fill") }.disabled(!canEdit)
    }

    private func collectionGrid(_ items: [LibraryRelease]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: listLayout ? 1 : 2), spacing: 18) {
            ForEach(items) { release in
                let rows = release.track_ids.compactMap { id in tracks.first { $0.id == id && model.canPlay($0) } }
                let layout = listLayout ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                layout {
                    ZStack(alignment: .bottomTrailing) {
                        NavigationLink(value: release.id) { artwork(release) }.buttonStyle(.plain)
                        if let first = rows.first, !release.folder {
                            Button { play(first, master: false, queue: rows) } label: {
                                Image(systemName: "play.fill").frame(width: 38, height: 38)
                                    .background(.black.opacity(0.65), in: Circle())
                            }.buttonStyle(.plain).padding(6)
                                .accessibilityLabel("Play " + release.title)
                        }
                    }.frame(width: listLayout ? 66 : nil)
                    NavigationLink(value: release.id) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(release.title).font(.headline).lineLimit(1)
                            Text(release.folder ? "\(releases.filter { $0.parent == release.id }.count) collections" : "\(release.kind.uppercased()) · \(release.track_ids.count) tracks")
                                .font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.plain)
                }.contextMenu {
                    Button(model.pins.contains(release.id) ? "Unpin" : "Pin to Library", systemImage: "pin") { model.pin(release.id) }
                    renameButton(release)
                }
            }
        }
    }

    private func artwork(_ release: LibraryRelease?) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16).fill(librarySurface.gradient)
            if let cover = release?.cover, let bytes = Data(base64Encoded: cover), let image = UIImage(data: bytes) {
                GeometryReader { geometry in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                }
            } else {
                Image(systemName: release?.folder == true ? "folder.fill" : "waveform").font(.system(size: 38, weight: .light)).foregroundStyle(libraryAccent)
            }
        }.aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func folderPage(_ release: LibraryRelease) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack { Text("Projects").font(.title2.bold()); Spacer(); createMenu(in: release.id) }
                collectionGrid(releases.filter { $0.parent == release.id })
                if !releases.contains(where: { $0.parent == release.id }) { Text("Add an album, EP, single or nested folder.").foregroundStyle(.secondary) }
            }.padding(18).padding(.bottom, model.current == nil ? 20 : 100)
        }.background(libraryBackground).navigationTitle(release.title)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { renameButton(release) } }
    }

    private func renameButton(_ release: LibraryRelease) -> some View {
        Menu {
            if !release.folder {
                Button("Distributor sheet", systemImage: "tablecells") {
                    delivery = DeliverySheet(release: release.title, tracks: release.track_ids.compactMap { id in tracks.first { $0.id == id } })
                }
            }
            Button("Rename", systemImage: "pencil") {
                focusedRelease = release.id; title = release.title; creation = "rename"
            }
            Button("Move to folder", systemImage: "folder") { moveRelease = release }
            Button(role: .destructive) { removeRelease = release } label: { Label("Remove collection", systemImage: "trash") }
        } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("Collection actions") }.disabled(!canEdit)
    }

    private func createOrRename() {
        guard let action = creation, let api, let revision = model.snapshot?.revision else { return }
        let edit = action == "rename"
            ? LibraryEdit(revision: revision, action: "rename", id: focusedRelease, title: title)
            : LibraryEdit(revision: revision, action: "create", title: title, kind: action, parent: parent)
        creation = nil
        Task { _ = await model.edit(api, edit) }
    }

    private func releasePage(_ release: LibraryRelease) -> some View {
        let ordered = release.track_ids.compactMap { id in tracks.first(where: { $0.id == id }) }
        return List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    artwork(release).frame(maxWidth: 360).frame(maxWidth: .infinity)
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(release.title).font(.largeTitle.bold())
                            Text("\(release.kind.uppercased()) · \(ordered.count) tracks · \(durationText(ordered.compactMap(\.duration).reduce(0, +)))").foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            if let first = ordered.first(where: { model.canPlay($0) }) { play(first, master: false, queue: ordered) }
                        } label: {
                            Image(systemName: "play.fill").font(.title2).frame(width: 48, height: 48)
                                .background(libraryAccent, in: Circle()).foregroundStyle(.black)
                        }.buttonStyle(.plain).accessibilityLabel("Play project").disabled(!ordered.contains { model.canPlay($0) })
                    }
                    Menu {
                        Button("From Library", systemImage: "music.note.list") { addTo = release }
                        Button("From Files", systemImage: "folder.badge.plus") { audioProject = release }.disabled(uploading)
                    } label: {
                        Label("Add tracks", systemImage: "plus").frame(maxWidth: .infinity, minHeight: 36)
                    }.buttonStyle(.bordered).disabled(!canEdit)
                    DisclosureGroup("Project artwork") {
                        LibraryCoverPicker { item in await updateCover(item, release: release.id) }
                        Button("Cover from Files", systemImage: "folder") { coverRelease = release.id; pickingArtwork = true }
                    }.font(.subheadline).buttonStyle(.borderless).disabled(!canEdit)
                }.padding(.vertical, 8)
            }.listRowBackground(Color.clear).listRowSeparator(.hidden)
            if let unresolved = release.unresolved_titles, !unresolved.isEmpty {
                Section("Needs matching") {
                    ForEach(Array(unresolved.enumerated()), id: \.offset) { _, name in
                        Label(name, systemImage: "questionmark.circle").foregroundStyle(.orange)
                    }
                    Text("No unique local match. Add the correct recording from your library.").font(.subheadline)
                }
            }
            Section {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { index, track in
                    trackRow(track, number: index + 1, queue: ordered.filter(\.available), release: release)
                        .draggable(track.id)
                        .dropDestination(for: String.self) { values, _ in
                            guard let dragged = values.first, dragged != track.id, canEdit,
                                  let from = release.track_ids.firstIndex(of: dragged),
                                  let to = release.track_ids.firstIndex(of: track.id) else { return false }
                            var ids = release.track_ids
                            ids.remove(at: from); ids.insert(dragged, at: min(to, ids.count))
                            changeOrder(release, ids: ids)
                            return true
                        }
                }.onMove { from, to in
                    var ids = ordered.map(\.id); ids.move(fromOffsets: from, toOffset: to)
                    changeOrder(release, ids: ids)
                }.onDelete { offsets in
                    var ids = ordered.map(\.id); ids.remove(atOffsets: offsets)
                    changeOrder(release, ids: ids)
                }
                if ordered.isEmpty { Text("Add tracks to curate this release.").foregroundStyle(.secondary) }
            }
        }.listStyle(.plain).contentMargins(.bottom, model.current == nil ? 20 : 100, for: .scrollContent)
            .scrollContentBackground(.hidden).background(libraryBackground)
            .navigationTitle(release.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { renameButton(release) }
                ToolbarItem(placement: .topBarTrailing) { EditButton().disabled(!canEdit) }
            }
    }

    private func changeOrder(_ release: LibraryRelease, ids: [String]) {
        guard canEdit, let api, let revision = model.snapshot?.revision else { return }
        Task { _ = await model.edit(api, LibraryEdit(revision: revision, action: "tracks", id: release.id, track_ids: ids)) }
    }

    private func matchesFilter(_ track: LibraryTrack) -> Bool {
        switch filter {
        case "downloads": return model.downloads.contains(track.id)
        case "favorites": return model.favorites.contains(track.id)
        case "all": return track.status != "counterpart"
        default: return track.status == filter
        }
    }

    private var filtered: [LibraryTrack] {
        let candidates = tracks.filter { track in
            matchesFilter(track) &&
            (query.isEmpty || [track.title, track.artist, track.name, track.relative].contains(where: { $0.localizedCaseInsensitiveContains(query) }))
        }
        guard filter == "all" else { return candidates }
        var rows = [LibraryTrack]()
        var groups = [String: [Int]]()
        for track in candidates {
            guard let duration = track.duration else { rows.append(track); continue }
            let key = [track.artist, track.title].joined(separator: "\u{0}").lowercased()
            if let index = groups[key]?.first(where: { abs((rows[$0].duration ?? -1) - duration) <= 0.35 }) {
                func rank(_ item: LibraryTrack) -> Int {
                    var score = model.canPlay(item) ? 16 : 0
                    if item.master_id != nil { score += 8 }
                    if item.isOriginal { score += 4 }
                    if item.name.lowercased().hasSuffix(".wav") { score += 2 }
                    return score
                }
                if rank(track) > rank(rows[index]) { rows[index] = track }
            } else {
                groups[key, default: []].append(rows.count)
                rows.append(track)
            }
        }
        return rows
    }

    private var catalogue: some View {
        let rows = filtered
        let playable = rows.filter { model.canPlay($0) }
        return List {
            HStack {
                Menu {
                    Picker("Mastering status", selection: $filter) {
                        Text("All tracks").tag("all")
                        Text("Favorites").tag("favorites")
                        Text("Downloads").tag("downloads")
                        Text("Matched").tag("mastered")
                        Text("No match").tag("unmastered")
                        Text("Review").tag("review")
                        Text("Unassigned").tag("unassigned")
                        Text("Unavailable").tag("unavailable")
                    }
                } label: { Label("\(rows.count) · " + (filter == "all" ? "All" : filter.capitalized), systemImage: "line.3.horizontal.decrease") }
                Spacer()
                Button(matching ? "Matching…" : "Auto Match All") {
                    if let api { Task { await model.autoMatch(api) } }
                }.disabled(!model.online || matching)
            }.font(.subheadline.weight(.medium)).buttonStyle(.borderless)
                .listRowBackground(Color.clear).listRowSeparator(.hidden)
            if reviewCount > 0 && filter != "review" {
                Button("Review \(reviewCount) ambiguous matches") { query = ""; filter = "review" }
                    .font(.subheadline).foregroundStyle(.secondary).listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            if rows.isEmpty { Text("No tracks match this search or filter.").foregroundStyle(.secondary).listRowBackground(Color.clear) }
            ForEach(rows) { track in trackRow(track, number: nil, queue: playable) }
        }.listStyle(.plain).contentMargins(.bottom, model.current == nil ? 20 : 100, for: .scrollContent)
            .searchable(text: $query, prompt: "Titles, artists or folders")
            .navigationTitle("All tracks").scrollContentBackground(.hidden).background(libraryBackground)
    }

    private func statusColor(_ status: String) -> Color {
        status == "mastered" ? .green : status == "unmastered" || status == "review" ? .orange : .secondary
    }

    private func trackRow(_ track: LibraryTrack, number: Int?, queue: [LibraryTrack], release: LibraryRelease? = nil) -> some View {
        let active = model.current?.id == track.id
        return HStack(spacing: 11) {
            Button {
                if active && model.player != nil { model.toggle() }
                else { play(track, master: false, queue: queue) }
            } label: {
                ZStack {
                    if let number {
                        Text("\(number)").font(.callout.monospacedDigit()).foregroundStyle(.secondary).opacity(active ? 0 : 1)
                    } else { queueCover(track) }
                    if active {
                        Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.caption)
                            .padding(7).background(.black.opacity(0.72), in: Circle()).foregroundStyle(playbackAccent)
                    }
                }.frame(width: number == nil ? 46 : 32, height: 46).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!model.canPlay(track)).accessibilityLabel(active && model.playing ? "Pause" : "Play")
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    if active && model.player != nil { model.toggle() }
                    else { play(track, master: false, queue: queue) }
                } label: {
                    Text(track.title).font(.body.weight(.medium)).lineLimit(1).foregroundStyle(active ? playbackAccent : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(!model.canPlay(track))
                Button {
                    if track.isOriginal && track.status == "review" { matchTrack = track }
                    else { play(track, master: false, queue: queue) }
                } label: {
                    HStack(spacing: 5) {
                        if model.downloads.contains(track.id) { Image(systemName: "arrow.down.circle.fill") }
                        Circle().fill(statusColor(track.status)).frame(width: 6, height: 6)
                        Text(track.artist.isEmpty || track.status == "review" ? track.statusLabel : track.artist)
                        if let d = track.duration { Text("· " + durationText(d)).fixedSize() }
                    }.font(.subheadline).lineLimit(1).foregroundStyle(.secondary)
                }.buttonStyle(.plain).disabled(!model.canPlay(track))
            }
            Button { trackActions = TrackActionTarget(track: track, queue: queue, release: release) } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("Actions for " + track.title)
        }.contentShape(Rectangle())
            .contextMenu {
                Button("Get Info", systemImage: "info.circle") { detailTrack = track }
            }
            .frame(minHeight: 52).listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 6))
            .listRowBackground(Color.clear).listRowSeparator(.hidden)
    }

    private func afterTrackActions(_ action: @escaping () -> Void) {
        pendingTrackAction = action
        trackActions = nil
    }

    private func trackActionSheet(_ target: TrackActionTarget) -> some View {
        let track = target.track
        return NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        artwork(memberships(track).first).frame(width: 66, height: 66)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title).font(.headline)
                            if !track.artist.isEmpty { Text(track.artist).font(.subheadline) }
                            Text(track.statusLabel).font(.caption).foregroundStyle(statusColor(track.status))
                        }
                    }
                    let saved = model.downloads.contains(track.id)
                    Button(saved ? "Remove download" : "Download original", systemImage: saved ? "minus.circle" : "arrow.down.circle") {
                        if let api { Task { await model.toggleDownload(track, api: api) } }
                    }.disabled(model.saving.contains(track.id) || (!saved && (!model.online || !track.available)))
                }
                Section("Playback") {
                    Button(model.favorites.contains(track.id) ? "Remove from Favorites" : "Add to Favorites", systemImage: "heart") { model.favorite(track.id) }
                    Button("Play " + (track.isOriginal ? "original" : "audio"), systemImage: "play") {
                        afterTrackActions { play(track, master: false, queue: target.queue) }
                    }.disabled(!model.canPlay(track))
                    if track.master_id != nil {
                        Button("Play matched master", systemImage: "waveform") { afterTrackActions { play(track, master: true, queue: target.queue) } }.disabled(!model.online)
                    }
                    Button("Play next", systemImage: "list.bullet") { afterTrackActions { model.enqueue(track, next: true) } }.disabled(model.current == nil || !track.available)
                    Button("Add to queue", systemImage: "list.bullet") { afterTrackActions { model.enqueue(track, next: false) } }.disabled(model.current == nil || !track.available)
                }
                Section("Track") {
                    Button("Rename track", systemImage: "pencil") { afterTrackActions { editTrack(track, notes: false) } }.disabled(!canEdit)
                    Button("Notes", systemImage: "note.text") { afterTrackActions { editTrack(track, notes: true) } }.disabled(!canEdit)
                    Button("Synced lyrics", systemImage: "quote.bubble") { afterTrackActions { lyricTrack = track } }
                    Button("Get Info", systemImage: "info.circle") { afterTrackActions { detailTrack = track } }
                    Button("Saved in projects", systemImage: "bookmark") { afterTrackActions { assignTrack = track } }.disabled(!canEdit)
                    if track.isOriginal { Button("Review / correct match", systemImage: "link") { afterTrackActions { matchTrack = track } }.disabled(!canEdit) }
                }
                Section("Studio & export") {
                    Button("Open in Studio", systemImage: "waveform.badge.plus") { afterTrackActions { importTrack(track) } }.disabled(!model.online || !track.available || workspace.locked || downloadInProgress)
                    Button("Export audio", systemImage: "square.and.arrow.up") { afterTrackActions { exportTrack(track) } }.disabled(!model.online || !track.available || downloadInProgress)
                    if track.master_id != nil { Button("Export matched master", systemImage: "square.and.arrow.up") { afterTrackActions { exportTrack(track, master: true) } }.disabled(!model.online || downloadInProgress) }
                    if let release = target.release {
                        Button(role: .destructive) { afterTrackActions { changeOrder(release, ids: release.track_ids.filter { $0 != track.id }) } } label: { Label("Remove from release", systemImage: "minus.circle") }.disabled(!canEdit)
                    }
                }
            }.scrollContentBackground(.hidden).background(libraryBackground)
                .navigationTitle("Track actions").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { trackActions = nil } } }
        }
    }

    private func matchPicker(_ track: LibraryTrack) -> some View {
        NavigationStack {
            List {
                Text("Suggested candidates come first. Review competing recordings or search all available masters.").font(.subheadline).foregroundStyle(.secondary)
                Button("Auto Match All", systemImage: "link.badge.plus") {
                    matchTrack = nil
                    if let api { Task { await model.autoMatch(api) } }
                }.disabled(!model.online || matching)
                if track.master_id != nil { Text("Current: " + (track.master_name ?? "Matched master")) }
                let candidates = track.candidate_ids ?? []
                let matches = tracks.filter { $0.kind == "mastered" && $0.available &&
                    (matchSearch.isEmpty || $0.title.localizedCaseInsensitiveContains(matchSearch) || $0.name.localizedCaseInsensitiveContains(matchSearch)) }
                    .sorted { (candidates.firstIndex(of: $0.id) ?? Int.max) < (candidates.firstIndex(of: $1.id) ?? Int.max) }
                ForEach(matches) { master in
                    Button { setMatch(track: track, master: master.id) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(master.title)
                            if master.status == "counterpart" { Text("Already linked · can be shared").font(.caption).foregroundStyle(.secondary) }
                            if candidates.contains(master.id) { Text("Suggested match").font(.subheadline).foregroundStyle(libraryAccent) }
                            Text(master.relative).font(.subheadline).foregroundStyle(.secondary)
                            if let duration = master.duration { Text(durationText(duration)).font(.subheadline).foregroundStyle(.secondary) }
                        }
                    }.disabled(!canEdit)
                }
                if track.master_id != nil {
                    Button("Clear manual override / recalculate") { setMatch(track: track, master: nil) }.disabled(!canEdit)
                }
            }.searchable(text: $matchSearch, prompt: "Find a mastered file").navigationTitle("Correct match")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { matchTrack = nil } } }
        }
    }

    private func movePicker(_ release: LibraryRelease) -> some View {
        NavigationStack {
            List {
                Button("Library root") { move(release, to: nil) }.disabled(!canEdit)
                ForEach(releases.filter { $0.folder && $0.id != release.id }) { folder in
                    Button(folder.title) { move(release, to: folder.id) }.disabled(!canEdit)
                }
            }.navigationTitle("Move collection")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { moveRelease = nil } } }
        }
    }

    private func move(_ release: LibraryRelease, to parent: String?) {
        guard let api, let revision = model.snapshot?.revision else { return }
        Task {
            if await model.edit(api, LibraryEdit(revision: revision, action: "move", id: release.id, parent: parent)) {
                moveRelease = nil
                path = []
            }
        }
    }

    private func setMatch(track: LibraryTrack, master: String?) {
        guard let api, let revision = model.snapshot?.revision else { return }
        Task {
            if await model.edit(api, LibraryEdit(revision: revision, action: "match", original: track.id, master: master)) { matchTrack = nil }
        }
    }

    private func updateCover(_ item: PhotosPickerItem, release: String) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw RemoteError(message: "Could not read artwork") }
            await saveCover(data, release: release)
        } catch { model.error = error.localizedDescription }
    }

    private func saveCover(_ data: Data, release: String) async {
        guard let api, let revision = model.snapshot?.revision else { return }
        do {
            guard data.count <= 20 * 1024 * 1024,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512
                  ] as CFDictionary) else { throw RemoteError(message: "Could not read artwork") }
            let image = UIImage(cgImage: thumbnail)
            let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
            let size = CGSize(width: 256, height: 256)
            let thumb = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                let scale = max(size.width / max(1, image.size.width), size.height / max(1, image.size.height))
                let w = image.size.width * scale, h = image.size.height * scale
                image.draw(in: CGRect(x: (size.width-w)/2, y: (size.height-h)/2, width: w, height: h))
            }
            guard let payload = [0.65, 0.4, 0.2].compactMap({ thumb.jpegData(compressionQuality: $0)?.base64EncodedString() }).first(where: { $0.count <= 48 * 1024 }) else {
                throw RemoteError(message: "Artwork exceeds thumbnail limit")
            }
            _ = await model.edit(api, LibraryEdit(revision: revision, action: "cover", id: release, cover: payload))
        } catch { model.error = error.localizedDescription }
    }

    private func editTrack(_ track: LibraryTrack, notes: Bool) {
        trackEditorNotes = notes; trackText = notes ? (track.notes ?? "") : track.title; trackEditor = track
    }

    private func trackDetails(_ track: LibraryTrack) -> some View {
        NavigationStack {
            List {
                Section("Recording") {
                    LabeledContent("Title", value: track.title)
                    LabeledContent("Original filename", value: track.name)
                    if let reason = track.unavailable_reason { Text(reason).foregroundStyle(.orange) }
                    LabeledContent("Artist", value: track.artist.isEmpty ? "Unknown" : track.artist)
                    LabeledContent("Duration", value: track.duration.map(durationText) ?? "Unknown")
                    LabeledContent("Status", value: track.statusLabel)
                    if let master = track.master_name { LabeledContent("Matched master", value: master) }
                }
                if let measurement = track.measurement {
                    Section("Verified mastering") {
                        ForEach(measurement.keys.sorted(), id: \.self) { key in
                            LabeledContent(key.replacingOccurrences(of: "_", with: " ").capitalized, value: String(format: "%.2f", measurement[key] ?? 0))
                        }
                    }
                }
                if let notes = track.notes, !notes.isEmpty { Section("Notes") { Text(notes) } }
            }.navigationTitle("Track information").toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { detailTrack = nil } }
            }
        }
    }

    private func lyricView(_ track: LibraryTrack) -> some View {
        TimedLyrics(track: track, model: model, progress: model.progress) { text in
            guard canEdit, let api, let revision = model.snapshot?.revision else { return false }
            return await model.edit(api, LibraryEdit(revision: revision, action: "lyrics", id: track.id, lyrics: text))
        }
    }

    private func clearShare() {
        if let url = shareAudio { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        shareAudio = nil
    }

    private func exportTrack(_ track: LibraryTrack, master: Bool = false) {
        guard let api, !downloadInProgress, let id = master ? track.master_id : track.id,
              let name = master ? track.master_name : track.name else { return }
        downloadInProgress = true
        importTask = Task {
            defer { downloadInProgress = false }
            do {
                let url = try await api.libraryAudio(id, name: name)
                guard !Task.isCancelled else { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()); return }
                shareAudio = url
            } catch { if !Task.isCancelled { model.error = error.localizedDescription } }
        }
    }

    private func importTrack(_ track: LibraryTrack) {
        guard let api, !downloadInProgress, !workspace.locked else { return }
        downloadInProgress = true
        importTask = Task {
            defer { downloadInProgress = false }
            do {
                let url = try await api.libraryAudio(track.id, name: track.name)
                guard !Task.isCancelled else { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()); return }
                model.stop()
                sendToWorkspace(url)
            } catch { if !Task.isCancelled { model.error = error.localizedDescription } }
        }
    }

    private func play(_ track: LibraryTrack, master: Bool, queue: [LibraryTrack]) {
        guard let api, master ? model.online : model.canPlay(track) else { return }
        workspace.stopPlaying()
        model.play(track, master: master, api: api, queue: queue.filter { model.canPlay($0) })
    }

    private func memberships(_ track: LibraryTrack) -> [LibraryRelease] {
        releases.filter { !$0.folder && $0.track_ids.contains(track.id) }
    }

    private func projectMembership(_ track: LibraryTrack) -> some View {
        return ProjectMembershipView(track: track, releases: releases, initial: Set(memberships(track).map(\.id)),
                                     revision: model.snapshot?.revision ?? -1) { selected, revision, name, kind in
            guard let api, canEdit else { return false }
            let saved = await model.edit(api, LibraryEdit(revision: revision, action: name == nil ? "set_projects" : "create_and_save",
                                                          id: track.id, title: name, kind: kind, project_ids: selected.sorted()))
            if !saved { model.error = nil; await model.fetch(api) }
            return saved
        }
        .preferredColorScheme(.dark)
    }

    private func projectButton(_ track: LibraryTrack, action: @escaping () -> Void) -> some View {
        let count = memberships(track).count
        return Button(action: action) {
            Image(systemName: count > 0 ? "checkmark.circle.fill" : "plus.circle")
                .font(.title3.weight(.medium))
                .foregroundStyle(count > 0 ? playbackAccent : Color.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Saved in projects")
        .accessibilityValue(count == 0 ? "Not saved" : "\(count) projects")
        .disabled(!canEdit)
    }

    private var playbackSubtitle: String {
        if model.loading { return "Preparing audio…" }
        return model.current?.artist.isEmpty == false ? model.current?.artist ?? "" : (model.currentMaster ? "Matched master" : "Original recording")
    }

    private var outputButton: some View {
        Image(systemName: model.routeIcon).font(.title2.weight(.medium)).foregroundStyle(playbackAccent)
            .frame(width: 44, height: 44).accessibilityHidden(true)
            .overlay { LibraryRoutePicker().frame(width: 44, height: 44) }
    }

    private var miniPlayer: some View {
        VStack(spacing: 3) {
            HStack(spacing: 0) {
                Button { expandedPlayer = true } label: {
                    HStack(spacing: 10) {
                        playerArtwork.frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Text(model.current?.title ?? "").fontWeight(.semibold).layoutPriority(1)
                                if let artist = model.current?.artist, !artist.isEmpty {
                                    Text("· " + artist).foregroundStyle(.secondary)
                                }
                            }.font(.subheadline).lineLimit(1)
                            Text(model.routeName).font(.caption.weight(.medium)).foregroundStyle(playbackAccent).lineLimit(1)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).matchedTransitionSource(id: "library-player", in: playerTransition)
                outputButton
                if let track = model.current { projectButton(track) { assignTrack = track } }
                if model.loading { ProgressView().frame(width: 44, height: 44) }
                else {
                    Button { model.toggle() } label: {
                        Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.title2).frame(width: 44, height: 44)
                    }.buttonStyle(.plain).disabled(model.player == nil).accessibilityLabel(model.playing ? "Pause" : "Play")
                }
            }
            MiniLibraryProgress(progress: model.progress, length: model.length).padding(.horizontal, 9)
        }.padding(.horizontal, 9).padding(.top, 8).padding(.bottom, 4)
        .background {
            LibraryArtworkBackdrop(image: activeArt, colors: activePalette, playing: model.playing && !expandedPlayer && scenePhase == .active, compact: true)
                .clipShape(RoundedRectangle(cornerRadius: 23))
        }.glassEffect(.clear, in: RoundedRectangle(cornerRadius: 23))
        .task(id: projectCover) {
            projectImage = nil
            projectColors = LibraryArtworkPalette.fallback
            if let cover = projectCover, let bytes = Data(base64Encoded: cover),
               let image = UIImage(data: bytes), let cg = image.cgImage {
                projectImage = image
                projectColors = LibraryArtworkPalette.colors(from: cg)
            }
        }.padding(.horizontal, 10).padding(.bottom, 5)
    }

    private var playerMenu: some View {
        Menu {
            if let current = model.current {
                Button("Saved in", systemImage: "checkmark.circle") { playerProjects = current }.disabled(!canEdit)
                if current.master_id != nil {
                    Button(model.currentMaster ? "Play original" : "Play mastered", systemImage: "waveform") {
                        if let api { model.play(current, master: !model.currentMaster, api: api, resume: model.position) }
                    }.disabled(!model.online || model.loading)
                }
                Button("Rename track", systemImage: "pencil") { editTrack(current, notes: false) }.disabled(!canEdit)
                Button("Notes", systemImage: "note.text") { editTrack(current, notes: true) }.disabled(!canEdit)
                Button("Synced lyrics", systemImage: "quote.bubble") { lyricTrack = current }
                Button("Queue", systemImage: "list.bullet") { showQueue = true }
                Button(showWaveform ? "Hide waveform" : "Show waveform", systemImage: "waveform") { showWaveform.toggle() }
                Button("Distributor sheet", systemImage: "tablecells") {
                    delivery = DeliverySheet(release: memberships(current).first?.title ?? "", tracks: [current])
                }
                Button("Share audio", systemImage: "square.and.arrow.up") {
                    exportTrack(current, master: model.currentMaster)
                }.disabled(downloadInProgress || !model.online)
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 38, height: 38)
        }.buttonStyle(.glass).buttonBorderShape(.circle).accessibilityLabel("Track options")
    }

    private func shuffleButton(_ caption: Bool) -> some View {
        Button { model.toggleShuffle() } label: {
            VStack(spacing: 5) {
                Image(systemName: "shuffle").font(.title3)
                if caption { Text("Shuffle").font(.caption) }
            }.foregroundStyle(model.shuffleOn ? playbackAccent : Color.white)
                .frame(maxWidth: .infinity, minHeight: caption ? 54 : 44)
        }.disabled(!model.shuffleOn && model.upcoming.count < 2)
        .accessibilityLabel("Shuffle").accessibilityValue(model.shuffleOn ? "On" : "Off")
    }

    private func repeatButton(_ caption: Bool) -> some View {
        Button { model.cycleLoop() } label: {
            VStack(spacing: 5) {
                Image(systemName: model.loop == .one ? "repeat.1" : "repeat").font(.title3)
                if caption { Text(model.loop == .one ? "Repeat one" : "Repeat").font(.caption) }
            }.foregroundStyle(model.loop == .off ? Color.white : playbackAccent)
                .frame(maxWidth: .infinity, minHeight: caption ? 54 : 44)
        }.accessibilityLabel("Repeat").accessibilityValue(model.loop.rawValue)
    }

    private var transport: some View {
        HStack(spacing: 4) {
            shuffleButton(false)
            Button { if let api { model.previous(api: api) } } label: {
                Image(systemName: "backward.fill").font(.title).frame(maxWidth: .infinity, minHeight: 48)
            }.disabled(model.player == nil || model.loading).accessibilityLabel("Previous")
            Button { model.toggle() } label: {
                Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.system(size: 36, weight: .bold))
                    .frame(width: 66, height: 62)
            }.disabled(model.player == nil).accessibilityLabel(model.playing ? "Pause" : "Play")
            Button { if let api { model.step(1, api: api) } } label: {
                Image(systemName: "forward.fill").font(.title).frame(maxWidth: .infinity, minHeight: 48)
            }.disabled(!model.canAdvance || model.loading).accessibilityLabel("Next")
            repeatButton(false)
        }.buttonStyle(.plain)
    }

    private var fullPlayer: some View {
        GeometryReader { screen in
            ScrollView {
                VStack(spacing: 12) {
                    HStack {
                        Button { expandedPlayer = false } label: {
                            Image(systemName: "chevron.down").frame(width: 38, height: 38)
                        }.buttonStyle(.glass).buttonBorderShape(.circle).accessibilityLabel("Close player")
                        Spacer()
                        Text(releases.first { $0.track_ids.contains(model.current?.id ?? "") }?.title ?? "Library")
                            .font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer()
                        playerMenu
                    }
                    Spacer(minLength: 4)
                    playerArtwork.aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: min(430, max(190, screen.size.height * 0.49)))
                        .shadow(color: .black.opacity(0.36), radius: 20, y: 12)
                    Spacer(minLength: 6)
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.current?.title ?? "").font(.title2.bold()).lineLimit(2)
                            Text(playbackSubtitle).foregroundStyle(.secondary).lineLimit(1)
                            if model.current?.master_id != nil {
                                Text(model.currentMaster ? "Mastered" : "Original").font(.caption.weight(.medium)).foregroundStyle(playbackAccent)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        if let track = model.current { projectButton(track) { playerProjects = track } }
                    }
                    HStack {
                    if let track = model.current {
                        Button("Favorite", systemImage: model.favorites.contains(track.id) ? "heart.fill" : "heart") { model.favorite(track.id) }
                            .labelStyle(.iconOnly)
                        Spacer()
                        if track.master_id != nil {
                            Picker("Version", selection: Binding(get: { model.currentMaster }, set: { master in
                                if let api { model.play(track, master: master, api: api, resume: model.position) }
                            })) {
                                Text("Original").tag(false)
                                Text("Mastered").tag(true)
                            }.pickerStyle(.segmented).disabled(!model.online || model.loading)
                        }
                    }
                    Spacer()
                    Button("Waveform", systemImage: "waveform") { showWaveform.toggle() }.labelStyle(.iconOnly)
                }
                LibraryPlaybackTimeline(model: model, progress: model.progress, showWaveform: showWaveform).tint(.white)
                    transport
                    HStack {
                        Button { lyricTrack = model.current } label: {
                            Image(systemName: "quote.bubble").frame(width: 44, height: 44)
                        }.accessibilityLabel("Synced lyrics")
                        Spacer()
                        outputButton
                        Spacer()
                        Button { showQueue = true } label: {
                            Image(systemName: "list.bullet").frame(width: 44, height: 44)
                        }.accessibilityLabel("Playback queue")
                    }.font(.title3).buttonStyle(.plain).padding(.horizontal, 22)
                }.padding(.horizontal, 23).padding(.vertical, 8)
                    .frame(maxWidth: 580, minHeight: screen.size.height).frame(maxWidth: .infinity)
            }.scrollIndicators(.hidden)
        }.foregroundStyle(.white).tint(.white)
        .background {
            LibraryArtworkBackdrop(image: activeArt, colors: activePalette, playing: model.playing && scenePhase == .active, compact: false)
                .ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
        .sheet(item: $playerProjects) { track in projectMembership(track) }
        .sheet(item: $trackEditor) { track in editor(track) }
        .sheet(item: $lyricTrack) { track in lyricView(track) }
        .sheet(item: $delivery) { item in item }
        .sheet(isPresented: Binding(get: { shareAudio != nil }, set: { if !$0 { clearShare() } })) {
            if let url = shareAudio { LibraryShareSheet(url: url) }
        }
        .sheet(isPresented: $showQueue) { playerQueue }
        .onDisappear { model.endScrub() }
    }

    private var queueControls: some View {
        HStack(spacing: 8) {
            shuffleButton(true).glassEffect(.regular, in: RoundedRectangle(cornerRadius: 17))
            repeatButton(true).glassEffect(.regular, in: RoundedRectangle(cornerRadius: 17))
            Menu {
                ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                    Button("\(minutes) minutes") { model.setSleep(minutes) }
                }
                Button("End of track") { model.setSleep(-1) }
                Button("Off") { model.setSleep(0) }
            } label: {
                VStack(spacing: 5) {
                    Image(systemName: "timer").font(.title3)
                    if let end = model.sleepUntil { Text(end, style: .timer).font(.caption.monospacedDigit()) }
                    else { Text(model.stopAfterTrack ? "Track end" : "Timer").font(.caption) }
                }.foregroundStyle(model.sleepUntil != nil || model.stopAfterTrack ? playbackAccent : Color.white)
                    .frame(maxWidth: .infinity, minHeight: 54)
            }.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 17))
        }.buttonStyle(.plain).padding(.horizontal, 20).padding(.vertical, 10)
    }

    @ViewBuilder private func queueCover(_ track: LibraryTrack) -> some View {
        if let bytes = memberships(track).compactMap(\.cover).first,
           let data = Data(base64Encoded: bytes), let cover = UIImage(data: data) {
            Image(uiImage: cover).resizable().scaledToFill().frame(width: 46, height: 46)
                .clipShape(RoundedRectangle(cornerRadius: 7))
        } else {
            Image(systemName: "music.note").foregroundStyle(.secondary)
                .frame(width: 46, height: 46).background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
        }
    }

    private var playerQueue: some View {
        NavigationStack {
            List {
                if let track = model.current {
                    Section {
                        Label(model.routeName, systemImage: model.routeIcon).font(.caption.weight(.semibold)).foregroundStyle(playbackAccent).listRowBackground(Color.clear).listRowSeparator(.hidden)
                        HStack(spacing: 12) {
                            playerArtwork.frame(width: 52, height: 52)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(track.title).font(.headline).foregroundStyle(playbackAccent)
                                Text(track.artist.isEmpty ? (model.currentMaster ? "Matched master" : "Original recording") : track.artist)
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { model.toggle() } label: {
                                Image(systemName: model.playing ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.title2).frame(width: 44, height: 44)
                            }.buttonStyle(.borderless).disabled(model.loading || model.player == nil)
                                .accessibilityLabel(model.playing ? "Pause" : "Play")
                        }.padding(12)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    }
                }
                Section {
                    if model.upcoming.isEmpty {
                        Text("Nothing queued. Add tracks from Library.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(model.upcoming) { track in
                        Button {
                            if let api, queueEditing != .active {
                                model.play(track, master: model.currentMaster && track.master_id != nil, api: api)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                queueCover(track)
                                    .frame(width: 46, height: 46)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(track.title).font(.body.weight(.medium)).foregroundStyle(.primary)
                                    Text(track.available ? (track.artist.isEmpty ? "Library track" : track.artist) : "Unavailable")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }.contentShape(Rectangle()).padding(.vertical, 3)
                        }
                        .buttonStyle(.plain)
                        .disabled(!model.canPlay(track))
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { model.removeUpcoming(track) } label: {
                                Label("Remove", systemImage: "minus.circle")
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                    .onMove { offsets, destination in model.moveUpcoming(from: offsets, to: destination) }
                    .onDelete { model.removeUpcoming(at: $0) }
                } header: {
                    HStack {
                        Text("Up next · \(model.upcoming.count)")
                        Spacer()
                        if !model.upcoming.isEmpty {
                            Button("Clear") { model.clearUpcoming(); queueEditing = .inactive }
                                .font(.subheadline.weight(.semibold))
                                .tint(playbackAccent)
                                .accessibilityLabel("Clear upcoming tracks")
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .listStyle(.plain)
            .safeAreaInset(edge: .bottom) { queueControls }
            .background {
                LinearGradient(colors: [activePalette[0].opacity(0.22), .black.opacity(0.30)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
            .navigationTitle(queueEditing == .active ? "Edit queue" : "Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { EditButton().disabled(model.upcoming.isEmpty && queueEditing != .active) }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { showQueue = false } }
            }
        }
        .presentationDetents([.fraction(0.64), .large], selection: $queueHeight)
        .presentationDragIndicator(.visible)
        .presentationBackground { PlayerSheetSurface(expanded: queueHeight == .large) }
        .presentationCornerRadius(34)
        .preferredColorScheme(.dark)
        .tint(playbackAccent)
        .environment(\.editMode, $queueEditing)
        .onDisappear { queueEditing = .inactive; queueHeight = .fraction(0.64) }
    }

    @State private var projectImage: UIImage?
    @State private var projectColors = LibraryArtworkPalette.fallback
    private var projectCover: String? {
        guard let track = model.current else { return nil }
        return releases.first { !$0.folder && $0.cover != nil && $0.track_ids.contains(track.id) }?.cover
    }
    private var activeArt: UIImage? { model.embeddedArtwork ?? projectImage }
    private var activePalette: [Color] { model.embeddedArtwork == nil ? projectColors : model.artworkColors }

    private var playerArtwork: some View {
        ZStack {
            if let image = activeArt {
                GeometryReader { geometry in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                }.clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                GeometryReader { geometry in
                    let side = min(geometry.size.width, geometry.size.height)
                    ZStack {
                        Circle().fill(Color(white: 0.055))
                        ForEach(0..<12) { i in
                            Circle().strokeBorder(.white.opacity(i % 3 == 0 ? 0.12 : 0.05), lineWidth: 0.7)
                                .padding(side * (0.04 + CGFloat(i) * 0.023))
                        }
                        Circle().fill(playbackAccent.gradient).frame(width: side * 0.32, height: side * 0.32)
                        Circle().strokeBorder(.black.opacity(0.35), lineWidth: 1).frame(width: side * 0.26, height: side * 0.26)
                        Circle().fill(.black).frame(width: side * 0.035, height: side * 0.035)
                    }.frame(width: side, height: side)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }.aspectRatio(1, contentMode: .fit)
            .animation(.easeInOut(duration: 0.28), value: model.embeddedArtwork != nil)
    }

    private func durationText(_ value: Double) -> String {
        let seconds = Int(max(0, min(value.isFinite ? value : 0, 864000)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// Sample small, bounded regions of the embedded image only when the track changes.
private enum LibraryArtworkPalette {
    static var fallback: [Color] { [Color(white: 0.35), Color(red: 0.32, green: 0.21, blue: 0.29), Color(white: 0.07)] }

    static func colors(from image: CGImage) -> [Color] {
        let side = 12
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return fallback }
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return fallback }
        return (0..<3).map { region in
            var red = 0.0, green = 0.0, blue = 0.0, count = 0.0
            for y in (region * 4)..<((region + 1) * 4) {
                for x in 0..<side {
                    let i = (y * side + x) * 4
                    red += Double(pixels[i]); green += Double(pixels[i + 1]); blue += Double(pixels[i + 2]); count += 255
                }
            }
            // A gentle cool tint preserves contrast even with white or monochrome artwork.
            return Color(red: 0.08 + red / count * 0.60,
                         green: 0.12 + green / count * 0.60,
                         blue: 0.19 + blue / count * 0.60)
        }
    }
}

// Only this small background receives animation ticks. Audio, artwork, menus,
// and the Library list are independent; Reduce Motion stops the animation.
private struct LibraryArtworkBackdrop: View {
    let image: UIImage?
    let colors: [Color]
    let playing: Bool
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private func mesh(_ t: Double) -> MeshGradient {
        let c = colors.count >= 3 ? colors : LibraryArtworkPalette.fallback
        let x = Float(0.5 + 0.26 * sin(t))
        let y = Float(0.5 + 0.27 * cos(t * 0.81))
        let points: [SIMD2<Float>] = [
            [0,0], [1-x,0], [1,0],
            [0,y], [x,y], [1,1-y],
            [0,1], [x,1], [1,1]
        ]
        return MeshGradient(width: 3, height: 3, points: points,
            colors: [c[0], c[1], c[0], c[2], c[0], c[1], c[1], c[2], c[2]])
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !playing || reduceMotion)) { timeline in
            GeometryReader { geometry in
                let t = reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate / 5
                let size = geometry.size
                ZStack {
                    mesh(t)
                    if let image, !reduceTransparency {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: size.width, height: size.height)
                            .clipped()
                            .blur(radius: compact ? 14 : 50)
                            .scaleEffect(1.48)
                            .rotationEffect(.degrees(9 * sin(t * 0.7)))
                            .offset(x: size.width * CGFloat(0.09 * sin(t)),
                                    y: size.height * CGFloat(0.08 * cos(t * 0.83)))
                            .opacity(0.58)
                    }
                    LinearGradient(colors: [.black.opacity(0.24), .black.opacity(0.43), .black.opacity(compact ? 0.5 : 0.82)],
                                   startPoint: .top, endPoint: .bottom)
                }.frame(width: size.width, height: size.height).clipped()
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

// The OS owns the route picker, including Bluetooth/AirPlay availability.
private struct LibraryRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        picker.prioritizesVideoDevices = false
        picker.accessibilityLabel = "Select audio output"
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private struct MiniLibraryProgress: View {
    @ObservedObject var progress: LibraryPlaybackProgress
    let length: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let fraction = length > 0 ? min(1, max(0, progress.position / length)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.13))
                Capsule().fill(.white)
                    .frame(width: geometry.size.width * CGFloat(fraction))
                    .animation(reduceMotion ? nil : .linear(duration: 0.25), value: fraction)
            }
        }.frame(height: 3).accessibilityHidden(true)
    }
}

private struct PlayerSheetSurface: View {
    let expanded: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var body: some View {
        Rectangle().fill(.ultraThinMaterial)
            .overlay { Color(white: 0.075).opacity(expanded || reduceTransparency ? 1 : 0.23) }
            .animation(.easeInOut(duration: 0.25), value: expanded)
            .ignoresSafeArea()
    }
}

// Single native presentation, with draft changes committed atomically on Save.
private struct ProjectMembershipView: View {
    @State private var projectQuery = ""
    @State private var height: PresentationDetent = .fraction(0.48)
    @State private var creating = false
    @State private var newName = ""
    @State private var newKind = "ep"
    @State private var category = "all"
    let track: LibraryTrack
    let releases: [LibraryRelease]
    let save: ([String], Int, String?, String?) async -> Bool
    @State private var selected: Set<String>
    @State private var baseRevision: Int
    @State private var saving = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    init(track: LibraryTrack, releases: [LibraryRelease], initial: Set<String>, revision: Int,
         save: @escaping ([String], Int, String?, String?) async -> Bool) {
        self.track = track
        self.releases = releases
        self.save = save
        _selected = State(initialValue: initial)
        _baseRevision = State(initialValue: revision)
    }

    private func folderPath(_ release: LibraryRelease) -> String {
        var parent = release.parent, names: [String] = []
        var seen: Set<String> = []
        while let id = parent, seen.insert(id).inserted, let r = releases.first(where: { $0.id == id }) {
            names.insert(r.title, at: 0)
            parent = r.parent
        }
        return names.isEmpty ? release.kind.uppercased() : names.joined(separator: " / ")
    }

    private var visibleProjects: [LibraryRelease] {
        releases.filter { !$0.folder && (category == "all" || $0.kind == category)
            && (projectQuery.isEmpty || $0.title.localizedCaseInsensitiveContains(projectQuery)) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(track.title).font(.headline).lineLimit(1)
                        Spacer()
                        Button(creating ? "Discard new" : "New project") {
                            creating.toggle()
                            if creating { height = .large }
                        }.disabled(saving)
                    }
                    if creating {
                        TextField("Project name", text: $newName).textFieldStyle(.roundedBorder)
                        Picker("Type", selection: $newKind) {
                            Text("EP").tag("ep")
                            Text("Album").tag("album")
                            Text("Single").tag("single")
                        }.pickerStyle(.segmented)
                    }
                    if height == .large {
                        TextField("Find a project", text: $projectQuery).textFieldStyle(.roundedBorder)
                        Picker("Projects", selection: $category) {
                            Text("All").tag("all")
                            Text("EPs").tag("ep")
                            Text("Albums").tag("album")
                            Text("Singles").tag("single")
                        }.pickerStyle(.segmented)
                    }
                    if visibleProjects.isEmpty && !creating {
                        ContentUnavailableView("No projects found", systemImage: "folder.badge.plus",
                                               description: Text("Tap New project to create an EP, album or single."))
                    }
                    ForEach(visibleProjects) { release in
                        Button {
                            if selected.contains(release.id) { selected.remove(release.id) }
                            else { selected.insert(release.id) }
                        } label: {
                            HStack(spacing: 12) {
                                if let cover = release.cover, let data = Data(base64Encoded: cover), let image = UIImage(data: data) {
                                    Image(uiImage: image).resizable().scaledToFill()
                                        .frame(width: 46, height: 46).clipped().clipShape(RoundedRectangle(cornerRadius: 9))
                                } else {
                                    Image(systemName: "music.note.list").foregroundStyle(playbackAccent)
                                        .frame(width: 46, height: 46)
                                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(release.title).font(.body.weight(.medium))
                                    Text(folderPath(release) + " · " + String(release.track_ids.count) + " tracks").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                Image(systemName: selected.contains(release.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title2).foregroundStyle(selected.contains(release.id) ? playbackAccent : Color.secondary)
                            }.padding(.vertical, 4).contentShape(Rectangle())
                        }.buttonStyle(.plain)

                            .accessibilityLabel(release.title)
                            .accessibilityValue(selected.contains(release.id) ? "Saved" : "Not saved")
                            .disabled(saving || failed)
                    }
                    if failed {
                        Label("Could not save these changes. Reopen Saved in projects to load the latest catalogue.",
                              systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                }.padding(20)
            }
            .navigationTitle("Saved in")
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        saving = true
                        Task {
                            let success = await save(selected.sorted(), baseRevision, creating ? newName : nil, creating ? newKind : nil)
                            saving = false
                            if success { dismiss() } else { failed = true }
                        }
                    } label: {
                        if saving { ProgressView() } else { Text("Save").fontWeight(.semibold) }
                    }.disabled(saving || failed || (creating ? (newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newName.count > 120) : releases.allSatisfy(\.folder)))
                }
            }
        }.tint(playbackAccent).interactiveDismissDisabled(saving)
        .presentationDetents([.fraction(0.48), .large], selection: $height)
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(36)
        .presentationBackground { PlayerSheetSurface(expanded: height == .large) }
        .onChange(of: height) { _, level in if level != .large { category = "all"; projectQuery = "" } }
    }
}

private struct LibraryPlaybackTimeline: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var progress: LibraryPlaybackProgress
    let showWaveform: Bool
    @State private var sliderDrag = false
    @State private var accessibilitySeekTask: Task<Void, Never>?
    @GestureState private var waveformDrag = false

    var body: some View {
        VStack(spacing: 8) {
            if showWaveform && model.waveform != nil {
                GeometryReader { geometry in
                    playbackWaveform.contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .updating($waveformDrag) { _, active, _ in active = true }
                            .onChanged { value in
                                model.previewScrub(Double(min(1, max(0, value.location.x / max(1, geometry.size.width)))) * model.length)
                            }
                            .onEnded { value in
                                model.previewScrub(Double(min(1, max(0, value.location.x / max(1, geometry.size.width)))) * model.length)
                                model.endScrub()
                            })
                }.frame(height: 52).accessibilityHidden(true)
            }
            Slider(value: Binding(get: { min(progress.position, max(0.01, model.length)) }, set: { value in
                model.previewScrub(value)
                if !sliderDrag {
                    // An accessibility adjustment may not produce an editing event;
                    // coalesce it instead of playing each intermediate slider value.
                    accessibilitySeekTask?.cancel()
                    accessibilitySeekTask = Task {
                        try? await Task.sleep(for: .milliseconds(180))
                        if !Task.isCancelled && !sliderDrag { model.endScrub() }
                    }
                }
            }), in: 0...max(0.01, model.length), onEditingChanged: { editing in
                accessibilitySeekTask?.cancel()
                sliderDrag = editing
                if editing { model.beginScrub() } else { model.endScrub() }
            }).disabled(model.player == nil).accessibilityLabel("Playback position")
            HStack { Text(durationText(progress.position)); Spacer(); Text("−" + durationText(max(0, model.length - progress.position))) }.font(.caption.monospacedDigit())
        }.onChange(of: waveformDrag) { _, active in if !active { model.endScrub() } }
            .onDisappear { accessibilitySeekTask?.cancel(); model.endScrub() }
    }

    private var playbackWaveform: some View {
        Canvas { context, size in
            guard let wave = model.waveform, !wave.bins.isEmpty else { return }
            let fraction = model.length > 0 ? progress.position / model.length : 0
            let width = size.width / CGFloat(wave.bins.count)
            for (i, bin) in wave.bins.enumerated() {
                let height = max(2, CGFloat(min(1, bin.peak)) * size.height)
                let rect = CGRect(x: CGFloat(i) * width, y: (size.height-height)/2, width: max(1, width-1), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(Double(i)/Double(wave.bins.count) <= fraction ? playbackAccent : .secondary.opacity(0.5)))
            }
        }
    }

    private func durationText(_ value: Double) -> String {
        let seconds = Int(max(0, min(value.isFinite ? value : 0, 864000)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct LibraryShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct LibraryCoverPicker: View {
    let selected: (PhotosPickerItem) async -> Void
    @State private var item: PhotosPickerItem?
    var body: some View {
        PhotosPicker(selection: $item, matching: .images) { Label("Photos", systemImage: "photo") }
            .onChange(of: item) { _, value in
                guard let value else { return }
                Task { await selected(value); item = nil }
            }
    }
}

private struct TrackChooser: View {
    let tracks: [LibraryTrack]
    let initial: [String]
    let save: ([String]) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var ids: [String] = []
    @State private var query = ""
    @State private var saving = false
    var body: some View {
        NavigationStack {
            List {
                ForEach(tracks.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }) { track in
                    Button {
                        if ids.contains(track.id) { ids.removeAll { $0 == track.id } }
                        else { ids.append(track.id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) { Text(track.title); Text(track.statusLabel).font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            if ids.contains(track.id) { Image(systemName: "checkmark.circle.fill").foregroundStyle(libraryAccent) }
                        }
                    }.buttonStyle(.plain)
                }
            }.searchable(text: $query).navigationTitle("Choose tracks")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { saving = true; Task { let ok = await save(ids); saving = false; if ok { dismiss() } } }.disabled(saving)
                    }
                }
        }.onAppear { ids = initial }
    }
}

private struct TimedLyrics: View {
    let track: LibraryTrack
    @ObservedObject var model: LibraryModel
    @ObservedObject var progress: LibraryPlaybackProgress
    let save: (String) async -> Bool
    @State private var draft = ""
    @State private var editing = false
    @State private var saving = false
    @State private var error = ""
    @Environment(\.dismiss) private var dismiss

    private struct Line: Identifiable {
        let id: Int
        let time: Double?
        let text: String
    }

    private var lines: [Line] {
        draft.components(separatedBy: .newlines).enumerated().map { index, text in
            if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
                let parts = text[..<end].dropFirst().split(separator: ":")
                if parts.count == 2, let m = Double(parts[0]), let s = Double(parts[1]),
                   m >= 0, m < 10000, s >= 0, s < 60 {
                    return Line(id: index, time: m*60+s, text: String(text[text.index(after: end)...]))
                }
            }
            return Line(id: index, time: nil, text: text)
        }
    }

    private var reader: some View {
        let rows = lines
        let playing = model.current?.id == track.id
        let active = playing ? rows.last(where: { ($0.time ?? .infinity) <= progress.position })?.id : nil
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(rows) { line in
                        Button {
                            if let t = line.time, playing {
                                model.beginScrub()
                                model.previewScrub(min(t, model.length))
                                model.endScrub()
                            }
                        } label: {
                            Text(line.text).font(.title2.bold())
                                .foregroundStyle(line.id == active ? playbackAccent : Color.white.opacity(0.73))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.plain).id(line.id)
                    }
                }.padding(24)
            }.onChange(of: active, initial: true) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    var body: some View {
        NavigationStack {
            VStack {
                if editing {
                    Text("Paste plain text or one [mm:ss.xx] timestamp per line.").font(.footnote).foregroundStyle(.secondary)
                    TextEditor(text: $draft).padding(.horizontal)
                    if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                } else { reader }
            }.navigationTitle(track.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(editing ? "Save" : "Edit") {
                            guard editing else { editing = true; return }
                            saving = true
                            Task {
                                if await save(draft) { editing = false; error = "" }
                                else { error = model.error ?? "Reconnect to the updated Mac server and try again." }
                                saving = false
                            }
                        }.disabled(saving || draft.count > 12000)
                    }
                }
        }.onAppear { draft = track.lyrics ?? ""; editing = draft.isEmpty }.preferredColorScheme(.dark)
    }
}

private struct DeliverySheet: View, Identifiable {
    let id = UUID()
    let release: String
    let tracks: [LibraryTrack]
    @State private var label = ""
    @State private var upc = ""
    @State private var exporting = false
    @State private var failure = ""
    @Environment(\.dismiss) private var dismiss

    private struct CSV: FileDocument {
        static var readableContentTypes: [UTType] { [.commaSeparatedText] }
        let data: Data
        init(_ text: String) { data = Data(text.utf8) }
        init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
    }

    private func cell(_ text: String) -> String {
        let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first
        let safe = first.map { "=+-@".contains($0) } == true ? "'" + text : text
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private var csv: CSV {
        var rows = ["Release,Label,UPC,Track,Title,Artist,ISRC,Explicit,Duration Seconds,Audio File,Matched Master,Lyrics"]
        for (i, t) in tracks.enumerated() {
            let duration = t.duration.map { String(format: "%.2f", $0) } ?? ""
            let values = [release, label, upc, String(i+1), t.title, t.artist, "", "", duration, t.name, t.master_name ?? "", t.lyrics ?? ""]
            rows.append(values.map(cell).joined(separator: ","))
        }
        return CSV(rows.joined(separator: "\r\n"))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(release.isEmpty ? "Recording" : release) {
                    TextField("Label", text: $label)
                    TextField("UPC", text: $upc)
                }
                Section("Delivery order") {
                    ForEach(tracks) { t in
                        VStack(alignment: .leading) {
                            Text(t.title)
                            Text(t.master_name ?? t.name).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Metadata only. Complete ISRC and explicit flags in the CSV before delivery. Export audio separately.").font(.footnote)
                Button("Export CSV") { exporting = true }.disabled(tracks.isEmpty)
                if !failure.isEmpty { Text(failure).foregroundStyle(.orange) }
            }.navigationTitle("Distributor sheet").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
                .fileExporter(isPresented: $exporting, document: csv, contentType: .commaSeparatedText, defaultFilename: "Release metadata") { result in
                    if case .failure(let error) = result { failure = error.localizedDescription }
                }
        }
    }
}

struct LibraryDock: View {
    @ObservedObject var model: LibraryModel
    let track: LibraryTrack
    let expand: () -> Void

    var body: some View {
        HStack {
            Button(action: expand) {
                HStack {
                    if let image = model.embeddedArtwork {
                        Image(uiImage: image).resizable().scaledToFill().frame(width: 38, height: 38).clipShape(RoundedRectangle(cornerRadius: 8))
                    } else { Image(systemName: "waveform").foregroundStyle(playbackAccent) }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.title).font(.subheadline.bold()).lineLimit(1)
                        Text(model.currentMaster ? "Mastered" : track.artist).font(.caption).lineLimit(1)
                        MiniLibraryProgress(progress: model.progress, length: model.length)
                    }
                }.contentShape(Rectangle())
            }
            if model.loading { ProgressView() }
            else {
                Button(model.playing ? "Pause" : "Play", systemImage: model.playing ? "pause.fill" : "play.fill") { model.toggle() }
                    .labelStyle(.iconOnly).frame(width: 42, height: 44)
            }
            Button("Next", systemImage: "forward.fill") { model.advance() }.labelStyle(.iconOnly).disabled(!model.canAdvance)
        }.padding(.horizontal, 16).buttonStyle(.plain)
            .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in model.tick() }
    }
}
