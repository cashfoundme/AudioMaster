import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import UIKit
import UserNotifications

private let cyan = Color(red: 0.22, green: 0.74, blue: 0.89)
private let violet = Color(red: 0.64, green: 0.57, blue: 0.98)
private let panel = Color(red: 0.075, green: 0.10, blue: 0.17)
private let canvasColor = Color(red: 0.025, green: 0.04, blue: 0.08)

@main
struct AudioMasterRemoteApp: App {
    @UIApplicationDelegateAdaptor(RemoteNotificationDelegate.self) private var notifications
    var body: some Scene {
        WindowGroup {
            WorkspaceView()
                .tint(cyan)
        }
    }
}

final class RemoteNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                           withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

private final class PlaybackEvents: NSObject, AVAudioPlayerDelegate {
    let finished: (AVAudioPlayer) -> Void
    init(finished: @escaping (AVAudioPlayer) -> Void) { self.finished = finished }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { finished(player) }
}

struct PreviewPair {
    let trackID: UUID
    let original: URL
    let mastered: URL
    let originalLU: Double
    let masteredLU: Double
    let duration: Double
}

@MainActor
final class Workspace: ObservableObject {
    @Published var tracks: [ImportedTrack] = []
    @Published var reference: ImportedTrack?
    @Published var selected: UUID?
    @Published var nativeMix = NativeMix()
    @Published var bakuage = BakuageSettings()
    @Published var backend = UserDefaults.standard.string(forKey: "defaultBackend") ?? "auto"
    @Published var provider = UserDefaults.standard.string(forKey: "defaultProvider") ?? "ollama"
    @Published var format = UserDefaults.standard.string(forKey: "defaultFormat") ?? "wav"
    @Published var depth = UserDefaults.standard.object(forKey: "defaultDepth") as? Int ?? 24
    @Published var target = UserDefaults.standard.object(forKey: "defaultTarget") as? Double ?? -14.0
    @Published var maxOffset = 1.5
    @Published var albumMode = true
    @Published var status: JobStatus?
    @Published var results: [TrackResult] = []
    @Published var report: AlbumReport?
    @Published private(set) var completedMasterJob: String?
    @Published var error: String?
    @Published var connected = false
    @Published var busy = false
    @Published private(set) var importing = false
    @Published var message = ""
    @Published var exports: [String: URL] = [:]
    @Published private(set) var downloading: Set<String> = []
    @Published private(set) var downloadingAll = false
    @Published var notificationsEnabled = UserDefaults.standard.object(forKey: "jobNotifications") as? Bool ?? true
    private var notified = Set<String>()
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var requestedOutput: UUID?
    private lazy var playbackEvents = PlaybackEvents { [weak self] ended in
        Task { @MainActor in
            guard let self, self.player === ended else { return }
            self.playing = false
        }
    }

