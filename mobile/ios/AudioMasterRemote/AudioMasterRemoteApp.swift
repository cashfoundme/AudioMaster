import SwiftUI
import UniformTypeIdentifiers
import AVFoundation

private let cyan = Color(red: 0.22, green: 0.74, blue: 0.89)
private let violet = Color(red: 0.64, green: 0.57, blue: 0.98)
private let panel = Color(red: 0.075, green: 0.10, blue: 0.17)
private let canvasColor = Color(red: 0.025, green: 0.04, blue: 0.08)

@main
struct AudioMasterRemoteApp: App {
    var body: some Scene {
        WindowGroup {
            WorkspaceView()
                .preferredColorScheme(.dark)
                .tint(cyan)
        }
    }
}

struct ImportedTrack: Identifiable {
    let id = UUID()
    let name: String
    let url: URL
    var offset: Double = 0
}

@MainActor
final class Workspace: ObservableObject {
    @Published var tracks: [ImportedTrack] = []
    @Published var reference: ImportedTrack?
    @Published var selected: UUID?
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
    @Published var error: String?
    @Published var connected = false
    @Published var busy = false
    @Published var message = ""
    @Published var exports: [String: URL] = [:]
    @Published var address = UserDefaults.standard.string(forKey: "remoteAddress") ?? ""
    @Published var token = PairingKey.read()
    @Published var playing = false
    @Published var checking = false
    @Published var checkedAt: Date?
    @Published var checkNote = "No connection check yet."
    @Published var availability: [String: Bool] = [:]
    @Published var latency: Int?
    @Published var pairedAt = UserDefaults.standard.object(forKey: "pairedAt") as? Date
    @Published var preferredName = UserDefaults.standard.string(forKey: "macName") ?? "Mac"
    var savedPairing: Bool { !PairingKey.read().isEmpty && UserDefaults.standard.string(forKey: "remoteAddress") != nil }
    @Published var previewSide = "Original"
    private var player: AVAudioPlayer?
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
            message = "Connected to Mac"
            availability = (try? await api.backends())?.backends ?? [:]
        } catch {
            connected = false; availability = [:]; latency = nil
            checkNote = error.localizedDescription
        }
        checkedAt = Date()
    }
    func pair(_ mac: DiscoveredMac, code: String) async {
        guard !checking, !locked else { return }
        checking = true
        defer { checking = false }
        do {
            let newToken = try await RemoteAPI.pair(address: mac.address, code: code)
            let api = try RemoteAPI(address: mac.address, token: newToken)
            let health = try await api.health()
            guard health.api == 1, health.service == "AudioMaster" else { throw RemoteError(message: "Unsupported AudioMaster server") }
            try PairingKey.write(newToken)
            address = mac.address; token = newToken; preferredName = mac.name
            pairedAt = Date()
            UserDefaults.standard.set(pairedAt, forKey: "pairedAt")
            await verify(save: true)
        } catch { checkNote = error.localizedDescription; self.error = error.localizedDescription }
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
        backend = "auto"; provider = "ollama"; format = "wav"; depth = 24; target = -14
        maxOffset = 1.5; albumMode = true; saveDefaults()
    }
    var diagnostics: String {
        "AudioMaster Remote 0.2.0 / build 2\nPairing: \(savedPairing ? "Saved" : "None")\nConnection: \(connected ? "Authenticated" : "Not connected")\nLatency: \(latency.map { String($0) } ?? "Unknown") ms\nBackends: \(availability.keys.sorted().map { "\($0): \(availability[$0] == true ? "Ready" : "Unavailable")" }.joined(separator: ", "))\nJob: \(status?.state ?? "Idle")"
    }
    func importFiles(_ urls: [URL], asReference: Bool) {
        guard !busy && activeID == nil else { return }
        do {
            guard asReference || tracks.count + urls.count <= 20 else { throw RemoteError(message: "Select up to 20 songs.") }
            for url in urls {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let dest = folder.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: dest)
                let track = ImportedTrack(name: url.lastPathComponent, url: dest)
                if asReference {
                    if let old = reference { try? FileManager.default.removeItem(at: old.url.deletingLastPathComponent()) }
                    reference = track
                    break
                }
                tracks.append(track)
                selected = selected ?? track.id
            }
            results = []
            report = nil
        } catch { self.error = error.localizedDescription }
    }
    func deleteTracks(at offsets: IndexSet) {
        guard !busy && activeID == nil else { return }
        stopPlaying()
        for i in offsets { try? FileManager.default.removeItem(at: tracks[i].url.deletingLastPathComponent()) }
        tracks.remove(atOffsets: offsets)
        if !tracks.contains(where: { $0.id == selected }) { selected = tracks.first?.id }
        results = []; report = nil
    }
    var locked: Bool { busy || activeID != nil }
    var selectedResult: TrackResult? {
        guard let i = tracks.firstIndex(where: { $0.id == selected }) else { return nil }
        return results.first(where: { $0.index == i })
    }
    func start(analyze: Bool) {
        guard !locked && !tracks.isEmpty else { return }
        busy = true
        stopPlaying()
        results = []
        report = nil
        exports = [:]
        status = nil
        let snapshot = tracks
        let ref = analyze ? nil : reference
        let spec = JobSpec(tracks: snapshot.map(\.name), reference: ref?.name,
                           mode: analyze ? "analyze" : (albumMode && snapshot.count > 1 ? "album" : "batch"),
                           backend: analyze ? "native" : backend, provider: provider, format: format,
                           bit_depth: depth, target_lufs: target, max_relative_offset_lu: maxOffset, offsets: snapshot.map(\.offset))
        work = Task {
            defer { busy = false }
            do {
                let api = try connection()
                activeAPI = api
                message = "Creating job"
                let created = try await api.create(spec)
                activeID = created.id
                status = created
                for (index, track) in (snapshot + (ref.map { [$0] } ?? [])).enumerated() {
                    try Task.checkCancellation()
                    message = "Uploading \(index + 1) of \(created.expected)"
                    status = try await api.upload(track.url, job: created.id, index: index)
                }
                try Task.checkCancellation()
                status = try await api.start(created.id)
                try await poll(api, id: created.id)
            } catch is CancellationError {
                message = "Stopped waiting; cancel or reconnect to the job."
            } catch {
                self.error = error.localizedDescription
                message = activeID == nil ? "Request failed" : "Connection interrupted — resume or cancel"
            }
        }
    }
    private func poll(_ api: RemoteAPI, id: String) async throws {
        while true {
            let value = try await api.status(id)
            status = value
            message = value.message
            if value.terminal {
                results = value.results
                report = value.report
                if value.state == "failed" { error = value.message }
                if value.state == "complete", !value.results.isEmpty,
                   value.results.allSatisfy({ $0.output_id == nil }) {
                    try await api.delete(id)
                    activeID = nil; activeAPI = nil; status = nil
                    message = "Analysis complete"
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
            defer { busy = false }
            do { try await poll(api, id: id) }
            catch { self.error = error.localizedDescription }
        }
    }
    func cancel() async {
        guard let id = activeID, let api = activeAPI else { work?.cancel(); return }
        work?.cancel()
        // Wait for the original task before changing state.
        await work?.value
        busy = true
        defer { busy = false }
        do {
            status = try await api.cancel(id)
            try await poll(api, id: id)
        } catch { self.error = error.localizedDescription }
    }
    func finishJob() async {
        guard !busy, let id = activeID, let api = activeAPI else { return }
        do {
            try await api.delete(id)
            activeID = nil; activeAPI = nil
            status = nil
            message = "Ready"
        } catch { self.error = error.localizedDescription }
    }
    func download(_ file: String, name: String) async {
        guard let id = activeID, let api = activeAPI, !busy else { return }
        busy = true
        defer { busy = false }
        do { exports[file] = try await api.download(job: id, file: file, name: name) }
        catch { self.error = error.localizedDescription }
    }
    func play(_ url: URL) {
        do {
            stopPlaying()
            try AVAudioSession.sharedInstance().setCategory(.playback)
            player = try AVAudioPlayer(contentsOf: url)
            player?.prepareToPlay()
            playing = player?.play() ?? false
        } catch { self.error = error.localizedDescription }
    }
    func compare(_ side: String) {
        guard let result = selectedResult,
              let track = tracks.first(where: { $0.id == selected }),
              let id = result.output_id, let output = exports[id],
              let originalLU = result.source?.lufs_integrated, let masteredLU = result.delivered?.lufs_integrated,
              originalLU.isFinite, masteredLU.isFinite else { return }
        let position = player?.currentTime ?? 0
        let quietest = min(originalLU, masteredLU)
        let level = side == "Original" ? originalLU : masteredLU
        play(side == "Original" ? track.url : output)
        if let player {
            player.volume = Float(pow(10.0, (quietest - level) / 20.0))
            player.currentTime = min(position, player.duration)
        }
        previewSide = side
    }
    func stopPlaying() { player?.stop(); player = nil; playing = false }
}

struct WorkspaceView: View {
    @StateObject private var model = Workspace()
    @State private var importer = false
    @State private var referenceImport = false
    @State private var tab = 0
    @State private var clearJob = false
    @State private var settingsShown = false
    @State private var showIntroduction = false
    @AppStorage("hasSeenIntroduction") private var seenIntroduction = false
    @State private var healthTab = false
    @State private var clearFiles = false
    private let presets: [(String, Double)] = [("Streaming", -14), ("CD", -9), ("Vinyl", -12), ("Loud", -6)]

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if model.tracks.isEmpty { emptyState } else { hero; trackList; analysisCard }
                        jobCard
                    }.padding(16)
                }
                .background(StudioGrid())
                .navigationTitle(model.tracks.isEmpty ? "" : "AudioMaster")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { settingsShown = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Settings")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { referenceImport = false; importer = true } label: { Image(systemName: "plus") }
                            .disabled(model.locked)
                            .accessibilityLabel("Import songs")
                    }
                }
            }
            .tabItem { Label("Workspace", systemImage: "waveform") }.tag(0)
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        masteringControls
                        jobCard
                    }.padding(16)
                }
                .background(canvasColor)
                .navigationTitle("Master")
            }
            .tabItem { Label("Master", systemImage: "slider.horizontal.3") }.tag(1)
            NavigationStack { DeviceSetupView(model: model, health: $healthTab) }
            .tabItem { Label("Mac", systemImage: "desktopcomputer") }.tag(2)
        }
        .task { await model.reconnect(); if !seenIntroduction { showIntroduction = true } }
        .sheet(isPresented: $settingsShown) {
            NavigationStack {
                settings.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { settingsShown = false } } }
            }
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: $showIntroduction) {
            IntroductionView {
                seenIntroduction = true
                showIntroduction = false
            }
        }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.audio], allowsMultipleSelection: !referenceImport) { result in
            switch result {
            case .success(let urls): model.importFiles(urls, asReference: referenceImport)
            case .failure(let error): model.error = error.localizedDescription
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

    private var hero: some View {
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Text("Precision mastering").font(.headline)
                Label(model.connected ? "Mac connected" : "Pair your Mac", systemImage: model.connected ? "checkmark.circle.fill" : "desktopcomputer")
                    .foregroundStyle(model.connected ? Color.green : Color.secondary).font(.caption)
            }
            Spacer()
            Button { tab = 2 } label: { Image(systemName: "desktopcomputer").font(.title2).padding(10) }
                .accessibilityLabel("Mac connection")
                .glassEffect(.regular.interactive())
        }
        .padding(16).background(panel, in: RoundedRectangle(cornerRadius: 22))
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
            Button { referenceImport = false; importer = true } label: {
                Label("Import Audio Files", systemImage: "plus").font(.headline).frame(maxWidth: .infinity).padding(15)
            }.buttonStyle(.borderedProminent).tint(cyan).foregroundStyle(.black)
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
                Button { referenceImport = false; importer = true } label: { Label("Add Files", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).disabled(model.locked)
                Button { referenceImport = true; importer = true } label: { Label("Reference", systemImage: "waveform.badge.magnifyingglass") }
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
                Button { model.start(analyze: true) } label: { Label("Analyze All", systemImage: "chart.bar.xaxis") }
                    .buttonStyle(.borderedProminent).disabled(model.locked || !model.connected)
                Button { tab = 1 } label: { Label("Master All", systemImage: "waveform.path") }
                    .buttonStyle(.borderedProminent).tint(.green)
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
                            .font(.caption2.monospacedDigit()).foregroundStyle(cyan)
                    } else { Text("PENDING").font(.caption2).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
            }.padding(12).frame(width: 220, alignment: .leading)
                .background(panel, in: RoundedRectangle(cornerRadius: 13))
                .overlay { RoundedRectangle(cornerRadius: 13).stroke(selected ? cyan : cyan.opacity(0.1), lineWidth: selected ? 1.5 : 1) }
        }.buttonStyle(.plain)
        .contextMenu {
            Button("Play original", systemImage: "play") { model.play(track.url) }
            Button("Remove", systemImage: "trash", role: .destructive) { model.deleteTracks(at: IndexSet(integer: index)) }.disabled(model.locked)
        }
    }

    private var analysisCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Track analysis").font(.headline)
                Spacer()
                if let track = model.tracks.first(where: { $0.id == model.selected }) {
                    Button { model.play(track.url) } label: { Image(systemName: "play.circle") }.accessibilityLabel("Play original")
                    Button { model.stopPlaying() } label: { Image(systemName: "stop.circle") }.accessibilityLabel("Stop playback")
                }
            }
            if let track = model.tracks.first(where: { $0.id == model.selected }) {
                WaveformOverview(url: track.url)
            }
            if let result = model.selectedResult, let source = result.source {
                Text(result.name).font(.caption).foregroundStyle(.secondary)
                loudnessMeters(source)
                spectrum(source)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 10)], spacing: 10) {
                    metricCard("LUFS Integrated", source.lufs_integrated, result.delivered?.lufs_integrated, "")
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
                if let outputID = result.output_id, model.exports[outputID] != nil {
                    Text("Level-matched A/B").font(.headline)
                    Text("Compare source and delivered master at the same position, with the louder file attenuated.").font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Original") { model.compare("Original") }.buttonStyle(.bordered)
                        Button("Mastered") { model.compare("Mastered") }.buttonStyle(.bordered)
                    }
                    Text(model.previewSide).font(.caption).foregroundStyle(cyan)
                }
                Text("\(source.metadata.format) · \(source.metadata.sample_rate) Hz · \(source.metadata.channels) ch").font(.caption).foregroundStyle(.secondary)
                if let target = result.assigned_target_lufs { Text("Assigned target: \(metric(target, " LUFS"))").font(.caption).foregroundStyle(violet) }
                ForEach(result.warnings, id: \.self) { warning in Label(warning.message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
            } else {
                Text("Run Analyze All to see loudness, dynamics and frequency balance.").font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 22))
    }
    private func metric(_ value: Double?, _ suffix: String) -> String {
        guard let value, value.isFinite else { return "—" }
        return String(format: "%.1f", value) + suffix
    }
    private func metricCard(_ label: String, _ before: Double?, _ after: Double?, _ suffix: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Text(metric(before, suffix)).font(.subheadline.monospacedDigit()).foregroundStyle(cyan)
            if let after { Text("→ " + metric(after, suffix)).font(.caption.monospacedDigit()).foregroundStyle(.green) }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(canvasColor.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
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
            Text(label).font(.caption2).frame(width: 85, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(canvasColor)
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
                    let db = analysis.frequency_bands[key] ?? nil
                    VStack(spacing: 4) {
                        Text(metric(db, "")).font(.system(size: 9).monospacedDigit()).lineLimit(1)
                        RoundedRectangle(cornerRadius: 4).fill(spectrumColor(key))
                            .frame(height: CGFloat(max(3, min(70, ((db ?? -60) + 60) / 60 * 70))))
                        Text(key.replacingOccurrences(of: "_", with: " ")).font(.system(size: 8)).lineLimit(1).minimumScaleFactor(0.5)
                    }.frame(maxWidth: .infinity)
                }
            }
        }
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
        let fill = model.target == target ? cyan.opacity(0.17) : canvasColor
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

    private var masteringControls: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Master \(model.tracks.count) tracks").font(.title2.bold())
            VStack(alignment: .leading, spacing: 12) {
                Text("Preset & loudness").font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105))]) {
                    ForEach(presets.indices, id: \.self) { index in
                        presetButton(name: presets[index].0, target: presets[index].1)
                    }
                }
                HStack { Text("Target LUFS"); Spacer(); Text(metric(model.target, "")).font(.title3.monospacedDigit()).foregroundStyle(cyan) }
                Slider(value: $model.target, in: -24 ... -5, step: 0.5)
            }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 22))
            if model.tracks.count > 1 {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Album continuity", isOn: $model.albumMode)
                    Text("Preserve intentional relative loudness differences.").font(.caption).foregroundStyle(.secondary)
                    if model.albumMode {
                        HStack { Text("Max relative offset"); Spacer(); Text(String(format: "%.2f LU", model.maxOffset)).monospacedDigit() }
                        Slider(value: $model.maxOffset, in: 0...3, step: 0.25)
                        ForEach($model.tracks) { $track in
                            VStack(alignment: .leading) {
                                HStack { Text(track.name).lineLimit(1); Spacer(); Text(String(format: "%+.2f LU", track.offset)).monospacedDigit() }.font(.caption)
                                Slider(value: $track.offset, in: -3...3, step: 0.25)
                            }
                        }
                    }
                }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 22))
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("Backend").font(.headline)
                Picker("Backend", selection: $model.backend) {
                    Text("Auto").tag("auto"); Text("Native").tag("native"); Text("Matchering").tag("matchering"); Text("AI advisor").tag("ai"); Text("Local ML").tag("local-ml")
                }.pickerStyle(.menu)
                if model.backend == "ai" {
                    Picker("AI provider", selection: $model.provider) {
                        Text("Ollama").tag("ollama"); Text("LM Studio").tag("lmstudio"); Text("KeyhanStudio").tag("keyhanstudio"); Text("OpenAI").tag("openai"); Text("Anthropic").tag("anthropic")
                    }
                    Text("Models and API keys are configured on the Mac.").font(.caption).foregroundStyle(.secondary)
                }
                Button { referenceImport = true; importer = true } label: {
                    Label(model.reference?.name ?? "Choose reference track", systemImage: "music.note.list").lineLimit(1)
                }.buttonStyle(.bordered)
                if model.reference != nil {
                    Button("Remove reference", role: .destructive) { model.reference = nil }.font(.caption)
                }
                if model.backend == "matchering" && model.reference == nil {
                    Text("A reference is required for Matchering.").foregroundStyle(.orange).font(.caption)
                }
            }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 22))
            VStack(alignment: .leading, spacing: 12) {
                Text("Delivery").font(.headline)
                Picker("Format", selection: $model.format) {
                    Text("WAV").tag("wav"); Text("AIFF").tag("aiff"); Text("FLAC").tag("flac"); Text("MP3").tag("mp3"); Text("AAC / M4A").tag("aac")
                }
                Picker("Bit depth", selection: $model.depth) { Text("16-bit").tag(16); Text("24-bit").tag(24); Text("32-bit").tag(32) }
                Text("Limiter and encoded-file verification remain enabled.").font(.caption).foregroundStyle(.secondary)
            }.padding(16).background(panel, in: RoundedRectangle(cornerRadius: 22))
            Button { model.start(analyze: false) } label: {
                Label("Start Mastering", systemImage: "waveform.path").font(.headline).frame(maxWidth: .infinity).padding(12)
            }.buttonStyle(.borderless).glassEffect(.regular.tint(cyan.opacity(0.25)).interactive(), in: Capsule())
                .disabled(!model.connected || model.tracks.isEmpty || (model.backend == "matchering" && model.reference == nil))
        }.disabled(model.locked)
    }

    private var jobCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.locked || !model.message.isEmpty {
                HStack {
                    if model.busy { ProgressView().tint(cyan) }
                    Text(model.message.isEmpty ? "Working…" : model.message).font(.subheadline)
                    Spacer()
                    if model.locked, model.status?.terminal != true {
                        Button("Cancel", role: .destructive) { Task { await model.cancel() } }.font(.caption)
                    }
                }
                if model.busy, let status = model.status, status.state == "uploading", status.expected > 0 {
                    ProgressView(value: Double(status.uploaded), total: Double(status.expected)).tint(cyan)
                }
                if !model.busy && model.status?.terminal != true && model.locked {
                    Button("Resume status") { model.resume() }
                }
                if let report = model.report {
                    Text("Album verification").font(.headline)
                    Text("Delivered spread: \(metric(report.delivered_loudness_spread_lu, " LU"))").font(.subheadline).foregroundStyle(cyan)
                    ForEach(report.tracks, id: \.order) { track in
                        HStack {
                            Text("Track \(track.order)").font(.caption)
                            Spacer()
                            Text("\(metric(track.assigned_target_lufs, "")) → \(metric(track.delivered_lufs, " LUFS"))").font(.caption.monospacedDigit())
                        }
                    }
                    if model.status != nil || model.exports["report"] != nil { outputRow(id: "report", name: "audiomaster-album-report.json") }
                }
                ForEach(model.results) { result in
                    if let id = result.output_id, let name = result.output_name, model.status != nil || model.exports[id] != nil { outputRow(id: id, name: name) }
                }
                if model.status?.terminal == true {
                    Button("Finish / clear Mac job") { clearJob = true }
                        .font(.caption).disabled(model.busy)
                    Text("Download outputs before clearing the Mac job.").font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Text("Mac processes audio; the phone controls and verifies delivery.").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(panel, in: RoundedRectangle(cornerRadius: 22))
    }

    @ViewBuilder private func outputRow(id: String, name: String) -> some View {
        HStack {
            Text(name).font(.caption).lineLimit(2)
            Spacer()
            if let url = model.exports[id] {
                if id != "report" {
                    Button { model.play(url) } label: { Image(systemName: "play.circle") }.accessibilityLabel("Play mastered audio")
                }
                ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }.accessibilityLabel("Save or share")
            } else {
                Button { Task { await model.download(id, name: name) } } label: { Image(systemName: "arrow.down.circle") }
                    .disabled(model.busy).accessibilityLabel("Download")
            }
        }
    }

    private var settings: some View {
        SettingsScreen(model: model, openPair: { healthTab = false; settingsShown = false; tab = 2 },
                       openHealth: { healthTab = true; settingsShown = false; tab = 2 },
                       replay: { settingsShown = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showIntroduction = true } })
    }

}


