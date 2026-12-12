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
    @Published var backend = "auto"
    @Published var provider = "ollama"
    @Published var format = "wav"
    @Published var depth = 24
    @Published var target = -14.0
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
    private var player: AVAudioPlayer?
    private var activeID: String?
    private var activeAPI: RemoteAPI?
    private var work: Task<Void, Never>?

    func connection() throws -> RemoteAPI { try RemoteAPI(address: address, token: token) }
    func connect() async {
        do {
            let api = try connection()
            let health = try await api.health()
            guard health.api == 1 else { throw RemoteError(message: "Unsupported Mac server API version") }
            try PairingKey.write(token.trimmingCharacters(in: .whitespacesAndNewlines))
            UserDefaults.standard.set(address, forKey: "remoteAddress")
            connected = true
            message = "Connected to Mac"
        } catch { connected = false; self.error = error.localizedDescription }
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
    func stopPlaying() { player?.stop(); player = nil; playing = false }
}

struct WorkspaceView: View {
    @StateObject private var model = Workspace()
    @State private var importer = false
    @State private var referenceImport = false
    @State private var tab = 0
    @State private var clearJob = false
    private let presets: [(String, Double)] = [("Streaming", -14), ("CD", -9), ("Vinyl", -12), ("Loud", -6)]

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        hero
                        if model.tracks.isEmpty { emptyState } else { trackList; analysisCard }
                        jobCard
                    }.padding(16)
                }
                .background(canvasColor)
                .navigationTitle("AudioMaster")
                .toolbar {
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
            NavigationStack { settings }
            .tabItem { Label("Mac", systemImage: "desktopcomputer") }.tag(2)
        }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.audio], allowsMultipleSelection: !referenceImport) { result in
            switch result {
            case .success(let urls): model.importFiles(urls, asReference: referenceImport)
            case .failure(let error): model.error = error.localizedDescription
            }
        }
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

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform").font(.system(size: 50, weight: .light)).foregroundStyle(cyan)
            Text("Import Audio Files").font(.title2.bold())
            Text("Analyze, reference-match and master songs on your Mac.").font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { referenceImport = false; importer = true } label: {
                Label("Import audio", systemImage: "plus").font(.headline).padding(.horizontal, 18).padding(.vertical, 12)
            }.buttonStyle(.borderless).glassEffect(.regular.tint(cyan.opacity(0.25)).interactive(), in: Capsule())
        }.frame(maxWidth: .infinity).padding(35).background(panel, in: RoundedRectangle(cornerRadius: 28))
    }

    private var trackList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tracks").font(.headline)
                Spacer()
                Text("\(model.tracks.count) songs").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(model.tracks.enumerated()), id: \.element.id) { i, track in
                Button { model.selected = track.id } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform").foregroundStyle(cyan).frame(width: 36)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.name).font(.subheadline.weight(.medium)).lineLimit(1)
                            if let result = model.results.first(where: { $0.index == i }) {
                                Text(metric(result.delivered?.lufs_integrated ?? result.source?.lufs_integrated, " LUFS")).font(.caption.monospacedDigit()).foregroundStyle(cyan)
                            } else { Text("Ready").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if model.selected == track.id { Image(systemName: "checkmark.circle.fill").foregroundStyle(cyan) }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(model.selected == track.id ? cyan.opacity(0.13) : panel, in: RoundedRectangle(cornerRadius: 16))
                }.buttonStyle(.plain)
                .contextMenu {
                    Button("Play original", systemImage: "play") { model.play(track.url) }
                    Button("Remove", systemImage: "trash", role: .destructive) { model.deleteTracks(at: IndexSet(integer: i)) }
                        .disabled(model.locked)
                }
            }
            HStack {
                Button { model.start(analyze: true) } label: { Label("Analyze All", systemImage: "chart.bar.xaxis") }
                    .buttonStyle(.bordered).disabled(model.locked)
                Spacer()
                Button { tab = 1 } label: { Label("Master", systemImage: "waveform.path") }
                    .buttonStyle(.borderedProminent)
            }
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
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 10)], spacing: 10) {
                    metricCard("LUFS Integrated", source.lufs_integrated, result.delivered?.lufs_integrated, "")
                    metricCard("True peak", source.true_peak_db, result.delivered?.true_peak_db, " dBTP")
                    metricCard("LUFS short-term", source.lufs_short_term_max, result.delivered?.lufs_short_term_max, "")
                    metricCard("RMS", source.rms_db, result.delivered?.rms_db, " dB")
                    metricCard("Dynamic range", source.dynamic_range_db, result.delivered?.dynamic_range_db, " dB")
                    metricCard("LRA", source.loudness_range_lu, result.delivered?.loudness_range_lu, " LU")
                    metricCard("PLR", source.peak_to_loudness_ratio, result.delivered?.peak_to_loudness_ratio, " dB")
                    metricCard("Stereo width", source.stereo_width.map { $0 * 100 }, result.delivered?.stereo_width.map { $0 * 100 }, "%")
                }
                spectrum(source)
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
    private func spectrum(_ analysis: Analysis) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Frequency balance").font(.caption.weight(.medium))
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(["sub_bass", "bass", "low_mid", "mid", "upper_mid", "presence", "brilliance"], id: \.self) { key in
                    let db = analysis.frequency_bands[key] ?? nil
                    VStack(spacing: 4) {
                        Text(metric(db, "")).font(.system(size: 9).monospacedDigit()).lineLimit(1)
                        RoundedRectangle(cornerRadius: 4).fill(LinearGradient(colors: [cyan, violet], startPoint: .top, endPoint: .bottom))
                            .frame(height: CGFloat(max(3, min(70, ((db ?? -60) + 60) / 60 * 70))))
                        Text(key.replacingOccurrences(of: "_", with: " ")).font(.system(size: 8)).lineLimit(1).minimumScaleFactor(0.5)
                    }.frame(maxWidth: .infinity)
                }
            }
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
                .disabled(model.tracks.isEmpty || (model.backend == "matchering" && model.reference == nil))
        }.disabled(model.locked)
    }

    private var jobCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.locked || !model.message.isEmpty {
                HStack {
                    if model.busy { ProgressView() }
                    Text(model.message.isEmpty ? "Working…" : model.message).font(.subheadline)
                    Spacer()
                    if model.locked, model.status?.terminal != true {
                        Button("Cancel", role: .destructive) { Task { await model.cancel() } }.font(.caption)
                    }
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
        Form {
            Section("Mac server") {
                TextField("http://your-mac.local:8765", text: $model.address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Pairing token", text: $model.token).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button { Task { await model.connect() } } label: { Label("Connect / verify", systemImage: "link") }.disabled(model.locked)
                if model.connected { Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            }.disabled(model.locked)
            Section("Privacy") {
                Text("Use a trusted home network or private VPN. HTTP on a LAN is not encrypted. Use trusted HTTPS for remote access. Never expose the Mac port to the public internet.")
                Text("Audio is sent to the paired Mac. API keys and Python dependencies remain on that Mac.")
            }.font(.footnote)
            Section("AudioMaster Remote") {
                Text("Based on AudioMaster by KEYHAN-A. Independent fork by cashfoundme. GPL-3.0-or-later.")
            }
        }.scrollContentBackground(.hidden).background(canvasColor).navigationTitle("Mac connection")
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
                    for (index, value) in values.enumerated() {
                        let height = max(1, CGFloat(value) * size.height)
                        let rect = CGRect(x: CGFloat(index) * spacing, y: (size.height - height) / 2,
                                          width: max(1, spacing * 0.7), height: height)
                        context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(cyan))
                    }
                }.frame(height: 66)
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
        for i in 0..<96 {
            let position = AVAudioFramePosition(Double(file.length - 1) * Double(i) / 96.0)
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