    func requestNotifications() {
        guard notificationsEnabled else { return }
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }
    func setNotifications(_ enabled: Bool) {
        notificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "jobNotifications")
        if enabled { requestNotifications() }
    }
    private func notify(_ id: String, title: String, body: String) {
        guard notificationsEnabled, notified.insert(id).inserted else { return }
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body; content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
    func backgrounded() {
        guard busy, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "AudioMaster status") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }
    func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    @Published var address = UserDefaults.standard.string(forKey: "remoteAddress") ?? ""
    @Published var token = PairingKey.read()
    var beforePlayback: (() -> Void)?
    @Published var playing = false
    @Published var checking = false
    @Published var checkedAt: Date?
    @Published var checkNote = "No connection check yet."
    @Published private(set) var backendProbe = "Not checked"
    @Published private(set) var recentEvents: [String] = []
    private var operation = "idle"
    private var lastJobState = "idle"

    // Only allow predefined stages, counts and error codes into the shareable log.
    // Never include URLs, filenames, request bodies, tokens or raw server messages.
    func record(_ event: String) {
        let time = ISO8601DateFormatter().string(from: Date())
        recentEvents.append("\(time)  \(event)")
        if recentEvents.count > 60 { recentEvents.removeFirst(recentEvents.count - 60) }
    }
    private func diagnosticError(_ error: Error) -> String {
        if let remote = error as? RemoteError {
            return remote.httpStatus.map { "HTTP \($0)" } ?? "AudioMaster validation error"
        }
        let ns = error as NSError
        let category: String
        switch ns.domain {
        case NSURLErrorDomain: category = "Network"
        case NSCocoaErrorDomain: category = "Files/Foundation"
        case NSPOSIXErrorDomain: category = "System"
        case "AVFoundationErrorDomain": category = "Audio decoder"
        default: category = "Application"
        }
        return "\(category) code \(ns.code)"
    }
    private func recordFailure(_ stage: String, _ error: Error) {
        record("\(stage) failed: \(diagnosticError(error))")
    }
    @Published var availability: [String: Bool] = [:]
    @Published var latency: Int?
    @Published var pairedAt = UserDefaults.standard.object(forKey: "pairedAt") as? Date
    @Published var preferredName = UserDefaults.standard.string(forKey: "macName") ?? "Mac"
    var savedPairing: Bool { !PairingKey.read().isEmpty && UserDefaults.standard.string(forKey: "remoteAddress") != nil }
    @Published var previewSide = "Original"
    @Published private(set) var preview: PreviewPair?
    private var pendingPreview: (trackID: UUID, url: URL)?
    var previewPending: Bool { pendingPreview != nil }
    private var previewPlayer = false
    private var savedPreviewPosition: Double = 0
    var previewPosition: Double { previewPlayer ? player?.currentTime ?? 0 : savedPreviewPosition }
    var previewPlaying: Bool { previewPlayer && player?.isPlaying == true }
    private var player: AVAudioPlayer?
    private var currentAudioURL: URL?
    private var sourcePositions: [URL: Double] = [:]
    @Published private(set) var sourceMonitors: [UUID: SourceMonitor] = [:]

    func monitor(for track: ImportedTrack) -> SourceMonitor { sourceMonitors[track.id] ?? SourceMonitor() }
    func setMonitor(_ value: SourceMonitor, for track: ImportedTrack) {
        sourceMonitors[track.id] = value
        // Never change the gain of a level-matched comparison or an exported file.
        if currentAudioURL == track.url && comparisonKey == nil {
            player?.volume = value.audibleGain
            player?.numberOfLoops = value.repeatTrack ? -1 : 0
        }
    }
    func isPreviewTransport(_ track: ImportedTrack) -> Bool {
        previewPlayer && preview?.trackID == track.id
    }
    func isComparisonTransport(_ track: ImportedTrack) -> Bool {
        isPreviewTransport(track) || (!previewPlayer && fullComparisonTrack == track.id)
    }
    private func ownsTransport(_ track: ImportedTrack) -> Bool {
        isComparisonTransport(track) || currentAudioURL == track.url
    }
    func transportPlaying(_ track: ImportedTrack) -> Bool {
        ownsTransport(track) && player?.isPlaying == true
    }
    func transportURL(_ track: ImportedTrack) -> URL {
        isPreviewTransport(track) ? preview?.original ?? track.url : track.url
    }
    func transportTitle(_ track: ImportedTrack) -> String {
        if isPreviewTransport(track) { return "30s preview · " + previewSide }
        if isComparisonTransport(track) { return "Full A/B · " + previewSide }
        return "Original mix"
    }
    func transportPosition(_ track: ImportedTrack) -> Double {
        isPreviewTransport(track) ? previewPosition : sourcePosition(track)
    }
    func seekTransport(_ track: ImportedTrack, to time: Double) {
        if isPreviewTransport(track) { seekPreview(time) }
        else { seekSource(track, to: time) }
    }
    func toggleTransport(_ track: ImportedTrack) {
        if ownsTransport(track), let player {
            if player.isPlaying { player.pause(); playing = false }
            else {
                if player.duration - player.currentTime < 0.01 { player.currentTime = 0 }
                beforePlayback?()
                playing = player.play()
            }
        } else { playOriginal(track) }
    }
    func sourcePosition(_ track: ImportedTrack) -> Double {
        if !previewPlayer && (currentAudioURL == track.url || fullComparisonTrack == track.id) {
            return player?.currentTime ?? 0
        }
        return sourcePositions[track.url] ?? 0
    }
    func seekSource(_ track: ImportedTrack, to time: Double) {
        guard time.isFinite else { return }
        sourcePositions[track.url] = max(0, time)
        if !previewPlayer && (currentAudioURL == track.url || fullComparisonTrack == track.id), let player {
            player.currentTime = min(max(0, time), player.duration)
        }
    }
    func playOriginal(_ track: ImportedTrack) {
        let settings = monitor(for: track)
        play(track.url, volume: settings.audibleGain, position: sourcePosition(track))
        player?.numberOfLoops = settings.repeatTrack ? -1 : 0
    }
    func stopSource(_ track: ImportedTrack) {
        stopPlaying()
        sourcePositions[track.url] = 0
    }
    private var comparisonPlayers: [String: AVAudioPlayer] = [:]
    private var comparisonKey: String?
    private var fullComparisonTrack: UUID?
    var fullComparisonPosition: Double { tracks.first(where: { $0.id == selected }).map { sourcePosition($0) } ?? 0 }
    var fullComparisonPlaying: Bool { fullComparisonTrack == selected && player?.isPlaying == true }
    private var activeID: String?
    private var activeAPI: RemoteAPI?
    private var work: Task<Void, Never>?

    func connection() throws -> RemoteAPI { try RemoteAPI(address: address, token: token) }
    func connect() async {
        guard !checking, !locked else { return }
        checking = true
        defer { checking = false }
        await verify(save: true)
    }
    private func verify(save: Bool) async {
        let started = Date()
        record("Connection: checking authenticated health")
        do {
            let api = try connection()
            let health = try await api.health()
            guard health.api == 1, health.service == "AudioMaster" else { throw RemoteError(message: "Unsupported Mac server") }
            if save {
                try PairingKey.write(token.trimmingCharacters(in: .whitespacesAndNewlines))
                UserDefaults.standard.set(address, forKey: "remoteAddress")
                UserDefaults.standard.set(preferredName, forKey: "macName")
                if pairedAt == nil { pairedAt = Date(); UserDefaults.standard.set(pairedAt, forKey: "pairedAt") }
            }
            connected = true
            latency = Int(Date().timeIntervalSince(started) * 1000)
            checkNote = "The Mac authenticated this iPhone successfully."
            if !importing { message = "Connected to Mac" }
            record("Health authenticated; API \(health.api); \(latency ?? 0) ms")
            do {
                availability = try await api.backends().backends
                backendProbe = availability.isEmpty ? "CLI returned no readiness results" : "\(availability.count) backend results"
                record("Backend check: " + backendProbe)
            } catch {
                availability = [:]
                backendProbe = diagnosticError(error)
                recordFailure("Backend check", error)
            }
        } catch {
            connected = false; availability = [:]; latency = nil
            backendProbe = "Not checked (health failed)"
            checkNote = error.localizedDescription
            recordFailure("Authenticated health", error)
        }
        checkedAt = Date()
    }
    func pair(_ mac: DiscoveredMac, code: String) async {
        guard !checking, !locked else { return }
        checking = true
        defer { checking = false }
        do {
            record("Pairing: code exchange requested")
            let newToken = try await RemoteAPI.pair(address: mac.address, code: code)
            let api = try RemoteAPI(address: mac.address, token: newToken)
            let health = try await api.health()
            guard health.api == 1, health.service == "AudioMaster" else { throw RemoteError(message: "Unsupported AudioMaster server") }
            try PairingKey.write(newToken)
            address = mac.address; token = newToken; preferredName = mac.name
            pairedAt = Date()
            UserDefaults.standard.set(pairedAt, forKey: "pairedAt")
            await verify(save: true)
        } catch { recordFailure("Pairing", error); checkNote = error.localizedDescription; self.error = error.localizedDescription }
    }
    func reconnect() async {
        if savedPairing && !checking && !locked {
            address = UserDefaults.standard.string(forKey: "remoteAddress") ?? ""
            token = PairingKey.read()
            checking = true
            defer { checking = false }
            await verify(save: false)
        }
    }
    func forgetPairing() {
        guard !locked && !checking else { return }
        do { try PairingKey.remove() } catch { self.error = error.localizedDescription; return }
        for key in ["remoteAddress", "macName", "pairedAt"] { UserDefaults.standard.removeObject(forKey: key) }
        address = ""; token = ""; preferredName = "Mac"; pairedAt = nil
        connected = false; availability = [:]; checkedAt = nil; latency = nil
        checkNote = "No saved Mac connection."
    }
    func saveDefaults() {
        let d = UserDefaults.standard
        d.set(backend, forKey: "defaultBackend"); d.set(provider, forKey: "defaultProvider")
        d.set(format, forKey: "defaultFormat"); d.set(depth, forKey: "defaultDepth")
        d.set(target, forKey: "defaultTarget")
    }
    func resetDefaults() {
        nativeMix = NativeMix()
        bakuage = BakuageSettings()
        backend = "auto"; provider = "ollama"; format = "wav"; depth = 24; target = -14
        maxOffset = 1.5; albumMode = true; saveDefaults()
    }
    var diagnostics: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2.7"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "7"
        let checkTime = checkedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "Never"
        let transport = URLComponents(string: address)?.scheme == "https" ? "HTTPS" : (address.isEmpty ? "Not set" : "HTTP (private LAN/VPN)")
        let currentJob = status.flatMap { ["uploading", "queued", "running", "complete", "failed", "cancelled"].contains($0.state) ? $0.state : "Unknown" } ?? "Idle"
        let statuses = ["native", "matchering", "ai", "local-ml"].map { name in
            let state = availability[name].map { $0 ? "Ready" : "Unavailable" } ?? "Unknown"
            return "  \(name): \(state)"
        }.joined(separator: "\n")
        return """
        AudioMaster Remote \(version) / build \(build)
        OS: \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)
        Device type: \(UIDevice.current.model)
        Pairing: \(savedPairing ? "Saved" : "None")
        Connection: \(connected ? "Authenticated" : "Not connected")
        Transport: \(transport)
        Last health check: \(checkTime)
        Health round trip: \(latency.map { "\($0) ms" } ?? "Unknown")
        Backend probe: \(backendProbe)
        Backends:
        \(statuses)
        Selected backend/provider: \(backend) / \(provider)
        Output: \(format), \(depth)-bit, \(target) LUFS
        Workspace: \(tracks.count) tracks; reference \(reference == nil ? "absent" : "present")
        Import: \(importing ? "Running" : "Idle")
        Job: \(currentJob)
        Last operation: \(operation); last job state: \(lastJobState)
        Upload progress: \(status?.uploaded ?? 0)/\(status?.expected ?? 0)
        Results: \(results.count); preview: \(preview == nil ? "Not rendered" : "Ready")
        Note: AI readiness is reported by the Mac CLI; it does not identify the failing provider or include raw CLI logs.

        Recent events (current app session, UTC):
        \(recentEvents.isEmpty ? "None" : recentEvents.joined(separator: "\n"))
        """
    }
    func archiveMasters() async {
        guard canDownload, !busy, !transfersActive, let id = activeID, let api = activeAPI else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await api.archiveMasters(id)
            message = "Saved \(result["saved"] ?? 0) to Mac Library; \(result["skipped"] ?? 0) existing files skipped."
        } catch { self.error = error.localizedDescription }
    }

    func importFiles(_ urls: [URL], asReference: Bool, cleanupDownloaded: Bool = false) {
        record("Picker returned \(urls.count) item(s); reference=\(asReference)")
        guard !locked else {
            record("Import blocked: active workspace job")
            error = "Finish or clear the current job before importing audio."
            if cleanupDownloaded { for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
            return
        }
        importing = true
        operation = "import"
        record("Import staging started")
        message = asReference ? "Importing reference…" : "Importing audio files…"
        let limit = asReference ? 1 : 20 - tracks.count
        Task {
            defer {
                importing = false
                if cleanupDownloaded { for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
            }
            do {
                let staged = try await Task.detached(priority: .userInitiated) {
                    try AudioImport.stage(urls, limit: limit)
                }.value
                if asReference, let track = staged.first {
                    if let old = reference { try? FileManager.default.removeItem(at: old.url.deletingLastPathComponent()) }
                    reference = track
                } else {
                    tracks.append(contentsOf: staged)
                    selected = selected ?? staged.first?.id
                }
                results = []
                report = nil
                completedMasterJob = nil
                record("Import staged \(staged.count) item(s) successfully")
                message = asReference ? "Reference imported" : "Imported \(staged.count) audio file\(staged.count == 1 ? "" : "s")"
            } catch {
                self.error = error.localizedDescription
                recordFailure("Import staging", error)
                message = "Import failed: \(error.localizedDescription)"
            }
        }
    }
    func deleteTracks(at offsets: IndexSet) {
        guard !locked else { return }
        stopPlaying()
        for i in offsets { sourcePositions.removeValue(forKey: tracks[i].url); sourceMonitors.removeValue(forKey: tracks[i].id); try? FileManager.default.removeItem(at: tracks[i].url.deletingLastPathComponent()) }
        tracks.remove(atOffsets: offsets)
        if let preview, !tracks.contains(where: { $0.id == preview.trackID }) { clearPreview() }
        if !tracks.contains(where: { $0.id == selected }) { selected = tracks.first?.id }
        results = []; report = nil; completedMasterJob = nil
    }
    var locked: Bool { importing || busy || activeID != nil }
    var settingsLocked: Bool { importing || busy || (activeID != nil && status?.terminal != true) }
    var transfersActive: Bool { !downloading.isEmpty || downloadingAll }
    var deliveryFiles: [(String, String)] {
        var files = results.compactMap { result -> (String, String)? in
            guard let id = result.output_id, let name = result.output_name else { return nil }
            return (id, name)
        }
        if report != nil { files.append(("report", "audiomaster-album-report.json")) }
        return files
    }
    var canDownload: Bool { activeID != nil && status?.state == "complete" && completedMasterJob == activeID }

    var selectedResult: TrackResult? {
        guard let i = tracks.firstIndex(where: { $0.id == selected }) else { return nil }
        return results.first(where: { $0.index == i })
    }
    func start(analyze: Bool, renderPreview: Bool = false) {
        guard !locked && !tracks.isEmpty else { return }
        let chosen = tracks.first { $0.id == selected }
        if renderPreview && chosen == nil { return }
        requestNotifications()
        busy = true
        operation = renderPreview ? "preview" : (analyze ? "analysis" : "mastering")
        lastJobState = "starting"
        record("Job requested: " + operation)
        stopPlaying()
        if !renderPreview {
            completedMasterJob = nil
            // Keep source measurements visible while mastering, but discard the
            // previous delivery results and never present them as a new master.
            results = analyze ? [] : results.map {
                TrackResult(index: $0.index, name: $0.name, source: $0.source, delivered: nil,
                            warnings: [], assigned_target_lufs: nil, output_id: nil, output_name: nil)
            }
            report = nil
            exports = [:]
        } else { clearPreview() }
        status = nil
        let snapshot = renderPreview ? chosen.map { [$0] } ?? [] : tracks
        let ref = analyze ? nil : reference
        let custom = !analyze && backend == "bakuage" ? bakuage : nil
        let spec = JobSpec(native_mix: !analyze && backend == "native" ? nativeMix : nil, bakuage: custom, tracks: renderPreview ? ["preview.wav"] : snapshot.map(\.name), reference: ref?.name,
                           mode: analyze ? "analyze" : (custom == nil && !renderPreview && albumMode && snapshot.count > 1 ? "album" : "batch"),
                           backend: analyze ? "native" : backend, provider: provider, format: custom?.output_format ?? (renderPreview ? "wav" : format),
                           bit_depth: custom?.bit_depth ?? (renderPreview ? 32 : depth), target_lufs: target, max_relative_offset_lu: maxOffset, offsets: renderPreview ? [0] : snapshot.map(\.offset))
        work = Task {
            defer {
                busy = false
                endBackgroundTask()
                if activeID == nil { discardPendingPreview() }
            }
            do {
                var inputs = snapshot
                if renderPreview, let chosen {
                    message = "Preparing 30-second preview"
                    let excerpt = try await Task.detached(priority: .userInitiated) {
                        try PreviewAudio.excerpt(chosen.url)
                    }.value
                    pendingPreview = (chosen.id, excerpt)
                    inputs = [ImportedTrack(name: "preview.wav", url: excerpt)]
                    record("Preview excerpt decoded")
                }
                try Task.checkCancellation()
                let api = try connection()
                activeAPI = api
                message = "Creating job"
                record("Creating Mac job")
                let created = try await api.create(spec)
                activeID = created.id
                status = created
                for (index, track) in (inputs + (ref.map { [$0] } ?? [])).enumerated() {
                    try Task.checkCancellation()
                    message = "Uploading \(index + 1) of \(created.expected)"
                    status = try await api.upload(track.url, job: created.id, index: index)
                    record("Uploaded \(index + 1)/\(created.expected)")
                }
                try Task.checkCancellation()
                record("Starting Mac rendering")
                status = try await api.start(created.id)
                try await poll(api, id: created.id)
            } catch is CancellationError {
                record("Job waiting cancelled")
                message = "Stopped waiting; cancel or reconnect to the job."
            } catch {
                recordFailure("Job at " + operation, error)
                self.error = error.localizedDescription
                message = activeID == nil ? "Request failed" : "Connection interrupted — resume or cancel"
            }
        }
    }
    private func poll(_ api: RemoteAPI, id: String) async throws {
        while true {
            let value = try await api.status(id)
            status = value
            if ["uploading", "queued", "running", "complete", "failed", "cancelled"].contains(value.state),
               lastJobState != value.state {
                record("Mac job state: " + value.state)
                lastJobState = value.state
            }
            message = value.message
            if value.terminal {
                if let pending = pendingPreview {
                    if value.state == "complete" {
                        guard let result = value.results.first, let file = result.output_id, let name = result.output_name,
                              let originalLU = result.source?.lufs_integrated, let masteredLU = result.delivered?.lufs_integrated,
                              originalLU.isFinite, masteredLU.isFinite,
                              let duration = result.source?.metadata.duration_secs, duration.isFinite, duration > 0 else {
                            throw RemoteError(message: "Preview was not verified by the Mac.")
                        }
                        message = "Downloading preview"
                        let output = try await api.download(job: id, file: file, name: name)
                        do { try await api.delete(id) }
                        catch {
                            try? FileManager.default.removeItem(at: output.deletingLastPathComponent())
                            throw error
                        }
                        preview = PreviewPair(trackID: pending.trackID, original: pending.url, mastered: output,
                                              originalLU: originalLU, masteredLU: masteredLU, duration: min(30, duration))
                        pendingPreview = nil
                        savedPreviewPosition = 0
                        previewSide = "Mastered"
                        message = "30-second preview ready"
                        record("Preview fetched and Mac job cleaned")
                        notify(id + "-preview", title: "Preview ready", body: "Your level-matched 30-second preview is ready to play.")
                    } else {
                        if value.state == "failed" { error = value.message; notify(id + "-failed", title: "AudioMaster job failed", body: "Open AudioMaster for details.") }
                        try await api.delete(id)
                        discardPendingPreview()
                    }
                    activeID = nil; activeAPI = nil; status = nil
                    return
                }
                results = value.results
                report = value.report
                if AnalysisPresentation.completedMaster(state: value.state, outputCount: value.results.filter { $0.output_id != nil }.count) {
                    completedMasterJob = id
                    notify(id + "-master", title: "Mastering complete", body: "Your mastered tracks are ready to download.")
                }
                if value.state == "failed" { error = value.message; notify(id + "-failed", title: "AudioMaster job failed", body: "Open AudioMaster for details.") }
                if value.state == "complete", !value.results.isEmpty,
                   value.results.allSatisfy({ $0.output_id == nil }) {
                    try await api.delete(id)
                    activeID = nil; activeAPI = nil; status = nil
                    message = "Analysis complete"
                    notify(id + "-analysis", title: "Analysis complete", body: "Track measurements are ready.")
                }
                return
            }
            try await Task.sleep(for: .seconds(1))
        }
    }
    func resume() {
        guard !busy, let id = activeID, let api = activeAPI else { return }
        busy = true
        work = Task {
            defer { busy = false; endBackgroundTask() }
            do { try await poll(api, id: id) }
            catch { recordFailure("Resume job", error); self.error = error.localizedDescription }
        }
    }
    func cancel() async {
        guard let id = activeID, let api = activeAPI else { work?.cancel(); return }
        work?.cancel()
        // Wait for the original task before changing state.
        await work?.value
        busy = true
        defer { busy = false; endBackgroundTask() }
        do {
            status = try await api.cancel(id)
            try await poll(api, id: id)
        } catch { self.error = error.localizedDescription }
    }
    func finishJob() async {
        guard !busy, !transfersActive, let id = activeID, let api = activeAPI else { return }
        busy = true
        defer { busy = false; endBackgroundTask() }
        do {
            try await api.delete(id)
            activeID = nil; activeAPI = nil
            discardPendingPreview()
            status = nil
            message = "Ready"
        } catch { self.error = error.localizedDescription }
    }
    @discardableResult
    func download(_ file: String, name: String) async -> URL? {
        if let cached = exports[file] { return cached }
        guard canDownload, let id = activeID, let api = activeAPI, !busy,
              downloading.count < 2, downloading.insert(file).inserted else { return nil }
        defer { downloading.remove(file) }
        do {
            let url = try await api.download(job: id, file: file, name: name)
            exports[file] = url
            record("Output download completed")
            return url
        } catch { recordFailure("Output download", error); self.error = error.localizedDescription; return nil }
    }
    func downloadAll() async {
        guard canDownload, !transfersActive else { return }
        downloadingAll = true
        defer { downloadingAll = false }
        let files = deliveryFiles.filter { exports[$0.0] == nil }
        for i in stride(from: 0, to: files.count, by: 2) {
            let first = files[i]
            if i + 1 < files.count {
                let second = files[i + 1]
                async let a = download(first.0, name: first.1)
                async let b = download(second.0, name: second.1)
                _ = await (a, b)
            } else { await download(first.0, name: first.1) }
        }
    }
    func isOutputPlaying(_ id: String) -> Bool {
        comparisonKey == nil && exports[id] != nil && currentAudioURL == exports[id] && playing
    }
    func toggleOutput(_ file: String, name: String) async {
        let request = UUID()
        requestedOutput = request
        guard let url = await download(file, name: name), requestedOutput == request else { return }
        if currentAudioURL == url, comparisonKey == nil, let player {
            if player.isPlaying { player.pause(); playing = false }
            else {
                if player.duration - player.currentTime < 0.01 { player.currentTime = 0 }
                beforePlayback?()
                playing = player.play()
            }
        } else { play(url) }
    }
    func play(_ url: URL, volume: Float = 1, position: Double = 0) {
        do {
            stopPlaying()
            try AVAudioSession.sharedInstance().setCategory(.playback)
            player = try AVAudioPlayer(contentsOf: url)
            player?.delegate = playbackEvents
            currentAudioURL = url
            player?.volume = volume
            if let player { player.currentTime = min(max(0, position), player.duration) }
            player?.prepareToPlay()
            beforePlayback?()
            playing = player?.play() ?? false
        } catch { self.error = error.localizedDescription }
    }
    func compare(_ side: String) {
        guard let result = selectedResult,
              let track = tracks.first(where: { $0.id == selected }),
              let id = result.output_id, let output = exports[id],
              let originalLU = result.source?.lufs_integrated, let masteredLU = result.delivered?.lufs_integrated,
              originalLU.isFinite, masteredLU.isFinite else { return }
        let position = fullComparisonPosition
        if switchComparison(key: "full-" + track.id.uuidString, original: track.url, mastered: output,
                            originalLU: originalLU, masteredLU: masteredLU, side: side, position: position) {
            fullComparisonTrack = track.id
            previewPlayer = false
            previewSide = side
        }
    }
    func auditionPreview(_ side: String) {
        guard let preview, preview.trackID == selected else { return }
        let position = previewPosition >= preview.duration ? 0 : previewPosition
        if switchComparison(key: "preview-" + preview.trackID.uuidString, original: preview.original, mastered: preview.mastered,
                            originalLU: preview.originalLU, masteredLU: preview.masteredLU, side: side, position: position) {
            previewPlayer = true
            fullComparisonTrack = nil
            savedPreviewPosition = position
            previewSide = side
        }
    }
    // Prepare both players once; switch at the shared playhead without re-decoding
    // or briefly playing at an unmatched gain.
    private func switchComparison(key: String, original: URL, mastered: URL, originalLU: Double,
                                  masteredLU: Double, side: String, position: Double) -> Bool {
        do {
            if comparisonKey != key {
                stopPlaying()
                try AVAudioSession.sharedInstance().setCategory(.playback)
                let a = try AVAudioPlayer(contentsOf: original)
                let b = try AVAudioPlayer(contentsOf: mastered)
                a.volume = PreviewAudio.gain(loudness: originalLU, other: masteredLU)
                b.volume = PreviewAudio.gain(loudness: masteredLU, other: originalLU)
                a.delegate = playbackEvents; b.delegate = playbackEvents
                a.prepareToPlay(); b.prepareToPlay()
                comparisonPlayers = ["Original": a, "Mastered": b]
                comparisonKey = key
            }
            guard let next = comparisonPlayers[side] else { return false }
            player?.pause()
            next.currentTime = position >= next.duration ? 0 : min(max(0, position), next.duration)
            player = next
            beforePlayback?()
            playing = next.play()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
    func pausePreview() { if previewPlayer { player?.pause(); playing = false } }
    func pauseFullComparison() { if fullComparisonTrack == selected { player?.pause(); playing = false } }
    func seekFullComparison(_ time: Double) {
        if let track = tracks.first(where: { $0.id == selected }) { seekSource(track, to: time) }
    }
    func seekPreview(_ time: Double) {
        guard let preview else { return }
        savedPreviewPosition = min(max(0, time), preview.duration)
        if previewPlayer { player?.currentTime = savedPreviewPosition }
    }
    func stopPlaying() {
        if previewPlayer { savedPreviewPosition = player?.currentTime ?? 0 }
        else if let track = tracks.first(where: { $0.id == fullComparisonTrack || $0.url == currentAudioURL }), let player {
            sourcePositions[track.url] = player.currentTime
        }
        currentAudioURL = nil
        previewPlayer = false
        fullComparisonTrack = nil
        for comparison in comparisonPlayers.values { comparison.stop() }
        comparisonPlayers = [:]
        comparisonKey = nil
        player?.stop(); player = nil; playing = false
    }
    private func discardPendingPreview() {
        if let pendingPreview { try? FileManager.default.removeItem(at: pendingPreview.url.deletingLastPathComponent()) }
        pendingPreview = nil
    }
    private func clearPreview() {
        if previewPlayer { stopPlaying() }
        if let preview {
            for url in [preview.original, preview.mastered] {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            }
        }
        preview = nil
        savedPreviewPosition = 0
    }
}

/// Keep the UIKit delegate alive for the complete picker presentation.
struct AudioDocumentPicker: UIViewControllerRepresentable {
    let multiple: Bool
    let onSelection: ([URL]?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSelection: onSelection) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.audio], asCopy: true)
        picker.allowsMultipleSelection = multiple
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onSelection = onSelection
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onSelection: ([URL]?) -> Void
        private var completed = false
        init(onSelection: @escaping ([URL]?) -> Void) { self.onSelection = onSelection }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish(nil)
        }

        private func finish(_ urls: [URL]?) {
            guard !completed else { return }
            completed = true
            onSelection(urls)
        }
    }
}