/// A sampled overview of the actual local source audio, not a fabricated waveform.
struct WaveformOverview: View {
    let url: URL
    @State private var values: [Float] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !values.isEmpty {
                Canvas { context, size in
                    let spacing = size.width / CGFloat(values.count)
                    var path = Path()
                    for (index, value) in values.enumerated() {
                        let height = max(1, CGFloat(value) * size.height)
                        let x = CGFloat(index) * spacing
                        path.move(to: CGPoint(x: x, y: (size.height - height) / 2))
                        path.addLine(to: CGPoint(x: x, y: (size.height + height) / 2))
                    }
                    context.stroke(path, with: .color(cyan), lineWidth: 0.9)
                    var center = Path()
                    center.move(to: CGPoint(x: 0, y: size.height / 2))
                    center.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                    context.stroke(center, with: .color(cyan.opacity(0.15)))
                }.frame(height: 144).background(canvasColor)
                Text("Sampled source waveform").font(.caption2).foregroundStyle(.secondary)
            }
        }.task(id: url) {
            values = []
            let input = url
            let samples = await Task.detached(priority: .utility) { Self.sample(input) }.value
            if !Task.isCancelled { values = samples }
        }
    }
    nonisolated private static func sample(_ url: URL) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false),
              file.length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024) else { return [] }
        var peaks: [Float] = []
        for i in 0..<360 {
            let position = AVAudioFramePosition(Double(file.length - 1) * Double(i) / 360.0)
            file.framePosition = position
            let frames = AVAudioFrameCount(min(1024, file.length - position))
            guard frames > 0, (try? file.read(into: buffer, frameCount: frames)) != nil,
                  let data = buffer.floatChannelData else { return [] }
            var peak: Float = 0
            for channel in 0..<Int(buffer.format.channelCount) {
                for frame in 0..<Int(buffer.frameLength) {
                    let value = abs(data[channel][frame])
                    if value.isFinite { peak = max(peak, value) }
                }
            }
            peaks.append(min(1, peak))
        }
        return peaks
    }
}