private struct ExportSheet: Identifiable {
    let id = UUID()
    let urls: [URL]
}
private struct NativeExportSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private enum WorkspaceSheet: String, Identifiable {
    case settings, tracks, reference, trackInfo
    var id: String { rawValue }
}

struct WorkspaceView: View {
    @StateObject private var model = Workspace()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var exportSheet: ExportSheet?
    @State private var sharing = false
    @State private var activeSheet: WorkspaceSheet?
    @StateObject private var library = LibraryModel()
    @State private var expandLibrary = false
    @State private var tab = 3
    @State private var clearJob = false
    @State private var stage: StudioStage = .analyze
    @State private var showIntroduction = false
    @AppStorage("hasSeenIntroduction") private var seenIntroduction = false
    @State private var healthTab = false
    @State private var clearFiles = false
    private let presets: [(String, Double)] = [("Streaming", -14), ("CD", -9), ("Vinyl", -12), ("Loud", -6)]

    var body: some View {
        TabView(selection: $tab) {
            LibraryView(workspace: model, model: library, expandedPlayer: $expandLibrary, active: tab == 3) { url in
                model.importFiles([url], asReference: false, cleanupDownloaded: true)
                stage = .analyze
                tab = 0
            }.tabItem { Label("Library", systemImage: "rectangle.stack") }.tag(3)
            workspaceScreen
                .tabItem { Label("Studio", systemImage: "waveform") }.tag(0)
            masterScreen
                .tabItem { Label("Master", systemImage: "slider.horizontal.3") }.tag(1)
            NavigationStack { DeviceSetupView(model: model, health: $healthTab)
                .toolbar { Button("Settings", systemImage: "gearshape") { activeSheet = .settings } }
            }.tabItem { Label("Mac", systemImage: "desktopcomputer") }.tag(2)
        }
        .preferredColorScheme(.dark)
        .overlay(alignment: .bottom) {
            if tab != 3, let track = library.current {
                LibraryDock(model: library, track: track) {
                    tab = 3
                    DispatchQueue.main.async { expandLibrary = true }
                }.padding(.bottom, 64)
            }
        }
        .onAppear {
            library.beforePlayback = { [weak model] in model?.stopPlaying() }
            model.beforePlayback = { [weak library] in library?.yieldPlayback() }
        }
        .onChange(of: model.token) { _, token in library.connect(token) }
        .onChange(of: model.address) { _, _ in library.stop() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { library.handleInterruption($0) }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { library.handleRouteChange($0) }
        .onChange(of: model.completedMasterJob) { _, id in
            stage = stage.afterMasterCompletion(id != nil)
            if id != nil && tab != 3 { tab = 0 } // Do not interrupt Library playback for a completed job.
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.backgrounded() }
            if phase == .active { model.endBackgroundTask() }
        }
        .sheet(item: $exportSheet) { NativeExportSheet(urls: $0.urls) }
        .task { await model.reconnect(); if !seenIntroduction { showIntroduction = true } }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .settings:
                NavigationStack {
                    settings.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { activeSheet = nil } } }
                }
                .presentationDragIndicator(.visible)
            case .trackInfo:
                if let track = model.tracks.first(where: { $0.id == model.selected }) {
                    TrackInformation(track: track, metadata: model.selectedResult?.source?.metadata)
                        .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
                }
            case .tracks, .reference:
                AudioDocumentPicker(multiple: sheet == .tracks) { urls in
                    // Deliver the selection from the delegate, not from sheet dismissal.
                    activeSheet = nil
                    if let urls { model.importFiles(urls, asReference: sheet == .reference) }
                    else { model.record("File picker cancelled") }
                }
                .onAppear { model.record(sheet == .reference ? "Reference picker opened" : "Track picker opened") }
            }
        }
        .fullScreenCover(isPresented: $showIntroduction) {
            IntroductionView {
                seenIntroduction = true
                showIntroduction = false
            }
        }
        .confirmationDialog("Remove all imported songs?", isPresented: $clearFiles, titleVisibility: .visible) {
            Button("Clear workspace", role: .destructive) { model.deleteTracks(at: IndexSet(integersIn: model.tracks.indices)) }
        } message: { Text("Original files remain in Files. Only temporary local copies are removed.") }
        .confirmationDialog("Clear this Mac job?", isPresented: $clearJob, titleVisibility: .visible) {
            Button("Delete temporary Mac files", role: .destructive) { Task { await model.finishJob() } }
            Button("Keep job", role: .cancel) {}
        } message: { Text("Save any remaining outputs first. Local downloads are not deleted.") }
        .alert("AudioMaster", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private func navigate(_ next: StudioStage) {
        if next == .master { tab = 1; return }
        if next == .complete && model.completedMasterJob == nil { return }
        stage = next
        tab = 0
    }

    private var workspaceScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Spacer()
                    Button { activeSheet = .settings } label: {
                        Image(systemName: "gearshape").font(.title3).frame(width: 44, height: 44)
                            .glassEffect(.regular.interactive(), in: Circle())
                    }.accessibilityLabel("Settings")
                }
                if model.tracks.isEmpty {
                    emptyState
                    jobCard
                } else if stage == .complete && model.completedMasterJob != nil {
                    successPage
                } else {
                    studioHeader
                    trackList
                    if let track = model.tracks.first(where: { $0.id == model.selected }) {
                        if tab == 0 { StudioPlaybackDock(model: model, track: track).id(track.id) }
                        monitorLane(track)
                    }
                    analysisActions
                    analysisCard
                    jobCard
                }
            }.padding(16)
        }.id(stage).background(StudioGrid())
    }

    private var masterScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                masteringControls
                previewCard
                if let result = model.selectedResult, let source = result.source, let id = result.output_id, let name = result.output_name {
                    if model.exports[id] != nil { fullComparisonCard(result: result, source: source) }
                    else if model.canDownload {
                        Button("Download selected master for full A/B", systemImage: "arrow.down.circle") {
                            Task { await model.download(id, name: name) }
                        }.disabled(model.downloading.contains(id) || model.transfersActive)
                    }
                }
                Text("A/B uses the track selected in Studio.").font(.subheadline).foregroundStyle(.secondary)
                jobCard
            }.padding(16)
        }.background(StudioGrid(adaptive: true)).tint(masterAccent)
    }

    private var studioHeader: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.title2).foregroundStyle(cyan)
                .frame(width: 50, height: 50)
                .background(cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 5) {
                Text(model.tracks.first(where: { $0.id == model.selected })?.name ?? "Select a track")
                    .font(.headline).lineLimit(2)
                Label(model.connected ? "Mac connected" : "Connect to Mac", systemImage: model.connected ? "checkmark.circle.fill" : "desktopcomputer")
                    .font(.caption).foregroundStyle(model.connected ? Color.green : Color.secondary)
            }
            Spacer(minLength: 0)
            Menu {
                if let track = model.tracks.first(where: { $0.id == model.selected }) {
                    Button("File info", systemImage: "info.circle") { activeSheet = .trackInfo }
                    ShareLink(item: track.url) { Label("Share original", systemImage: "square.and.arrow.up") }
                    Toggle("Repeat original", isOn: Binding(get: { model.monitor(for: track).repeatTrack }, set: { enabled in
                        var value = model.monitor(for: track); value.repeatTrack = enabled; model.setMonitor(value, for: track)
                    }))
                }
                Button("Mac connection", systemImage: "desktopcomputer") { tab = 2 }
            } label: {
                Image(systemName: "ellipsis").font(.title3).padding(11)
                    .glassEffect(.regular.interactive(), in: Circle())
            }.accessibilityLabel("Track options")
        }
    }

    private func monitorLane(_ track: ImportedTrack) -> some View {
        let monitor = model.monitor(for: track)
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Mix monitor").font(.headline)
                Spacer()
                Text("STEREO MIX").font(.caption.weight(.semibold)).foregroundStyle(cyan)
            }
            HStack(spacing: 12) {
                Button {
                    var updated = monitor; updated.muted.toggle(); model.setMonitor(updated, for: track)
                } label: {
                    Image(systemName: monitor.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 30).foregroundStyle(monitor.muted ? Color.secondary : cyan)
                }.buttonStyle(.plain).accessibilityLabel(monitor.muted ? "Unmute original" : "Mute original")
                Slider(value: Binding(get: { model.monitor(for: track).gain }, set: { gain in
                    var updated = model.monitor(for: track); updated.gain = gain; model.setMonitor(updated, for: track)
                }), in: 0...1).accessibilityLabel("Original mix monitoring volume")
                Text("\(Int(monitor.gain * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            }.disabled(model.isComparisonTransport(track))
            Text(model.isComparisonTransport(track) ? "Level-matched A/B is active. Monitoring controls do not change comparison gain." : "Original playback only · does not change the master or exported audio.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(14).overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.12)) }
    }

    private var analysisActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Analyze", systemImage: "chart.bar.xaxis").font(.headline)
                Spacer()
                let count = model.results.filter { $0.source != nil }.count
                Text("\(count) / \(model.tracks.count) analyzed").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button { model.start(analyze: true) } label: { Label("Analyze All", systemImage: "chart.bar.xaxis") }
                    .buttonStyle(.borderedProminent).disabled(model.locked || !model.connected)
                Button { navigate(.master) } label: { Label("Master", systemImage: "arrow.right") }
                    .buttonStyle(.bordered)
                Spacer(minLength: 0)
            }
        }
    }

    private func feature(_ label: String, available: Bool?) -> some View {
        HStack(spacing: 9) {
            Circle().fill(available == true ? Color.green : available == false ? Color.orange : Color.gray).frame(width: 8, height: 8)
            Text(label).font(.subheadline)
            Spacer()
            Text(available == true ? "Ready" : available == false ? "Unavailable" : "Not checked")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(12).background(panel, in: Capsule())
    }

    private var emptyState: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 36)
            Image("AudioMasterLogo").resizable().scaledToFit().frame(width: 100, height: 100)
                .accessibilityHidden(true)
            Text("AudioMaster").font(.system(size: 42, weight: .bold, design: .default))
                .foregroundStyle(LinearGradient(colors: [cyan, violet], startPoint: .leading, endPoint: .trailing))
                .minimumScaleFactor(0.65).lineLimit(1)
            Text("AI-powered audio mastering").font(.subheadline).foregroundStyle(.secondary)
            Button { activeSheet = .tracks } label: {
                Label("Import Audio Files", systemImage: "plus").font(.headline).frame(maxWidth: .infinity).padding(15)
            }.buttonStyle(.borderedProminent).tint(cyan).foregroundStyle(.black).disabled(model.locked)
            Text("Choose audio from Files or iCloud Drive").font(.caption).foregroundStyle(.secondary)
            VStack(spacing: 8) {
                feature("Batch mastering", available: model.availability["native"])
                feature("AI-assisted EQ & compression", available: model.availability["ai"])
                feature("Reference matching", available: model.availability["matchering"])
            }
            Button {
                healthTab = false; tab = 2
            } label: {
                Label(model.connected ? "Mac connected" : "Connect to your Mac", systemImage: model.connected ? "checkmark.circle.fill" : "desktopcomputer")
                    .foregroundStyle(model.connected ? Color.green : cyan)
            }.buttonStyle(.bordered)
            Spacer(minLength: 28)
        }.frame(maxWidth: .infinity).padding(.horizontal, 14)
    }

    private var trackList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { activeSheet = .tracks } label: { Label("Add Files", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).disabled(model.locked)
                Button { activeSheet = .reference } label: { Label("Reference", systemImage: "waveform.badge.magnifyingglass") }
                    .buttonStyle(.bordered).disabled(model.locked)
                Spacer()
            }
            if let reference = model.reference {
                Label(reference.name, systemImage: "link").font(.caption).foregroundStyle(violet).lineLimit(1)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(Array(model.tracks.enumerated()), id: \.element.id) { i, track in
                        trackTile(track, index: i)
                    }
                }.padding(.vertical, 2)
            }
            HStack {
                Spacer()
                Button("Clear", role: .destructive) { clearFiles = true }.font(.caption).disabled(model.locked)
                Text("\(model.tracks.count) tracks").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func trackTile(_ track: ImportedTrack, index: Int) -> some View {
        let selected = model.selected == track.id
        let result = model.results.first(where: { $0.index == index })
        return Button { model.selected = track.id; model.stopPlaying() } label: {
            HStack(spacing: 10) {
                Image(systemName: "waveform").foregroundStyle(cyan).frame(width: 30)
                VStack(alignment: .leading, spacing: 5) {
                    Text(track.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let result {
                        Text("READY · " + metric(result.delivered?.lufs_integrated ?? result.source?.lufs_integrated, " LUFS"))
                            .font(.caption.monospacedDigit()).foregroundStyle(cyan)
                    } else { Text("PENDING").font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
            }.padding(12).frame(width: 220, alignment: .leading)
                .background(panel, in: RoundedRectangle(cornerRadius: 13))
                .overlay { RoundedRectangle(cornerRadius: 13).stroke(selected ? cyan : cyan.opacity(0.1), lineWidth: selected ? 1.5 : 1) }
        }.buttonStyle(.plain)
        .contextMenu {
            Button("Play original", systemImage: "play") { model.playOriginal(track) }
            Button("Remove", systemImage: "trash", role: .destructive) { model.deleteTracks(at: IndexSet(integer: index)) }.disabled(model.locked)
        }
    }

    private var analysisCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Track analysis").font(.headline)
            if let result = model.selectedResult, let source = result.source {
                Text(result.name).font(.caption).foregroundStyle(.secondary)
                loudnessMeters(source)
                spectrum(source)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 10)], spacing: 10) {
                    metricCard("LUFS Integrated", source.lufs_integrated, result.delivered?.lufs_integrated, " LUFS", target: result.assigned_target_lufs)
                    metricCard("True peak", source.true_peak_db, result.delivered?.true_peak_db, " dBTP")
                    metricCard("LUFS short-term", source.lufs_short_term_max, result.delivered?.lufs_short_term_max, "")
                    metricCard("RMS", source.rms_db, result.delivered?.rms_db, " dB")
                    metricCard("Dynamic range", source.dynamic_range_db, result.delivered?.dynamic_range_db, " dB")
                    metricCard("LRA", source.loudness_range_lu, result.delivered?.loudness_range_lu, " LU")
                    metricCard("PLR", source.peak_to_loudness_ratio, result.delivered?.peak_to_loudness_ratio, " dB")
                    metricCard("Stereo width", source.stereo_width.map { $0 * 100 }, result.delivered?.stereo_width.map { $0 * 100 }, "%")
                    metricCard("Peak", source.peak_db, result.delivered?.peak_db, " dB")
                    metricCard("Correlation", source.stereo_correlation, result.delivered?.stereo_correlation, "")
                    metricCard("Momentary LUFS", source.lufs_momentary_max, result.delivered?.lufs_momentary_max, "")
                }
                Text("\(source.metadata.format) · \(source.metadata.sample_rate) Hz · \(source.metadata.channels) ch").font(.caption).foregroundStyle(.secondary)
                if let target = result.assigned_target_lufs { Text("Assigned target: \(metric(target, " LUFS"))").font(.caption).foregroundStyle(violet) }
                ForEach(result.warnings, id: \.self) { warning in Label(warning.message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            } else {
                Text("Run Analyze All to see loudness, dynamics and frequency balance.").font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 22))
    }
    private func fullComparisonCard(result: TrackResult, source: Analysis) -> some View {
        VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Level-matched full master A/B").font(.headline)
                        help("Full-master A/B", "Compares your entire original and delivered master, attenuating the louder file. Both sides share a playhead.", recommendation: "Compare at the same position; check detail, dynamics and distortion.")
                    }
                    Text("Compare source and delivered master at the same position, with the louder file attenuated.").font(.caption).foregroundStyle(.secondary)
                    TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Button("A · Original") { model.compare("Original") }.buttonStyle(.bordered)
                                Button("B · Mastered") { model.compare("Mastered") }.buttonStyle(.bordered)
                                if model.fullComparisonPlaying { Button("Pause", systemImage: "pause") { model.pauseFullComparison() }.labelStyle(.iconOnly) }
                            }
                            let duration = min(source.metadata.duration_secs, result.delivered?.metadata.duration_secs ?? source.metadata.duration_secs)
                            if duration.isFinite, duration > 0 {
                                Slider(value: Binding(get: { min(model.fullComparisonPosition, duration) }, set: { model.seekFullComparison($0) }), in: 0...duration)
                                    .accessibilityLabel("Master comparison playhead")
                            }
                        }
                    }
        }
    }

    private var previewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Level-matched A/B preview").font(.headline)
                help("Level-matched A/B", "Compares the original and processed audio at equal perceived loudness and the same playhead position, so louder is not automatically judged better.", recommendation: "Listen for tonal balance, transient clarity and distortion.")
            }
            Text("Switch at the same playhead position without loudness bias. Uses your selected mastering settings.").font(.caption).foregroundStyle(.secondary)
            Button("Render 30s preview", systemImage: "waveform") { model.start(analyze: false, renderPreview: true) }
                .buttonStyle(.bordered)
                .disabled(!model.connected || model.locked || model.selected == nil || (model.backend == "matchering" && model.reference == nil))
            if let preview = model.preview, preview.trackID == model.selected {
                TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                    VStack(alignment: .leading) {
                        HStack {
                            Button("A · Original") { model.auditionPreview("Original") }.buttonStyle(.bordered).tint(model.previewSide == "Original" ? masterAccent : .gray)
                            Button("B · Mastered") { model.auditionPreview("Mastered") }.buttonStyle(.bordered).tint(model.previewSide == "Mastered" ? masterAccent : .gray)
                            if model.previewPlaying { Button("Pause", systemImage: "pause") { model.pausePreview() }.labelStyle(.iconOnly) }
                        }
                        Slider(value: Binding(get: { min(model.previewPosition, preview.duration) }, set: { model.seekPreview($0) }), in: 0...preview.duration)
                            .accessibilityLabel("Preview playhead")
                        Text(String(format: "%.1f / %.1f s", model.previewPosition, preview.duration)).font(.caption.monospacedDigit())
                    }
                }
            }
        }.padding(12).overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.12)) }
    }
    private func metric(_ value: Double?, _ suffix: String) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f", value) + suffix
    }
    private func metricCard(_ label: String, _ before: Double?, _ after: Double?, _ suffix: String, target: Double? = nil) -> some View {
        MetricTile(label: label, before: before, after: after, suffix: suffix, target: target)
    }

    private func loudnessMeters(_ a: Analysis) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            meter("Integrated", a.lufs_integrated)
            meter("Short-term max", a.lufs_short_term_max)
            meter("Peak", a.peak_db)
            meter("True peak", a.true_peak_db)
        }
    }
    private func meter(_ label: String, _ value: Double?) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).frame(width: 100, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.10))
                    if let value, value.isFinite {
                        Capsule().fill(value > -6 ? Color.orange : Color.green)
                            .frame(width: geo.size.width * CGFloat(max(0, min(1, (value + 60) / 60))))
                    }
                }
            }.frame(height: 9)
            Text(metric(value, "")).font(.caption.monospacedDigit()).frame(width: 46, alignment: .trailing)
        }
    }
    private func spectrum(_ analysis: Analysis) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Frequency balance").font(.caption.weight(.medium))
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(["sub_bass", "bass", "low_mid", "mid", "upper_mid", "presence", "brilliance"], id: \.self) { key in
                    spectrumBand(key, db: analysis.frequency_bands[key] ?? nil)
                }
            }
        }
    }

    private func spectrumBand(_ key: String, db: Double?) -> some View {
        let titles = ["sub_bass": "Sub", "low_mid": "Low mid", "upper_mid": "High mid", "brilliance": "Air"]
        let scaled: Double = ((db ?? -60.0) + 60.0) * (70.0 / 60.0)
        let height = CGFloat(max(3.0, min(70.0, scaled)))
        return VStack(spacing: 4) {
            Text(metric(db, "")).font(.caption2.monospacedDigit()).lineLimit(1)
            RoundedRectangle(cornerRadius: 4).fill(spectrumColor(key)).frame(height: height)
            Text(titles[key] ?? key.capitalized).font(.caption2).lineLimit(2)
                .multilineTextAlignment(.center).accessibilityLabel(key.replacingOccurrences(of: "_", with: " "))
        }.frame(maxWidth: .infinity)
    }

    private func spectrumColor(_ key: String) -> Color {
        switch key {
        case "sub_bass": return .red
        case "bass": return .orange
        case "low_mid": return .green
        case "mid": return cyan
        case "upper_mid": return .blue
        case "presence": return violet
        default: return .pink
        }
    }

    private func presetButton(name: String, target: Double) -> some View {
        let fill = model.target == target ? cyan.opacity(0.17) : masterCanvas
        return Button {
            model.target = target
        } label: {
            VStack {
                Text(name).font(.caption.weight(.medium))
                Text(metric(target, " LUFS")).font(.caption.monospacedDigit())
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .background(fill, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
    }

    private var masterPanel: Color { colorScheme == .dark ? panel : Color(uiColor: .secondarySystemGroupedBackground) }
    private var masterAccent: Color { colorScheme == .dark ? cyan : Color(red: 0.0, green: 0.38, blue: 0.50) }
    private var masterCanvas: Color { colorScheme == .dark ? canvasColor : Color(uiColor: .systemBackground) }

    private func help(_ title: String, _ explanation: String, recommendation: String,
                      apply: (() -> Void)? = nil) -> some View {
        SettingHelpButton(title: title, explanation: explanation, recommendation: recommendation,
                          apply: apply, canApply: !model.settingsLocked)
    }

    private var masteringControls: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Mastering").font(.title.bold())
            VStack(alignment: .leading, spacing: 18) {
                backendControls
                if model.backend == "bakuage" {
                    BakuageControls(value: $model.bakuage).disabled(model.settingsLocked)
                } else {
                    loudnessControls
                    albumControls
                    deliveryControls
                    advancedGuidance
                    trackGuidance
                }
            }
            if model.status?.terminal == true { Text("Save and clear the Mac job before starting another. Settings remain editable.").font(.subheadline).foregroundStyle(.secondary) }
            Button { model.start(analyze: false) } label: {
                Label("Start Mastering", systemImage: "waveform.path").font(.headline).frame(maxWidth: .infinity).padding(12)
            }.buttonStyle(.borderless).glassEffect(.regular.tint(cyan.opacity(0.25)).interactive(), in: Capsule())
                .disabled(model.locked || !model.connected || model.tracks.isEmpty || (model.backend == "matchering" && model.reference == nil))
        }
    }

    private var loudnessControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Preset & loudness").font(.headline)
                help("Mastering profile", "Presets set a starting loudness target, not a different processing engine. Higher loudness can require more peak control; lower loudness gives transient detail more room.", recommendation: "Balanced: −12 LUFS; conservative: −14 LUFS; aggressive: −10 LUFS.", apply: { model.target = MasteringGuidance.balancedTarget })
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105))]) {
                ForEach(presets.indices, id: \.self) { index in
                    presetButton(name: presets[index].0, target: presets[index].1)
                }
            }
            .disabled(model.settingsLocked)
            HStack {
                Text("Target LUFS")
                help("Target LUFS", "How loud the finished recording should sound overall. Moving toward zero makes it louder and may require compression; moving farther below zero favors headroom. A target is not a quality score.", recommendation: "−12 LUFS balanced; −14 conservative; −10 aggressive.", apply: { model.target = MasteringGuidance.balancedTarget })
                Spacer()
                Text(metric(model.target, " LUFS")).font(.title3.monospacedDigit()).foregroundStyle(masterAccent)
            }
            Slider(value: $model.target, in: MasteringGuidance.targetRange, step: 0.5)
                .accessibilityLabel("Target loudness in LUFS").disabled(model.settingsLocked)
        }.padding(16).background(masterPanel, in: RoundedRectangle(cornerRadius: 22))
    }

    @ViewBuilder private var albumControls: some View {
        if model.tracks.count > 1 {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Toggle("Album continuity", isOn: $model.albumMode).disabled(model.settingsLocked)
                    help("Album continuity", "Treats the recordings as one project, retaining some of their original loudness differences. Turn it off for independent tracks at the same target.", recommendation: "On for an album; off for unrelated singles.", apply: { model.albumMode = true })
                }
                Text("Preserve intentional relative loudness differences.").font(.caption).foregroundStyle(.secondary)
                if model.albumMode {
                    HStack {
                        Text("Max relative offset")
                        help("Maximum relative offset", "How far a track's automatic target can move above or below the album target based on its source loudness. Smaller values keep the album tighter; larger values preserve more contrast. Manual offsets are added afterward.", recommendation: "0.5 LU tight; 1.0 LU balanced; 1.5 LU wider.", apply: { model.maxOffset = MasteringGuidance.balancedOffset })
                        Spacer()
                        Text(String(format: "%.2f LU", model.maxOffset)).monospacedDigit()
                    }
                    Slider(value: $model.maxOffset, in: MasteringGuidance.relativeRange, step: 0.25)
                        .accessibilityLabel("Maximum relative offset").disabled(model.settingsLocked)
                    Text("Automatic range: " + metric(max(MasteringGuidance.targetRange.lowerBound, model.target - model.maxOffset), "") + " to " + metric(min(MasteringGuidance.targetRange.upperBound, model.target + model.maxOffset), " LUFS") + " before manual offsets.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    ForEach($model.tracks) { $track in
                        VStack(alignment: .leading) {
                            HStack {
                                Text(track.name).lineLimit(2)
                                help("Individual track offset", "Adds a personal adjustment after automatic album matching. Positive makes this track louder; negative makes it quieter. It does not change the other tracks.", recommendation: "0 LU by default; ±0.5 LU for subtle changes.", apply: { track.offset = 0 })
                                Spacer()
                                Text(String(format: "%+.2f LU", track.offset)).monospacedDigit()
                            }.font(.subheadline)
                            Slider(value: $track.offset, in: MasteringGuidance.manualRange, step: 0.25)
                                .accessibilityLabel("Offset for " + track.name).disabled(model.settingsLocked)
                        }
                    }
                }
            }.padding(16).background(masterPanel, in: RoundedRectangle(cornerRadius: 22))
        }
    }

    private var backendControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Backend").font(.headline)
                help("Backend", "Native uses the Mac’s bundled Hybrid Demucs engine and an optional tonal reference. Matchering compares your recording to a reference for tonal and dynamic matching. AI advisory proposes settings for native DSP; Local ML runs the compatibility model. Auto tries Matchering when a reference is provided and can fall back to Native.", recommendation: "Matchering with a suitable reference; Native for independent mastering.", apply: { model.backend = model.reference != nil ? "matchering" : "native" })
            }
            Picker("Backend", selection: $model.backend) {
                Text("Auto").tag("auto"); Text("Native").tag("native"); Text("Matchering").tag("matchering"); Text("Bakuage Custom").tag("bakuage"); Text("AI advisor").tag("ai"); Text("Local ML").tag("local-ml")
            }.pickerStyle(.menu).disabled(model.settingsLocked)
            if model.backend == "native" {
                Group {
                    Stepper("Bass weight · \(model.nativeMix.bass, specifier: "%.2f") dB", value: $model.nativeMix.bass, in: 0...5, step: 0.25)
                    Stepper("Vocal presence · \(model.nativeMix.presence, specifier: "%.2f") dB", value: $model.nativeMix.presence, in: 0...4, step: 0.25)
                    Stepper("Vocal room · \(Int(model.nativeMix.space))%", value: $model.nativeMix.space, in: 0...25)
                    Text("A reference adjusts bass, vocal presence and highs around your settings.").font(.caption)
                }.disabled(model.settingsLocked)
            }
            if model.backend == "bakuage" {
                Label("For previews and masters, your Mac uploads the source audio and any selected reference to Bakuage. Each track is rendered separately. Credentials stay on your Mac.", systemImage: "icloud.and.arrow.up")
                    .font(.subheadline).foregroundStyle(.orange)
            }
            if model.backend == "ai" {
                HStack {
                    Text("AI provider")
                    help("AI provider", "Selects the service that proposes mastering parameters, not the audio renderer. Local models need to be running on the Mac; remote providers may require credentials. Help and track guidance do not use AI.", recommendation: "Use a configured local provider if you want AI advice.")
                }
                Picker("AI provider", selection: $model.provider) {
                    Text("Ollama").tag("ollama"); Text("LM Studio").tag("lmstudio"); Text("KeyhanStudio").tag("keyhanstudio"); Text("OpenAI").tag("openai"); Text("Anthropic").tag("anthropic")
                }.disabled(model.settingsLocked)
                Text("Models and API keys are configured on the Mac.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button { activeSheet = .reference } label: {
                    Label(model.reference?.name ?? "Choose reference track", systemImage: "music.note.list").lineLimit(2)
                }.buttonStyle(.bordered).disabled(model.locked)
                help("Reference matching", "Choose a recording with a tone and dynamic character you want to approximate. Matchering uses its sound as a reference, then conforms the result to your selected target. Tonal matching is not the same as copying reference loudness.", recommendation: "Use a clean, similar recording. The selected target stays in control.")
            }
            if model.reference != nil {
                Button("Remove reference", role: .destructive) { model.reference = nil }.font(.caption).disabled(model.locked)
            }
            if model.backend == "matchering" && model.reference == nil {
                Text("A reference is required for Matchering.").foregroundStyle(.orange).font(.caption)
            }
        }.padding(16).background(masterPanel, in: RoundedRectangle(cornerRadius: 22))
    }

    private var deliveryControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Delivery").font(.headline)
            HStack {
                Text("Output format")
                help("Output format", "WAV and AIFF store uncompressed audio; FLAC compresses without losing information. MP3 and AAC save space but discard some information and can create new peaks.", recommendation: "WAV for archival fidelity; AAC or MP3 for smaller listening copies.", apply: { model.format = "wav" })
            }
            Picker("Format", selection: $model.format) {
                Text("WAV").tag("wav"); Text("AIFF").tag("aiff"); Text("FLAC").tag("flac"); Text("MP3").tag("mp3"); Text("AAC / M4A").tag("aac")
            }.disabled(model.settingsLocked)
            HStack {
                Text("Bit depth")
                help("Bit depth", "Determines amplitude resolution for PCM output. 16-bit is suitable for CD, 24-bit provides more resolution for a master, and 32-bit increases file size without restoring lost source detail. Lossy codecs do not retain PCM bit depth in the same way.", recommendation: "24-bit WAV or AIFF for mastering.", apply: { model.depth = 24 })
            }
            Picker("Bit depth", selection: $model.depth) { Text("16-bit").tag(16); Text("24-bit").tag(24); Text("32-bit").tag(32) }.disabled(model.settingsLocked)
            Text("Limiter and encoded-file verification remain enabled.").font(.caption).foregroundStyle(.secondary)
        }.padding(16).background(masterPanel, in: RoundedRectangle(cornerRadius: 22))
    }

    // These parameters are intentionally explanations, not pretend controls.
    // The current Mac bridge has no API for changing them.
    private var advancedGuidance: some View {
        DisclosureGroup("Fidelity & advanced guidance") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Advisory values only. These are not adjustable in the current Mac backend; selecting a target does not guarantee the suggested gain or limiter limits.").font(.subheadline).foregroundStyle(.secondary)
                advancedRow("Reference loudness matching", value: "Selected target",
                            explanation: "Copies the reference's measured loudness rather than your chosen target. Tonal reference matching still works with this off.", suggested: "Off; use your own target. Automatic reference loudness matching is not exposed.")
                advancedRow("Normalization direction", value: "Bidirectional guidance",
                            explanation: "Quiet recordings may need amplification; loud recordings may need attenuation. Amplification can use up peak headroom; reducing level usually needs less limiting.", suggested: "Bidirectional. Direction is not independently configurable.")
                advancedRow("Maximum gain", value: "+6 dB suggested",
                            explanation: "Caps how much final normalization can boost audio. A higher cap can expose noise or require limiting; a lower cap may leave the recording quieter.", suggested: "+6 dB initial safeguard. The current engine does not enforce this advisory cap.")
                advancedRow("Limiter reduction", value: "2 dB suggested",
                            explanation: "The amount by which the final limiter turns peaks down. Greater reduction may flatten drums and transients; less reduction can leave a quieter master.", suggested: "2 dB conservative starting point. Not an enforced reduction limit.")
                advancedRow("True-peak ceiling", value: "−2 dBTP advised",
                            explanation: "Provides headroom for reconstructed peaks. A more negative ceiling leaves more space for encoding; a higher ceiling can increase overshoot risk. The current engine chooses its ceiling based on backend and format.", suggested: "−1 to −2 dBTP; use −2 for additional headroom. The estimate below uses −2 dBTP for guidance, not as a new engine setting.")
                advancedRow("Disable limiter", value: "Off",
                            explanation: "A limiter restrains peaks. Disabling it can cause clipping and Matchering cannot guarantee limiter-free processing.", suggested: "Keep unchecked. The mobile workflow retains limiting and delivery verification.")
                advancedRow("Creative mastering", value: "Backend dependent",
                            explanation: "Processing beyond loudness and peak correction, such as EQ, dynamics or stereo changes. More processing can change the original character.", suggested: "Source-dependent; use A/B to decide. There is no independent creative toggle.")
            }.padding(.top, 8)
        }.font(.headline).padding(16).background(masterPanel, in: RoundedRectangle(cornerRadius: 22))
    }

    private func advancedRow(_ title: String, value: String, explanation: String, suggested: String) -> some View {
        HStack {
            Text(title).font(.subheadline)
            help(title, explanation, recommendation: suggested)
            Spacer(minLength: 0)
            Text(value).font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    private var trackGuidance: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Track recommendations").font(.headline)
                help("Track recommendations", "Uses your measured source loudness and true peak, the current album target and manual offsets. The proposed gain is a constant-level estimate, not a prediction of the processed master.", recommendation: "Apply a quieter target only when you want to trade loudness for headroom. The Mac still verifies the delivered audio.")
            }
            Text("Personalized suggestions for a cleaner master. These estimates are guidance, not settings enforced by the engine.").font(.body).foregroundStyle(.secondary)
            if model.tracks.isEmpty {
                Text("Import tracks in Studio to get recommendations.").font(.subheadline).foregroundStyle(.secondary)
            } else {
                let sources = model.tracks.indices.compactMap { index in
                    model.results.first(where: { $0.index == index })?.source?.lufs_integrated
                }
                if sources.count != model.tracks.count || sources.contains(where: { !$0.isFinite }) {
                    Text("Analyze all tracks in Studio for measured recommendations. Album targets require every track's loudness.").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(Array(model.tracks.enumerated()), id: \.element.id) { index, track in
                    trackRecommendation(index: index, track: track, sources: sources)

                }
            }
        }.padding(16).background(masterPanel, in: RoundedRectangle(cornerRadius: 22))
    }

    @ViewBuilder private func trackRecommendation(index: Int, track: ImportedTrack, sources: [Double]) -> some View {
        let source = model.results.first(where: { $0.index == index })?.source
        let album = model.albumMode && model.tracks.count > 1
        let base: Double? = album ? (sources.count == model.tracks.count ? MasteringGuidance.albumBase(source: source?.lufs_integrated ?? .nan, allSources: sources, target: model.target, limit: model.maxOffset) : nil) : model.target
        VStack(alignment: .leading, spacing: 7) {
            Text(track.name).font(.headline).fixedSize(horizontal: false, vertical: true)
            if let base, let advice = MasteringGuidance.advice(source: source?.lufs_integrated, peak: source?.true_peak_db,
                assigned: MasteringGuidance.assignedTarget(base: base, manualOffset: album ? track.offset : 0)) {
                Label(advice.direction, systemImage: advice.suggestedGain < -0.05 ? "speaker.minus.fill" : advice.suggestedGain > 0.05 ? "speaker.plus.fill" : "checkmark.circle")
                    .font(.headline).foregroundStyle(advice.constrained ? Color.orange : masterAccent)
                Text(String(format: "%+.2f dB", advice.suggestedGain)).font(.system(.largeTitle, design: .rounded).weight(.semibold)).monospacedDigit()
                Text(advice.constrained
                     ? "Your peaks leave too little room for the requested loudness. A quieter target may preserve more detail and avoid heavy limiting."
                     : advice.suggestedGain < -0.05
                        ? "This recording is louder than the target. Lowering its volume should leave more room for peaks."
                        : advice.suggestedGain > 0.05
                            ? "This recording is quieter than the target. A modest boost fits the available peak headroom."
                            : "This recording is already close to your target. Little volume adjustment is needed.")
                    .font(.body).fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        recommendationValue("Current", advice.source)
                        Divider().frame(height: 42)
                        recommendationValue("Your target", advice.assigned)
                        Divider().frame(height: 42)
                        recommendationValue("Suggested", advice.suggestedTarget)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        recommendationValue("Current", advice.source)
                        recommendationValue("Your target", advice.assigned)
                        recommendationValue("Suggested", advice.suggestedTarget)
                    }
                }.padding(.vertical, 8)
                DisclosureGroup("Technical details") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(format: "Requested gain: %+.2f dB", advice.requestedGain))
                        Text(String(format: "Headroom to −2 dBTP: %+.2f dB", advice.headroom))
                        Text("Advisory gain cap: +6 dB. A constant-level estimate; mastering may change peaks. Listen and verify the delivered audio.")
                    }.font(.body).foregroundStyle(.secondary).padding(.top, 7)
                }.font(.body)
                if advice.constrained {
                    if album, let offset = MasteringGuidance.applicableValue(advice.suggestedTarget - base, step: 0.25, range: MasteringGuidance.manualRange),
                       MasteringGuidance.targetRange.contains(advice.suggestedTarget),
                       MasteringGuidance.assignedTarget(base: base, manualOffset: offset) <= advice.suggestedTarget + 1e-8 {
                        Button(String(format: "Apply Recommendation · %+.2f LU offset", offset)) {
                            guard model.tracks.indices.contains(index), model.tracks[index].id == track.id else { return }
                            model.tracks[index].offset = offset
                        }.buttonStyle(.bordered).disabled(model.settingsLocked)
                    } else if !album, model.tracks.count == 1, let target = MasteringGuidance.applicableValue(advice.suggestedTarget, step: 0.5, range: MasteringGuidance.targetRange) {
                        Button("Apply Recommendation · " + metric(target, " LUFS")) { model.target = target }
                            .buttonStyle(.bordered).disabled(model.settingsLocked)
                    } else {
                        Text("Adjust the album or shared batch target manually; this recommendation cannot be applied to just this track with the current settings.").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Source loudness and true peak (and all album analyses in album mode) are required.").font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(16).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private func recommendationValue(_ label: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(metric(value, " LUFS")).font(.body.weight(.semibold)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var jobCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.locked || !model.message.isEmpty {
                HStack {
                    if model.busy || model.importing { ProgressView().tint(cyan) }
                    Text(model.message.isEmpty ? "Working…" : model.message).font(.subheadline)
                    Spacer()
                    if model.locked, !model.importing, model.status?.terminal != true {
                        Button("Cancel", role: .destructive) { Task { await model.cancel() } }.font(.caption)
                    }
                }
                if model.busy, let status = model.status, status.state == "uploading", status.expected > 0 {
                    ProgressView(value: Double(status.uploaded), total: Double(status.expected)).tint(cyan)
                } else if model.busy, let status = model.status, status.state == "running",
                          let completed = status.progress_completed, let total = status.progress_total, total > 0 {
                    let fraction = min(1.0, max(0.0, Double(completed) / Double(total)))
                    ProgressView(value: fraction).tint(cyan)
                    HStack {
                        Text("Work completed")
                        Spacer()
                        Text(fraction.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                    }.font(.subheadline).foregroundStyle(.secondary)
                    Text("Each stage may take a different amount of time.").font(.caption).foregroundStyle(.secondary)
                }
                if !model.busy && !model.importing && (model.status?.terminal != true || model.previewPending) && model.locked {
                    Button("Resume status") { model.resume() }
                }
                if model.completedMasterJob != nil {
                    Button("View completed masters", systemImage: "checkmark.circle") { navigate(.complete) }
                }
                if model.status?.terminal == true {
                    Button("Finish / clear Mac job") { clearJob = true }
                        .font(.subheadline).disabled(model.busy || model.transfersActive)
                    Text("Download outputs before clearing the Mac job.").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Mac processes audio; the phone controls and verifies delivery.").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(tab == 1 ? masterPanel : panel, in: RoundedRectangle(cornerRadius: 22))
    }

    private var successPage: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 50)).foregroundStyle(.green)
                Text(model.report != nil ? "Album complete" : "Mastering complete").font(.title.bold())
                Text("\(model.results.filter { $0.output_id != nil }.count) mastered tracks").font(.body).foregroundStyle(.secondary)
                if let report = model.report {
                    Text("Delivered spread · " + metric(report.delivered_loudness_spread_lu, " LU")).font(.subheadline).foregroundStyle(cyan)
                }
                Button("Track analysis", systemImage: "waveform") { navigate(.analyze) }.buttonStyle(.bordered)
            }.frame(maxWidth: .infinity).padding(.vertical, 12)
            HStack {
                Text("Your masters").font(.title2.bold())
                Spacer()
                if model.canDownload && model.deliveryFiles.contains(where: { model.exports[$0.0] == nil }) {
                    Button { Task { await model.downloadAll() } } label: {
                        if model.downloadingAll { ProgressView() }
                        else { Label("Download all", systemImage: "arrow.down.to.line") }
                    }.buttonStyle(.bordered).disabled(model.transfersActive || model.busy)
                }
            }
            if !model.exports.isEmpty {
                Button("Share downloaded files", systemImage: "square.and.arrow.up") {
                    exportSheet = ExportSheet(urls: model.deliveryFiles.compactMap { model.exports[$0.0] })
                }.buttonStyle(.bordered).disabled(sharing)
            }
            if model.canDownload {
                Button("Save masters to Mac Library", systemImage: "rectangle.stack.badge.plus") {
                    Task { await model.archiveMasters() }
                }.buttonStyle(.bordered).disabled(model.busy || model.transfersActive)
                if !model.message.isEmpty { Text(model.message).font(.subheadline).foregroundStyle(.secondary) }
            }
            deliveryContent
            if model.results.contains(where: { !$0.warnings.isEmpty }) {
                Label("Review track analysis for delivery warnings and target differences.", systemImage: "exclamationmark.triangle")
                    .font(.subheadline).foregroundStyle(.orange)
            }
            if model.status?.terminal == true {
                Divider()
                Button("Finish / clear Mac job") { clearJob = true }.disabled(model.busy || model.transfersActive || sharing)
                Text("Download outputs before clearing the Mac job. Saved files remain available here.").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var deliveryContent: some View {
        LazyVStack(spacing: 0) {
            ForEach(model.results) { result in
                if let id = result.output_id, let name = result.output_name {
                    outputRow(id: id, name: name, result: result)
                    Divider()
                }
            }
            if model.report != nil {
                outputRow(id: "report", name: "audiomaster-album-report.json", result: nil)
            }
        }
    }

    private func outputRow(id: String, name: String, result: TrackResult?) -> some View {
        let cached = model.exports[id] != nil
        let loading = model.downloading.contains(id)
        let available = cached || (model.canDownload && !model.busy && !model.transfersActive)
        return HStack(spacing: 10) {
            Button {
                if result != nil { Task { await model.toggleOutput(id, name: name) } }
                else { shareOutput(id, name: name) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: result == nil ? "doc.text" : "waveform")
                        .font(.title2).foregroundStyle(model.isOutputPlaying(id) ? Color.green : cyan)
                        .frame(width: 44, height: 52)
                        .background(panel, in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 5) {
                        Text(result == nil ? "Album verification report" : name).font(.body.weight(.medium))
                            .foregroundStyle(model.isOutputPlaying(id) ? Color.green : Color.primary).lineLimit(2)
                        if let result {
                            Text("Track \(result.index + 1) · " + metric(result.delivered?.lufs_integrated, " LUFS"))
                                .font(.subheadline).foregroundStyle(.secondary)
                            if let target = result.assigned_target_lufs {
                                Text("Target " + metric(target, " LUFS")).font(.subheadline).foregroundStyle(violet)
                            }
                        } else { Text("JSON · loudness verification").font(.subheadline).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!available)
            if loading { ProgressView().frame(width: 44, height: 44) }
            else if !cached && model.canDownload {
                Button { Task { await model.download(id, name: name) } } label: {
                    Image(systemName: "arrow.down.circle").font(.title2).frame(width: 44, height: 44)
                }.disabled(model.transfersActive || model.busy).accessibilityLabel("Download " + name)
            } else if result != nil && cached {
                Button { Task { await model.toggleOutput(id, name: name) } } label: {
                    Image(systemName: model.isOutputPlaying(id) ? "pause.circle" : "play.circle")
                        .font(.title2).frame(width: 44, height: 44)
                }.accessibilityLabel(model.isOutputPlaying(id) ? "Pause mastered audio" : "Play mastered audio")
            }
            Button { shareOutput(id, name: name) } label: {
                Image(systemName: "square.and.arrow.up").font(.title3).frame(width: 44, height: 44)
            }.disabled(sharing || !available).accessibilityLabel("Save or share " + name)
        }.buttonStyle(.plain).padding(.vertical, 10)
    }

    private func shareOutput(_ id: String, name: String) {
        guard !sharing, exportSheet == nil else { return }
        if let cached = model.exports[id] { exportSheet = ExportSheet(urls: [cached]); return }
        sharing = true
        Task {
            defer { sharing = false }
            if let url = await model.download(id, name: name) { exportSheet = ExportSheet(urls: [url]) }
        }
    }

    private var settings: some View {
        SettingsScreen(model: model, openPair: { healthTab = false; activeSheet = nil; tab = 2 },
                       openHealth: { healthTab = true; activeSheet = nil; tab = 2 },
                       replay: { activeSheet = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showIntroduction = true } })
    }

}


/// Measured local source waveform; segment values are sample statistics, not LUFS.
struct WaveformOverview: View {
    let url: URL
    let position: () -> Double
    let seek: (Double) -> Void
    var height: CGFloat = 144
    var compact = false
    var onDuration: (Double) -> Void = { _ in }
    @State private var envelope: WaveformEnvelope?
    @State private var failed = false
    @State private var scrubTime: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let envelope {
                TimelineView(.periodic(from: .now, by: 0.15)) { _ in
                    let time = min(envelope.duration, max(0, scrubTime ?? position()))
                    GeometryReader { geo in
                        let x = CGFloat(time / envelope.duration) * geo.size.width
                        ZStack(alignment: .leading) {
                            Canvas { context, size in
                                let spacing = size.width / CGFloat(envelope.bins.count)
                                for (index, bin) in envelope.bins.enumerated() {
                                    let height = max(1, CGFloat(min(1, bin.peak)) * size.height)
                                    let px = (CGFloat(index) + 0.5) * spacing
                                    var bar = Path()
                                    bar.move(to: CGPoint(x: px, y: (size.height - height) / 2))
                                    bar.addLine(to: CGPoint(x: px, y: (size.height + height) / 2))
                                    let color = bin.peak >= 1 ? Color.orange : cyan
                                    context.stroke(bar, with: .color(px <= x ? color : color.opacity(0.48)), lineWidth: 0.9)
                                }
                            }
                            Rectangle().fill(.white).frame(width: 2).offset(x: min(max(0, x), max(0, geo.size.width - 2)))
                            if scrubTime != nil {
                                VStack {
                                    HStack(spacing: 10) {
                                        Text(WaveformEnvelope.timestamp(time)).foregroundStyle(cyan)
                                        let bin = envelope.bin(at: time)
                                        Text("Peak " + level(bin.peakDB)).foregroundStyle(bin.peak >= 1 ? Color.orange : Color.primary)
                                        Text("RMS " + level(bin.rmsDB)).foregroundStyle(violet)
                                    }.font(.caption.monospacedDigit()).padding(10)
                                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
                                    Spacer()
                                }.frame(maxWidth: .infinity)
                                    .allowsHitTesting(false)
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                            let t = min(1, max(0, Double(value.location.x / max(1, geo.size.width)))) * envelope.duration
                            scrubTime = t
                            seek(t)
                        }.onEnded { _ in scrubTime = nil })
                    }.frame(height: height)
                    .accessibilityLabel("Source waveform")
                    .accessibilityValue(WaveformEnvelope.timestamp(time))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: seek(min(envelope.duration, time + 5))
                        case .decrement: seek(max(0, time - 5))
                        @unknown default: break
                        }
                    }
                    HStack {
                        Text(WaveformEnvelope.timestamp(time)).foregroundStyle(cyan)
                        Spacer()
                        Text("−" + WaveformEnvelope.timestamp(max(0, envelope.duration - time))).foregroundStyle(.secondary)
                    }.font(.caption.monospacedDigit())
                }
                if !compact { Text("Drag to seek · segment peak & RMS in dBFS").font(.caption).foregroundStyle(.secondary) }
            } else if failed {
                Text("Waveform unavailable for this audio file.").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView("Reading waveform…").font(.caption).frame(maxWidth: .infinity, minHeight: height)
            }
        }.task(id: url) {
            envelope = nil; failed = false; scrubTime = nil; onDuration(0)
            let input = url
            let worker = Task.detached(priority: .utility) { try WaveformEnvelope.read(input) }
            do {
                let value = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                if !Task.isCancelled { envelope = value; onDuration(value.duration) }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
    private func level(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "−∞"
    }
}

/// A persistent, reusable transport, independent of analysis and mastering panels.
private struct StudioPlaybackDock: View {
    @ObservedObject var model: Workspace
    let track: ImportedTrack
    @State private var duration = 0.0

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Label(model.transportTitle(track), systemImage: "waveform").font(.caption.weight(.semibold)).foregroundStyle(cyan)
                Spacer()
            }
            WaveformOverview(url: model.transportURL(track), position: { model.transportPosition(track) },
                             seek: { model.seekTransport(track, to: $0) }, height: 46, compact: true,
                             onDuration: { duration = $0 })
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                HStack(spacing: 26) {
                    Button {
                        var value = model.monitor(for: track); value.repeatTrack.toggle(); model.setMonitor(value, for: track)
                    } label: {
                        Image(systemName: "repeat").foregroundStyle(model.monitor(for: track).repeatTrack ? cyan : Color.secondary)
                    }.disabled(model.isComparisonTransport(track))
                        .accessibilityLabel(model.monitor(for: track).repeatTrack ? "Disable repeat original" : "Repeat original")
                    Button { skip(-10) } label: { Image(systemName: "gobackward.10") }
                        .disabled(duration <= 0).accessibilityLabel("Back ten seconds")
                    Button { model.toggleTransport(track) } label: {
                        Image(systemName: model.transportPlaying(track) ? "pause.fill" : "play.fill")
                            .font(.title2).frame(width: 52, height: 44)
                            .glassEffect(.regular.tint(cyan.opacity(0.2)).interactive(), in: Capsule())
                    }.accessibilityLabel(model.transportPlaying(track) ? "Pause" : "Play")
                    Button { skip(10) } label: { Image(systemName: "goforward.10") }
                        .disabled(duration <= 0).accessibilityLabel("Forward ten seconds")
                    Button {
                        model.seekTransport(track, to: 0)
                    } label: { Image(systemName: "backward.end") }
                        .disabled(duration <= 0).accessibilityLabel("Return to start")
                }.font(.title3).buttonStyle(.plain).foregroundStyle(cyan)
                    .frame(maxWidth: .infinity)
            }
        }.padding(.horizontal, 12).padding(.vertical, 8)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
    }
    private func skip(_ delta: Double) {
        model.seekTransport(track, to: StudioTransport.clampedTime(model.transportPosition(track) + delta, duration: duration))
    }
}

private struct TrackInformation: View {
    let track: ImportedTrack
    let metadata: Metadata?
    @State private var local: Metadata?

    var body: some View {
        NavigationStack {
            List {
                Section("File") {
                    Text(track.name).font(.headline)
                    if let info = metadata ?? local {
                        LabeledContent("Format", value: info.format.uppercased())
                        LabeledContent("Duration", value: WaveformEnvelope.timestamp(info.duration_secs))
                        LabeledContent("Sample rate", value: "\(info.sample_rate) Hz")
                        LabeledContent("Channels", value: "\(info.channels)")
                        if let depth = info.bit_depth { LabeledContent("Bit depth", value: "\(depth)-bit") }
                    } else { Text("Audio metadata unavailable").foregroundStyle(.secondary) }
                }
                Section { ShareLink(item: track.url) { Label("Share original", systemImage: "square.and.arrow.up") } }
            }.navigationTitle("Track info").navigationBarTitleDisplayMode(.inline)
        }.task(id: track.id) {
            if metadata == nil {
                let url = track.url
                local = await Task.detached(priority: .utility) { () -> Metadata? in
                    guard let audio = try? AVAudioFile(forReading: url), audio.processingFormat.sampleRate > 0 else { return nil }
                    return Metadata(sample_rate: Int(audio.processingFormat.sampleRate), channels: Int(audio.processingFormat.channelCount),
                                    duration_secs: Double(audio.length) / audio.processingFormat.sampleRate,
                                    bit_depth: nil, format: url.pathExtension.uppercased())
                }.value
            }
        }
    }
}