private struct StudioGrid: View {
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
        }.background(canvasColor).ignoresSafeArea()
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
                                    Text(mac.address).font(.caption2).foregroundStyle(.secondary)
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
                Text("Report contains app, connection and engine status; no token, private file paths or audio.").font(.caption).foregroundStyle(.secondary)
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
            }.disabled(model.locked)
            Section("AI & LM Studio") {
                Picker("Default AI provider", selection: $model.provider) {
                    Text("Ollama").tag("ollama"); Text("LM Studio").tag("lmstudio"); Text("KeyhanStudio").tag("keyhanstudio")
                    Text("OpenAI").tag("openai"); Text("Anthropic").tag("anthropic")
                }.disabled(model.locked)
                Button("Save AI default") { model.saveDefaults(); placeholder = "Defaults saved." }.disabled(model.locked)
                Text("Model selection, provider URLs and API keys are configured in the Mac’s AudioMaster settings. No API keys are transferred to iPhone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Mac · Hardware") {
                Button(action: openPair) { Label("Pairing & Connection", systemImage: "link") }
                Button(action: openHealth) { Label("Connection Health", systemImage: "stethoscope") }
                Text("The Mac manages GPU availability, FFmpeg and Matchering / Local ML Python paths. Check readiness in Connection Health.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Privacy & data") {
                Label("No usage statistics collected", systemImage: "hand.raised.fill").foregroundStyle(.green)
                NavigationLink("Privacy details") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            Text("Private by design").font(.title.bold())
                            Text("AudioMaster Remote does not collect analytics or transmit diagnostics automatically. Audio is sent to the paired Mac for processing. External AI providers operate under their own policies when selected.")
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
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.2.0")
                LabeledContent("Build", value: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "2")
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
                Text("AUDIO MASTER / REMOTE").font(.caption2.weight(.semibold)).tracking(3).foregroundStyle(.secondary)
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