/// The original Workspace information presentation, reused by Master.
private struct ContextualHelpPanel<Content: View>: View {
    let title: String
    @Binding var isPresented: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button { isPresented = false } label: {
                    Image(systemName: "xmark.circle.fill").frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel("Close explanation")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.defaultScrollAnchor(.top).frame(maxHeight: 320)
        }.padding(18).frame(idealWidth: 290, maxWidth: 320)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
            .presentationCompactAdaptation(.popover)
    }
}

private struct SettingHelpButton: View {
    let title: String
    let explanation: String
    let recommendation: String
    var apply: (() -> Void)?
    var canApply = true
    @State private var explain = false

    var body: some View {
        Button { explain = true } label: {
            Image(systemName: "info.circle").font(.subheadline)
                .foregroundStyle(.primary)
                .frame(minWidth: 44, minHeight: 44)
                .glassEffect(.regular.interactive(), in: Circle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Help for " + title)
            .accessibilityHint("Show description and recommendation")
            .popover(isPresented: $explain) {
                ContextualHelpPanel(title: title, isPresented: $explain) {
                    Text(explanation).font(.subheadline).foregroundStyle(.secondary)
                    Text("Suggested starting point").font(.subheadline.weight(.semibold))
                    Text(recommendation).font(.subheadline)
                    if let apply {
                        Button("Apply Recommendation") { apply(); explain = false }
                            .buttonStyle(.borderedProminent).disabled(!canApply)
                    }
                }
            }
    }
}

private struct MetricTile: View {
    let label: String
    let before: Double?
    let after: Double?
    let suffix: String
    let target: Double?
    @State private var explain = false

    var body: some View {
        Button { explain = true } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top, spacing: 4) {
                    Text(label).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(cyan.opacity(0.8))
                }
                Text(formatted(before)).font(.subheadline.monospacedDigit()).foregroundStyle(cyan)
                if let after { Text("→ " + formatted(after)).font(.caption.monospacedDigit()).foregroundStyle(.green) }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.12)) }
        }.buttonStyle(.plain)
        .accessibilityHint("Show explanation and interpretation")
        .popover(isPresented: $explain) {
            ContextualHelpPanel(title: label, isPresented: $explain) {
                Text(AnalysisPresentation.explanation(label)).font(.subheadline).foregroundStyle(.secondary)
                if let before, before.isFinite {
                    Text("Original · " + formatted(before)).font(.subheadline.weight(.semibold)).foregroundStyle(cyan)
                    Text(AnalysisPresentation.meaning(label, before, target: target)).font(.subheadline)
                }
                if let after, after.isFinite {
                    Divider()
                    Text("Mastered · " + formatted(after)).font(.subheadline.weight(.semibold)).foregroundStyle(.green)
                    Text(AnalysisPresentation.meaning(label, after, target: target)).font(.subheadline)
                }
            }
        }
    }
    private func formatted(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f", value) + suffix
    }
}

private struct StudioGrid: View {
    var adaptive = false
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        Canvas { context, size in
            var grid = Path()
            for x in stride(from: 0.0, through: Double(size.width), by: 40) {
                grid.move(to: CGPoint(x: x, y: 0)); grid.addLine(to: CGPoint(x: x, y: Double(size.height)))
            }
            for y in stride(from: 0.0, through: Double(size.height), by: 40) {
                grid.move(to: CGPoint(x: 0, y: y)); grid.addLine(to: CGPoint(x: Double(size.width), y: y))
            }
            context.stroke(grid, with: .color(cyan.opacity(0.045)), lineWidth: 1)
        }.background(adaptive && colorScheme == .light ? Color(uiColor: .systemGroupedBackground) : canvasColor).ignoresSafeArea()
    }
}

private struct DeviceSetupView: View {
    @ObservedObject var model: Workspace
    @Binding var health: Bool
    @StateObject private var finder = MacDiscovery()
    @State private var chosen: DiscoveredMac?
    @State private var code = ""
    @State private var manual = false
    @State private var manualAddress = ""
    @State private var manualToken = ""
    @State private var forget = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Picker("Connection view", selection: $health) {
                    Label("Pairing", systemImage: "link").tag(false)
                    Label("Health", systemImage: "stethoscope").tag(true)
                }.pickerStyle(.segmented)
                if health { healthContent } else { pairingContent }
            }.padding(16)
        }
        .background(canvasColor)
        .navigationTitle("Device Setup")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if !model.savedPairing { finder.start() } }
        .onDisappear { finder.stop() }
        .confirmationDialog("Remove this Mac connection?", isPresented: $forget, titleVisibility: .visible) {
            Button("Forget Mac", role: .destructive) { model.forgetPairing(); finder.start() }
        } message: { Text("Removes the saved credential from this iPhone. It does not delete your songs or change the Mac server.") }
    }

    private var pairingContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: model.savedPairing ? "checkmark.shield.fill" : "desktopcomputer")
                        .font(.title2).foregroundStyle(model.savedPairing ? Color.green : cyan)
                        .frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.savedPairing ? "Mac pairing saved" : "Link your mastering Mac")
                            .font(.headline)
                        Text(model.savedPairing ? "Your saved credential can reconnect without another code." : "Pair once, then control AudioMaster from this iPhone.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if model.savedPairing {
                    Divider()
                    statusRow("Mac", model.preferredName, systemImage: "laptopcomputer")
                    if let date = model.pairedAt { statusRow("Added", date.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar") }
                    statusRow("Connection", model.connected ? "Authenticated" : "Not checked", systemImage: "network", good: model.connected)
                    Button("Reconnect", systemImage: "arrow.clockwise") { Task { await model.reconnect() } }
                        .buttonStyle(.borderedProminent).disabled(model.checking || model.locked)
                    Button("Forget Mac", systemImage: "trash", role: .destructive) { forget = true }
                        .disabled(model.checking || model.locked)
                }
            }.studioPanel()

            if !model.savedPairing {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Find a Mac").font(.headline)
                    Text("Launch the AudioMaster server on your Mac, join the same Wi-Fi, and allow Local Network access when prompted.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button(finder.searching ? "Refresh nearby Macs" : "Discover nearby Macs", systemImage: "antenna.radiowaves.left.and.right") { finder.start() }
                        .buttonStyle(.borderedProminent)
                    Text(finder.note).font(.caption).foregroundStyle(.secondary)
                    ForEach(finder.hosts) { mac in
                        Button {
                            chosen = mac; code = ""
                        } label: {
                            HStack {
                                Image(systemName: "laptopcomputer").foregroundStyle(cyan)
                                VStack(alignment: .leading) {
                                    Text(mac.name).font(.subheadline.weight(.semibold))
                                    Text(mac.address).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if chosen == mac { Image(systemName: "checkmark.circle.fill").foregroundStyle(cyan) }
                            }.padding(9)
                        }.buttonStyle(.plain)
                    }
                    if let mac = chosen {
                        Divider()
                        codeEntry(mac)
                    }
                }.studioPanel()
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("Before you connect").font(.headline)
                instruction("1", "Start the Mac server", "Use the AudioMaster Remote launcher. The Mac prints a one-time code.")
                instruction("2", "Select the correct Mac", "Use the same trusted network. Confirm its name before entering a code.")
                instruction("3", "Pair and start mastering", "The credential is saved on your iPhone. Keep the Mac awake.")
                Text("Developer Mode and LocalDevVPN are not required for audio transfers. For remote use, connect both devices through a private VPN or use trusted HTTPS.")
                    .font(.caption).foregroundStyle(.secondary)
            }.studioPanel()

            VStack(alignment: .leading, spacing: 8) {
                Label("Stored securely", systemImage: "lock.shield.fill").font(.headline).foregroundStyle(.green)
                Text("The pairing credential stays in this iPhone’s Keychain. Audio stays on your paired Mac unless you explicitly select an external AI provider.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Text("Local HTTP is not encrypted. Only pair on a trusted network.")
                    .font(.caption).foregroundStyle(.orange)
            }.studioPanel()
            DisclosureGroup("Manual connection / private VPN", isExpanded: $manual) {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("http://your-mac.local:8765", text: $manualAddress).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Manual fallback token", text: $manualToken).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Save and verify") {
                        Task {
                            let oldAddress = model.address, oldToken = model.token, oldName = model.preferredName
                            model.address = manualAddress; model.token = manualToken; model.preferredName = "Manual Mac"
                            await model.connect()
                            if !model.connected {
                                model.address = oldAddress; model.token = oldToken; model.preferredName = oldName
                            } else { manualToken = ""; manual = false }
                        }
                    }.buttonStyle(.bordered).disabled(model.checking || model.locked)
                    Text("Use this when Bonjour cannot cross your VPN or router.").font(.caption).foregroundStyle(.secondary)
                }.padding(.top, 10)
            }.studioPanel()
            if model.checking { ProgressView("Verifying connection…") }
            if model.checkedAt != nil { Text(model.checkNote).font(.caption).foregroundStyle(model.connected ? Color.green : Color.orange) }
        }
    }

    private func codeEntry(_ mac: DiscoveredMac) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Enter the Mac's six-digit code").font(.subheadline.weight(.semibold))
            TextField("000000", text: $code)
                .keyboardType(.numberPad).textContentType(.oneTimeCode)
                .font(.title2.monospacedDigit()).padding(12)
                .background(canvasColor, in: RoundedRectangle(cornerRadius: 12))
                .onChange(of: code) { _, new in code = String(new.filter { $0.isASCII && $0.isNumber }.prefix(6)) }
            Button("Pair with Mac", systemImage: "link") { Task { await model.pair(mac, code: code); if model.savedPairing { code = ""; finder.stop() } } }
                .buttonStyle(.borderedProminent).disabled(code.count != 6 || model.checking || model.locked)
        }
    }

    private func instruction(_ number: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number).font(.caption.bold()).foregroundStyle(.black)
                .frame(width: 27, height: 27).background(cyan, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var healthContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Connection overview").font(.headline)
                statusRow("Pairing", model.savedPairing ? "Saved" : "Not paired", systemImage: "key.horizontal", good: model.savedPairing)
                Divider()
                statusRow("Mac server", model.connected ? "Reachable" : "Not verified", systemImage: "network", good: model.connected)
                Divider()
                statusRow("Mastering session", model.status?.state.capitalized ?? "Idle", systemImage: "waveform.path")
                if let latency = model.latency { statusRow("Round trip", "\(latency) ms", systemImage: "timer") }
            }.studioPanel()
            VStack(alignment: .leading, spacing: 12) {
                Text("Processing engines").font(.headline)
                backendRow("Native", key: "native")
                backendRow("Matchering", key: "matchering")
                backendRow("AI advisor", key: "ai")
                backendRow("Local ML", key: "local-ml")
                Text("Readiness is reported by the Mac CLI, not inferred from the iPhone.").font(.caption).foregroundStyle(.secondary)
            }.studioPanel()
            VStack(alignment: .leading, spacing: 10) {
                Button("Run Connection Check", systemImage: "stethoscope") { Task { await model.reconnect() } }
                    .buttonStyle(.borderedProminent).disabled(!model.savedPairing || model.checking || model.locked)
                if model.checking { ProgressView("Checking Mac and backends…") }
                Label(model.checkNote, systemImage: model.connected ? "checkmark.circle" : "info.circle")
                    .font(.subheadline).foregroundStyle(model.connected ? Color.green : Color.secondary)
                if let date = model.checkedAt { Text("Last checked: " + date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                Text("This check does not start a mastering job or upload audio.").font(.caption).foregroundStyle(.secondary)
            }.studioPanel()
            VStack(alignment: .leading, spacing: 10) {
                Text("Support & network").font(.headline)
                ShareLink(item: model.diagnostics) { Label("Share Diagnostics", systemImage: "square.and.arrow.up") }
                    .buttonStyle(.bordered)
                Text("Report includes OS/build, authenticated health, backend probe, upload progress and recent timestamped events with error codes. No tokens, file names, network addresses or audio.").font(.caption).foregroundStyle(.secondary)
                Divider()
                Text("If discovery fails, check Wi-Fi, Mac firewall, Local Network permission and VPN routing.").font(.subheadline).foregroundStyle(.secondary)
                Button("Return to pairing") { health = false }
            }.studioPanel()
        }
    }

    private func backendRow(_ label: String, key: String) -> some View {
        let available = model.availability[key]
        return statusRow(label, available == true ? "Ready" : available == false ? "Unavailable" : "Unknown",
                         systemImage: "cpu", good: available == true)
    }

    private func statusRow(_ title: String, _ value: String, systemImage: String, good: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: good ? "checkmark.circle.fill" : systemImage).foregroundStyle(good ? Color.green : Color.secondary).frame(width: 23)
            Text(title).font(.subheadline)
            Spacer()
            Text(value).font(.caption).foregroundStyle(good ? Color.green : Color.secondary).multilineTextAlignment(.trailing)
        }
    }
}

private extension View {
    func studioPanel() -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(panel, in: RoundedRectangle(cornerRadius: 20))
            .overlay { RoundedRectangle(cornerRadius: 20).stroke(cyan.opacity(0.08), lineWidth: 1) }
    }
}

private struct SettingsScreen: View {
    @ObservedObject var model: Workspace
    let openPair: () -> Void
    let openHealth: () -> Void
    let replay: () -> Void
    @State private var placeholder: String?
    @State private var reset = false

    var body: some View {
        Form {
            Section("General · Mastering defaults") {
                Picker("Default backend", selection: $model.backend) {
                    Text("Auto").tag("auto"); Text("Native").tag("native"); Text("Matchering").tag("matchering")
                    Text("AI advisor").tag("ai"); Text("Local ML").tag("local-ml")
                }
                Picker("Default bit depth", selection: $model.depth) { Text("16-bit").tag(16); Text("24-bit").tag(24); Text("32-bit").tag(32) }
                Picker("Default format", selection: $model.format) {
                    Text("WAV").tag("wav"); Text("AIFF").tag("aiff"); Text("FLAC").tag("flac"); Text("MP3").tag("mp3"); Text("AAC").tag("aac")
                }
                Stepper("Default target: \(model.target, specifier: "%.1f") LUFS", value: $model.target, in: -24 ... -5, step: 0.5)
                Button("Save Defaults") { model.saveDefaults(); placeholder = "Mastering defaults saved." }
            }.disabled(model.settingsLocked)
            Section("AI & LM Studio") {
                Picker("Default AI provider", selection: $model.provider) {
                    Text("Ollama").tag("ollama"); Text("LM Studio").tag("lmstudio"); Text("KeyhanStudio").tag("keyhanstudio")
                    Text("OpenAI").tag("openai"); Text("Anthropic").tag("anthropic")
                }.disabled(model.settingsLocked)
                Button("Save AI default") { model.saveDefaults(); placeholder = "Defaults saved." }.disabled(model.settingsLocked)
                Text("Model selection, provider URLs and API keys are configured in the Mac’s AudioMaster settings. No API keys are transferred to iPhone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Mac · Hardware") {
                Button(action: openPair) { Label("Pairing & Connection", systemImage: "link") }
                Button(action: openHealth) { Label("Connection Health", systemImage: "stethoscope") }
                Text("The Mac manages GPU availability, FFmpeg and Matchering / Local ML Python paths. Check readiness in Connection Health.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Notifications") {
                Toggle("Job notifications", isOn: Binding(get: { model.notificationsEnabled }, set: { model.setNotifications($0) }))
                Text("Get notified when analysis, previews or mastering finish while AudioMaster can monitor the Mac. iOS may suspend monitoring in the background.").font(.subheadline).foregroundStyle(.secondary)
            }
            Section("Privacy & data") {
                Label("No usage statistics collected", systemImage: "hand.raised.fill").foregroundStyle(.green)
                NavigationLink("Privacy details") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Private by design").font(.title.bold())
                            Text("AudioMaster Remote does not collect analytics or transmit diagnostics automatically. Bakuage sends source and reference audio from the Mac to its cloud service. Audio is sent to the paired Mac for processing. External AI providers operate under their own policies when selected.")
                            Text("Your pairing credential is stored in the iPhone’s Keychain. Share diagnostics only when you choose; exports remain on your device.")
                            Text("Trusted LAN HTTP is not encrypted; use HTTPS or a private VPN for remote connections.")
                        }.padding()
                    }.navigationTitle("Privacy")
                }
                ShareLink(item: model.diagnostics) { Label("Export diagnostics", systemImage: "square.and.arrow.up") }
            }
            Section("About") {
                NavigationLink("About AudioMaster") {
                    VStack(spacing: 16) {
                        Image("AudioMasterLogo").resizable().scaledToFit().frame(width: 95, height: 95)
                        Text("AudioMaster").font(.title.bold())
                        Text("Native iOS companion for desktop AudioMaster").foregroundStyle(.secondary)
                        Link("Original project · KEYHAN-A", destination: URL(string: "https://github.com/KEYHAN-A/AudioMaster")!)
                        Link("iOS fork · cashfoundme", destination: URL(string: "https://github.com/cashfoundme/AudioMaster")!)
                        Text("GPL-3.0-or-later").font(.caption)
                        Spacer()
                    }.padding().navigationTitle("About")
                }
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.7")
                LabeledContent("Build", value: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "7")
                Button(action: replay) { Label("Replay Introduction", systemImage: "sparkles") }
            }
            Section("Updates & feedback") {
                Button("Check for Updates", systemImage: "arrow.down.circle") { placeholder = "Update checking is not connected in this prototype." }
                Button("Report a Bug", systemImage: "ladybug") { placeholder = "Bug reporting is a UI preview; no report was sent." }
                Button("Request a Feature", systemImage: "lightbulb") { placeholder = "Feature requests are a UI preview; nothing was sent." }
            }
            Section {
                Button("Reset AudioMaster settings", role: .destructive) { reset = true }.disabled(model.locked || model.checking)
            } footer: { Text("Resets local defaults and pairing. It does not erase audio or change Mac configuration.") }
            Section {
                VStack(spacing: 7) {
                    Image("AudioMasterLogo").resizable().scaledToFit().frame(width: 50, height: 50)
                    Text("Made with ♥ for music").font(.subheadline).foregroundStyle(.secondary)
                    Text("Original project by KEYHAN-A\niOS app by cashfoundme").font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
            }
        }
        .navigationTitle("Settings").scrollContentBackground(.hidden).background(canvasColor)
        .alert("AudioMaster", isPresented: Binding(get: { placeholder != nil }, set: { if !$0 { placeholder = nil } })) {
            Button("OK") { placeholder = nil }
        } message: { Text(placeholder ?? "") }
        .confirmationDialog("Reset settings and pairing?", isPresented: $reset, titleVisibility: .visible) {
            Button("Reset settings", role: .destructive) { model.forgetPairing(); model.resetDefaults(); replay() }
        }
    }
}

private struct IntroductionView: View {
    let complete: () -> Void
    @State private var page = 0
    private let pages = [
        ("Welcome to AudioMaster", "Analyze and master music using your Mac from a native iPhone or iPad workspace.", "waveform"),
        ("Bring your tracks", "Import audio, explore the waveform and loudness, then choose a reference or album target.", "waveform.path"),
        ("Pair your mastering Mac", "Find your Mac on the same trusted network and enter a one-time code. No iPhone developer pairing required.", "desktopcomputer"),
        ("Your music, your control", "Credentials remain in Keychain. No analytics, no automatic diagnostics uploads. Your Mac performs the processing.", "lock.shield")
    ]
    var body: some View {
        VStack(spacing: 20) {
            HStack {
                Text("AUDIO MASTER / REMOTE").font(.caption.weight(.semibold)).tracking(3).foregroundStyle(.secondary)
                Spacer()
                Button("Skip") { complete() }.font(.subheadline)
            }.padding(.top, 12)
            Spacer()
            if page == 0 {
                Image("AudioMasterLogo").resizable().scaledToFit().frame(width: 125, height: 125)
            } else {
                Image(systemName: pages[page].2).font(.system(size: 55, weight: .light))
                    .foregroundStyle(LinearGradient(colors: [cyan, violet], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 125, height: 125)
                    .background(panel, in: RoundedRectangle(cornerRadius: 32))
            }
            Text(pages[page].0).font(.largeTitle.bold()).multilineTextAlignment(.center)
            Text(pages[page].1).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
            HStack(spacing: 6) {
                ForEach(pages.indices, id: \.self) { index in
                    Capsule().fill(index == page ? cyan : Color.gray.opacity(0.4)).frame(width: index == page ? 24 : 6, height: 6)
                }
            }.accessibilityLabel("Page \(page + 1) of \(pages.count)")
            Button {
                if page == pages.count - 1 { complete() } else { withAnimation { page += 1 } }
            } label: {
                Label(page == pages.count - 1 ? "Get started" : "Continue", systemImage: page == pages.count - 1 ? "checkmark" : "arrow.right")
                    .font(.headline).frame(maxWidth: .infinity).padding(13)
            }.buttonStyle(.borderedProminent).tint(cyan).foregroundStyle(.black)
            if page > 0 { Button("Back") { withAnimation { page -= 1 } }.font(.subheadline) }
        }.padding(24).background(StudioGrid())
    }
}

private struct BakuageControls: View {
    @Binding var value: BakuageSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Custom Mastering", systemImage: "slider.horizontal.3").font(.title2.bold())
            levels
            Divider()
            processing
            Divider()
            delivery
        }.padding(16).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
    }

    private var levels: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Loudness mode", selection: $value.target_loudness_mode) {
                Text("Loudness").tag("loudness")
                Text("YouTube loudness").tag("youtube_loudness")
                Text("RMS").tag("rms")
                Text("Peak").tag("peak")
            }
            numeric("Target", $value.target_loudness, value.target_loudness_mode == "loudness" ? "LUFS" : "dB")
            Picker("Ceiling mode", selection: $value.ceiling_mode) {
                Text("Peak").tag("peak")
                Text("True peak").tag("true_peak")
                Text("Low-pass true peak").tag("lowpass_true_peak")
            }
            numeric("Ceiling", $value.ceiling, "dB")
            Picker("Oversampling", selection: $value.oversample) {
                Text("1×").tag(1)
                Text("2×").tag(2)
            }
        }.pickerStyle(.menu)
    }

    private func numeric(_ title: String, _ binding: Binding<Double>, _ unit: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(title, value: binding, format: .number.grouping(.never))
                .multilineTextAlignment(.trailing).keyboardType(.numbersAndPunctuation)
                .textFieldStyle(.roundedBorder).frame(width: 105)
            Text(unit).foregroundStyle(.secondary)
        }
    }

    private var processing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Automatic mastering", isOn: $value.mastering)
            Text("Matching level · \(Int((value.mastering_matching_level * 100).rounded()))%")
            Slider(value: $value.mastering_matching_level, in: 0...1, step: 0.01)
                .disabled(!value.mastering)
            if !value.mastering {
                Text("Bakuage ignores reference matching when automatic mastering is off. Remove the reference above to avoid uploading it.").font(.caption)
            }
            Picker("Algorithm", selection: $value.mastering_algorithm) {
                Text("V1").tag("v1")
                Text("V2").tag("v2")
            }.pickerStyle(.segmented)
            Picker("Preset", selection: $value.preset) {
                ForEach(["general", "pop", "jazz", "classical"], id: \.self) { Text($0.capitalized).tag($0) }
            }
            numeric("Low cut", $value.low_cut_freq, "Hz")
            numeric("High cut", $value.high_cut_freq, "Hz")
            Toggle("Preserve Bass", isOn: $value.bass_preservation)
            Toggle("Noise reduction", isOn: $value.noise_reduction)
        }
    }

    private var delivery: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Bakuage delivery").font(.headline)
            Picker("Format", selection: $value.output_format) {
                ForEach(["wav", "mp3", "aac"], id: \.self) { Text($0.uppercased()).tag($0) }
            }.pickerStyle(.segmented)
            Picker("Bit depth", selection: $value.bit_depth) {
                ForEach([16, 24, 32], id: \.self) { Text("\($0)-bit").tag($0) }
            }
            Picker("Sample rate", selection: $value.sample_rate) {
                Text("Preserve").tag(0)
                ForEach([44100, 48000, 88200, 96000], id: \.self) { Text("\($0) Hz").tag($0) }
            }
            if value.output_format != "wav" {
                Text("AAC and MP3 are compressed formats without a fixed PCM bit depth.").font(.caption)
            }
        }
    }
}
