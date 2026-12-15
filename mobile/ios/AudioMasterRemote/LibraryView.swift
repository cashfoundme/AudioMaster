import SwiftUI
import PhotosUI
import AVFoundation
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
    let notes: String?
    var isOriginal: Bool { kind == "original" }
    var statusLabel: String {
        switch status {
        case "mastered": return "Matched master"
        case "unmastered": return "Unmastered"
        case "review": return "Review match"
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
    var cover: String? = nil
    var original: String? = nil
    var master: String? = nil
    var notes: String? = nil
    var imports: [ReleaseImport]? = nil
}

private let libraryAccent = Color(red: 0.22, green: 0.74, blue: 0.89)
private let librarySurface = Color(red: 0.075, green: 0.10, blue: 0.17)
private let libraryBackground = Color(red: 0.025, green: 0.04, blue: 0.08)

@MainActor
private final class LibraryModel: ObservableObject {
    @Published var snapshot: LibrarySnapshot?
    @Published var online = false
    @Published var editing = false
    @Published var error: String?
    @Published var current: LibraryTrack?
    @Published var currentMaster = false
    @Published var playing = false
    @Published var loading = false
    @Published var position = 0.0
    @Published var length = 0.0
    @Published var waveform: WaveformEnvelope?
    private var waveformTask: Task<Void, Never>?
    var player: AVAudioPlayer?
    private var audioURL: URL?
    private var playbackTask: Task<Void, Never>?
    private var key = ""
    private var generation = UUID()
    @Published private(set) var queue: [LibraryTrack] = []
    @Published var repeatOne = false
    func enqueue(_ track: LibraryTrack, next: Bool) {
        queue.removeAll { $0.id == track.id && $0.id != current?.id }
        guard track.id != current?.id else { return }
        if next, let index = queue.firstIndex(where: { $0.id == current?.id }) {
            queue.insert(track, at: index + 1)
        } else { queue.append(track) }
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
        key = next
        snapshot = cacheURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(LibrarySnapshot.self, from: $0) }
    }

    func apply(_ value: LibrarySnapshot) {
        // A slower refresh must not overwrite a newer release edit.
        if let previous = snapshot, value.enabled, previous.enabled, value.revision < previous.revision { return }
        snapshot = value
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
            if refresh { self.error = error.localizedDescription }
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

    func play(_ track: LibraryTrack, master: Bool, api: RemoteAPI, queue tracks: [LibraryTrack]? = nil, resume: Double = 0) {
        if let tracks { queue = tracks }
        playbackTask?.cancel()
        waveformTask?.cancel(); waveform = nil
        let request = UUID()
        playbackID = request
        player?.stop()
        player = nil
        cleanupAudio()
        current = track
        currentMaster = master
        playing = false
        position = 0
        length = 0
        loading = true
        let id = master ? track.master_id : track.id
        let name = master ? track.master_name : track.name
        guard let id, let name else { loading = false; return }
        playbackTask = Task {
            do {
                let url = try await api.libraryAudio(id, name: name)
                guard !Task.isCancelled, playbackID == request else {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    return
                }
                audioURL = url
                try AVAudioSession.sharedInstance().setCategory(.playback)
                try AVAudioSession.sharedInstance().setActive(true)
                let next = try AVAudioPlayer(contentsOf: url)
                next.prepareToPlay()
                player = next
                length = next.duration
                next.currentTime = min(max(0, resume), max(0, next.duration - 0.1))
                position = next.currentTime
                playing = next.play()
                loading = false
                waveformTask = Task {
                    let reader = Task.detached(priority: .utility) { try WaveformEnvelope.read(url, count: 120) }
                    let envelope = await withTaskCancellationHandler(operation: { try? await reader.value }, onCancel: { reader.cancel() })
                    guard !Task.isCancelled, playbackID == request else { return }
                    waveform = envelope
                }
            } catch {
                guard !Task.isCancelled, playbackID == request else { return }
                loading = false
                cleanupAudio()
                self.error = error.localizedDescription
            }
        }
    }
    private var playbackID = UUID()
    private func cleanupAudio() {
        if let audioURL { try? FileManager.default.removeItem(at: audioURL.deletingLastPathComponent()) }
        audioURL = nil
    }
    func stop() {
        playbackID = UUID()
        playbackTask?.cancel()
        waveformTask?.cancel(); waveform = nil
        player?.stop()
        player = nil
        cleanupAudio()
        current = nil
        loading = false
        playing = false
        position = 0
        length = 0
        queue = []
    }
    func toggle() {
        guard let player else { return }
        if player.isPlaying { player.pause(); playing = false }
        else { if player.currentTime >= player.duration - 0.05 { player.currentTime = 0 }; playing = player.play() }
    }
    func seek(_ value: Double) {
        player?.currentTime = value
        position = value
    }
    func tick(api: RemoteAPI?) {
        guard let player else { return }
        position = player.currentTime
        let finished = playing && !player.isPlaying
        playing = player.isPlaying
        if finished, repeatOne { player.currentTime = 0; playing = player.play() }
        else if finished, let api { step(1, api: api) }
    }
    func step(_ delta: Int, api: RemoteAPI) {
        guard let current, let i = queue.firstIndex(where: { $0.id == current.id }), queue.indices.contains(i + delta) else { return }
        let track = queue[i + delta]
        play(track, master: currentMaster && track.master_id != nil, api: api)
    }
}

struct LibraryView: View {
    @ObservedObject var workspace: Workspace
    let active: Bool
    let sendToWorkspace: (URL) -> Void
    @StateObject private var model = LibraryModel()
    @State private var path: [String] = []
    @State private var query = ""
    @State private var filter = "all"
    @State private var creation: String?
    @State private var parent: String?
    @State private var title = ""
    @State private var addTo: LibraryRelease?
    @State private var matchTrack: LibraryTrack?
    @State private var expandedPlayer = false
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
    @State private var fileImport = false
    @State private var coverRelease: String?
    @State private var shareAudio: URL?
    @State private var showQueue = false
    @State private var matchSearch = ""
    @State private var edgeStartCount: Int?
    private let clock = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private var api: RemoteAPI? { try? RemoteAPI(address: workspace.address, token: workspace.token) }
    private var canEdit: Bool { model.online && !model.editing && model.snapshot?.enabled == true }
    private var tracks: [LibraryTrack] { model.snapshot?.tracks ?? [] }
    private var releases: [LibraryRelease] { model.snapshot?.releases ?? [] }
    private var originals: [LibraryTrack] { tracks.filter(\.isOriginal) }
    private var masteredCount: Int { originals.filter { $0.status == "mastered" }.count }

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
        .safeAreaInset(edge: .bottom, spacing: 0) { if model.current != nil { miniPlayer } }
        .background(libraryBackground)
        .tint(libraryAccent)
        .task(id: "\(active)-\(workspace.address)-\(workspace.token)") {
            model.connect(workspace.token)
            guard active, let api else { return }
            while !Task.isCancelled {
                await model.fetch(api)
                let waiting = model.snapshot?.enabled == true && (model.snapshot?.scanning == true || model.snapshot?.scanned_at == nil)
                try? await Task.sleep(for: .seconds(waiting ? 3 : 30))
            }
        }
        .onChange(of: active) { _, isActive in
            if !isActive { model.stop(); importTask?.cancel() }
        }
        .onChange(of: workspace.token) { _, token in
            model.connect(token)
            path = []
        }
        .onReceive(clock) { _ in if active { model.tick(api: api) } }
        .sheet(isPresented: $expandedPlayer) { fullPlayer.presentationDragIndicator(.visible) }
        .sheet(item: $addTo) { release in
            TrackChooser(tracks: tracks, initial: release.track_ids) { ids in
                guard let api, let revision = model.snapshot?.revision else { return false }
                return await model.edit(api, LibraryEdit(revision: revision, action: "tracks", id: release.id, track_ids: ids))
            }
        }
        .sheet(item: $matchTrack) { track in matchPicker(track).onDisappear { matchSearch = "" } }
        .sheet(item: $detailTrack) { track in trackDetails(track) }
        .sheet(item: $assignTrack) { track in
            NavigationStack {
                List(releases.filter { !$0.folder }) { release in
                    Button(release.title) {
                        guard let api, let revision = model.snapshot?.revision else { return }
                        Task {
                            let ids = release.track_ids.contains(track.id) ? release.track_ids : release.track_ids + [track.id]
                            if await model.edit(api, LibraryEdit(revision: revision, action: "tracks", id: release.id, track_ids: ids)) { assignTrack = nil }
                        }
                    }.disabled(!canEdit)
                }.navigationTitle("Add to release")
            }
        }
        .sheet(item: $trackEditor) { track in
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
        .fileImporter(isPresented: $fileImport, allowedContentTypes: coverRelease == nil ? [.json] : [.image]) { result in
            let release = coverRelease
            coverRelease = nil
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
        .alert(creation == "rename" ? "Rename collection" : "New \(creation ?? "collection")", isPresented: Binding(
            get: { creation != nil }, set: { if !$0 { creation = nil } })) {
            TextField("Name", text: $title)
            Button("Save") { createOrRename() }
            Button("Cancel", role: .cancel) { creation = nil }
        }
        .alert("Library", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .sheet(isPresented: Binding(get: { shareAudio != nil }, set: { if !$0 { clearShare() } })) {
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

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                syncStatus
                if model.snapshot?.enabled == true {
                    summary
                    NavigationLink(value: "tracks") {
                        HStack {
                            Label("All tracks", systemImage: "music.note.list").font(.headline)
                            Spacer()
                            Text("\(tracks.filter { $0.status != "counterpart" }.count)").foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption)
                        }.padding(16).background(librarySurface, in: RoundedRectangle(cornerRadius: 18))
                    }.buttonStyle(.plain)
                    HStack {
                        Text("Collections").font(.title2.bold())
                        Spacer()
                        createMenu(in: nil)
                    }
                    collectionGrid(releases.filter { $0.parent == nil })
                    Button("Import release tracklists", systemImage: "list.bullet.rectangle") { coverRelease = nil; fileImport = true }.disabled(!canEdit)
                } else {
                    ContentUnavailableView("Set up your music library", systemImage: "rectangle.stack",
                        description: Text("On your Mac, open Configure-Library.command, select your original and mastered folders, then restart AudioMaster."))
                }
            }.padding(18)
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
                countTile("Unmastered", originals.filter { $0.status == "unmastered" }.count, color: .orange)
            }
            ProgressView(value: Double(masteredCount), total: Double(max(1, originals.count))).tint(libraryAccent)
            Text("\(originals.filter { $0.status == "review" }.count) to review · \(originals.filter { !$0.available }.count) unavailable").font(.caption).foregroundStyle(.secondary)
        }.padding(16).background(librarySurface, in: RoundedRectangle(cornerRadius: 22))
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
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 14)], alignment: .leading, spacing: 20) {
            ForEach(items) { release in
                NavigationLink(value: release.id) {
                    VStack(alignment: .leading, spacing: 8) {
                        artwork(release)
                        Text(release.title).font(.headline).lineLimit(2)
                        Text(release.folder ? "\(releases.filter { $0.parent == release.id }.count) collections" : "\(release.kind.uppercased()) · \(release.track_ids.count) tracks")
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain)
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
                HStack { Text("Collections").font(.title2.bold()); Spacer(); createMenu(in: release.id) }
                collectionGrid(releases.filter { $0.parent == release.id })
                if !releases.contains(where: { $0.parent == release.id }) { Text("Add an album, EP, single or nested folder.").foregroundStyle(.secondary) }
            }.padding(18)
        }.background(libraryBackground).navigationTitle(release.title)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { renameButton(release) } }
    }

    private func renameButton(_ release: LibraryRelease) -> some View {
        Menu {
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
                    artwork(release).frame(maxWidth: 300).frame(maxWidth: .infinity)
                    Button { focusedRelease = release.id; title = release.title; creation = "rename" } label: {
                        HStack { Text(release.title).font(.largeTitle.bold()); Image(systemName: "pencil").font(.title3).foregroundStyle(libraryAccent) }
                    }.buttonStyle(.plain).disabled(!canEdit)
                    Text("\(release.kind.uppercased()) · \(ordered.count) tracks · \(durationText(ordered.compactMap(\.duration).reduce(0, +)))").foregroundStyle(.secondary)
                    HStack {
                        Button { if let first = ordered.first(where: \.available) { play(first, master: false, queue: ordered.filter(\.available)) } } label: { Label("Play", systemImage: "play.fill") }
                            .buttonStyle(.borderedProminent).disabled(!model.online || !ordered.contains(where: \.available))
                        Button { addTo = release } label: { Label("Add tracks", systemImage: "plus") }.buttonStyle(.bordered).disabled(!canEdit)
                    }
                    HStack {
                        LibraryCoverPicker { item in await updateCover(item, release: release.id) }.disabled(!canEdit)
                        Spacer()
                        Button("Files", systemImage: "folder") { coverRelease = release.id; fileImport = true }.disabled(!canEdit)
                    }.font(.subheadline)
                    Text("\(ordered.filter { $0.status == "mastered" }.count) matched masters").font(.subheadline).foregroundStyle(.green)
                }.padding(.vertical, 8)
            }.listRowBackground(librarySurface)
            if let unresolved = release.unresolved_titles, !unresolved.isEmpty {
                Section("Needs matching") {
                    ForEach(Array(unresolved.enumerated()), id: \.offset) { _, name in
                        Label(name, systemImage: "questionmark.circle").foregroundStyle(.orange)
                    }
                    Text("No unique local match. Add the correct recording from your library.").font(.subheadline)
                }
            }
            Section("Track order") {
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
        }.scrollContentBackground(.hidden).background(libraryBackground)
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

    private var filtered: [LibraryTrack] {
        tracks.filter { track in
            (filter == "all" ? track.status != "counterpart" : track.status == filter) &&
            (query.isEmpty || [track.title, track.artist, track.name, track.relative].contains(where: { $0.localizedCaseInsensitiveContains(query) }))
        }
    }

    private var catalogue: some View {
        List {
            Picker("Mastering status", selection: $filter) {
                Text("All tracks").tag("all")
                Text("Matched masters").tag("mastered")
                Text("Unmastered").tag("unmastered")
                Text("Review match").tag("review")
                Text("Unassigned masters").tag("unassigned")
                Text("Unavailable").tag("unavailable")
            }.pickerStyle(.menu)
            ForEach(filtered) { track in trackRow(track, number: nil, queue: filtered.filter(\.available)) }
        }.searchable(text: $query, prompt: "Search titles, artists or folders")
            .navigationTitle("All tracks").scrollContentBackground(.hidden).background(libraryBackground)
    }

    private func statusColor(_ status: String) -> Color {
        status == "mastered" ? .green : status == "unmastered" || status == "review" ? .orange : .secondary
    }

    private func trackRow(_ track: LibraryTrack, number: Int?, queue: [LibraryTrack], release: LibraryRelease? = nil) -> some View {
        HStack(spacing: 12) {
            if let number { Text("\(number)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 20) }
            VStack(alignment: .leading, spacing: 6) {
                Button { editTrack(track, notes: false) } label: {
                    Text(track.title).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
                }.buttonStyle(.plain).disabled(!canEdit)
                Button { play(track, master: false, queue: queue) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Circle().fill(statusColor(track.status)).frame(width: 7, height: 7)
                        Text(track.statusLabel).foregroundStyle(statusColor(track.status))
                        if let duration = track.duration { Text(durationText(duration)).foregroundStyle(.secondary) }
                    }.font(.caption)
                    if !track.artist.isEmpty { Text(track.artist).font(.caption).foregroundStyle(.secondary) }
                    if let lufs = track.measurement?["lufs"] {
                        Text(String(format: "Delivered %.1f LUFS", lufs)).font(.caption).foregroundStyle(libraryAccent)
                    }
                    }
                }.buttonStyle(.plain).disabled(!model.online || !track.available)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button {
                if model.current?.id == track.id && model.player != nil { model.toggle() }
                else { play(track, master: false, queue: queue) }
            } label: {
                Image(systemName: model.current?.id == track.id && model.playing ? "pause.circle.fill" : "play.circle")
                    .font(.title2).frame(minWidth: 38, minHeight: 44)
            }.buttonStyle(.plain).foregroundStyle(libraryAccent).disabled(!model.online || !track.available)
            Menu {
                Button("Play " + (track.isOriginal ? "original" : "audio"), systemImage: "play") { play(track, master: false, queue: queue) }.disabled(!model.online || !track.available)
                if track.master_id != nil { Button("Play matched master", systemImage: "waveform") { play(track, master: true, queue: queue) }.disabled(!model.online) }
                Button("Rename track", systemImage: "pencil") { editTrack(track, notes: false) }.disabled(!canEdit)
                Button("Notes", systemImage: "note.text") { editTrack(track, notes: true) }.disabled(!canEdit)
                Button("Track information", systemImage: "info.circle") { detailTrack = track }
                Button("Play next", systemImage: "text.line.first.and.arrowtriangle.forward") { model.enqueue(track, next: true) }.disabled(model.current == nil || !track.available)
                Button("Add to queue", systemImage: "list.bullet") { model.enqueue(track, next: false) }.disabled(model.current == nil || !track.available)
                Button("Add to release", systemImage: "folder.badge.plus") { assignTrack = track }.disabled(!canEdit)
                Button("Export audio", systemImage: "square.and.arrow.up") { exportTrack(track) }.disabled(!model.online || !track.available || downloadInProgress)
                if track.master_id != nil { Button("Export matched master", systemImage: "square.and.arrow.up") { exportTrack(track, master: true) }.disabled(!model.online || downloadInProgress) }
                if let release {
                    Button(role: .destructive) { changeOrder(release, ids: release.track_ids.filter { $0 != track.id }) } label: { Label("Remove from release", systemImage: "minus.circle") }.disabled(!canEdit)
                }
                if track.isOriginal { Button("Review / correct match", systemImage: "link") { matchTrack = track }.disabled(!canEdit) }
                Button("Open in Workspace", systemImage: "waveform.badge.plus") { importTrack(track) }
                    .disabled(!model.online || !track.available || workspace.locked || downloadInProgress)
            } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Actions for " + track.title)
        }.listRowBackground(librarySurface)
    }

    private func matchPicker(_ track: LibraryTrack) -> some View {
        NavigationStack {
            List {
                Text("Choose the corresponding mastered recording. Listen first if you're unsure; alternate versions can share a title.").font(.subheadline).foregroundStyle(.secondary)
                if track.master_id != nil { Text("Current: " + (track.master_name ?? "Matched master")) }
                let candidates = track.candidate_ids ?? []
                let matches = tracks.filter { $0.kind == "mastered" && $0.available &&
                    (matchSearch.isEmpty || $0.title.localizedCaseInsensitiveContains(matchSearch) || $0.name.localizedCaseInsensitiveContains(matchSearch)) }
                    .sorted { (candidates.firstIndex(of: $0.id) ?? Int.max) < (candidates.firstIndex(of: $1.id) ?? Int.max) }
                ForEach(matches) { master in
                    Button { setMatch(track: track, master: master.id) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(master.title)
                            if candidates.contains(master.id) { Text("Suggested match").font(.subheadline).foregroundStyle(libraryAccent) }
                            Text(master.relative).font(.subheadline).foregroundStyle(.secondary)
                            if let duration = master.duration { Text(durationText(duration)).font(.subheadline).foregroundStyle(.secondary) }
                        }
                    }.disabled(!canEdit)
                }
                Button("Use automatic matching") { setMatch(track: track, master: nil) }.disabled(!canEdit)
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
                    LabeledContent("File", value: track.name)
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
        guard let api, model.online else { return }
        workspace.stopPlaying()
        model.play(track, master: master, api: api, queue: queue)
    }

    private var miniPlayer: some View {
        HStack(spacing: 12) {
            Button { expandedPlayer = true } label: {
                HStack(spacing: 12) {
                    artwork(releases.first { $0.track_ids.contains(model.current?.id ?? "") && $0.cover != nil }).frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.current?.title ?? "").font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(model.loading ? "Downloading audio…" : model.currentMaster ? "Matched master" : "Source audio").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }.buttonStyle(.plain)
            if model.loading { ProgressView() }
            else { Button { model.toggle() } label: { Image(systemName: model.playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44) }.accessibilityLabel(model.playing ? "Pause" : "Play").disabled(model.player == nil) }
            Button { if let api { model.step(1, api: api) } } label: { Image(systemName: "forward.end.fill").frame(width: 32, height: 44) }.accessibilityLabel("Next track").disabled(!model.online)
        }.padding(12).glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22)).padding(.horizontal, 12).padding(.bottom, 5)
    }

    private var fullPlayer: some View {
        ScrollView {
        VStack(spacing: 20) {
            HStack {
                Button { expandedPlayer = false } label: { Image(systemName: "chevron.down").font(.title3).frame(width: 44, height: 44) }.accessibilityLabel("Close player")
                Spacer()
                Text("Now playing").font(.headline)
                Spacer()
                Button { showQueue.toggle() } label: { Image(systemName: "list.bullet").font(.title3).frame(width: 44, height: 44) }.accessibilityLabel("Playback queue")
            }

            ZStack {
                Circle().fill(.black)
                ForEach(0..<8) { i in Circle().stroke(.white.opacity(0.12), lineWidth: 1).padding(CGFloat(i) * 10 + 12) }
                let release = releases.first { $0.track_ids.contains(model.current?.id ?? "") && $0.cover != nil }
                artwork(release).frame(width: 116, height: 116).clipShape(Circle())
                Circle().fill(.black).frame(width: 8, height: 8)
            }.frame(width: 260, height: 260)
                .rotationEffect(.degrees(model.position * 200))
                .accessibilityHidden(true)
            VStack(spacing: 5) {
                Text(model.current?.title ?? "").font(.title2.bold()).multilineTextAlignment(.center)
                Text(model.current?.artist.isEmpty == false ? model.current?.artist ?? "" : model.currentMaster ? "Matched master" : "Original recording").font(.body).foregroundStyle(.secondary)
            }
            if model.waveform != nil {
                GeometryReader { geometry in
                    playbackWaveform
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                            model.seek(Double(min(1, max(0, value.location.x / max(1, geometry.size.width)))) * model.length)
                        })
                }.frame(height: 52).accessibilityHidden(true)
            }
            Slider(value: Binding(get: { min(model.position, max(0.01, model.length)) }, set: { model.seek($0) }), in: 0...max(0.01, model.length))
                .disabled(model.player == nil).accessibilityLabel("Playback position")
            HStack { Text(durationText(model.position)); Spacer(); Text(durationText(model.length)) }.font(.caption.monospacedDigit())
            HStack(spacing: 35) {
                Button { if let api { model.step(-1, api: api) } } label: { Image(systemName: "backward.end.fill").font(.title2) }.accessibilityLabel("Previous")
                Button { model.toggle() } label: { Image(systemName: model.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 60)) }.accessibilityLabel(model.playing ? "Pause" : "Play").disabled(model.player == nil)
                Button { if let api { model.step(1, api: api) } } label: { Image(systemName: "forward.end.fill").font(.title2) }.accessibilityLabel("Next")
            }
            if let current = model.current, current.master_id != nil {
                HStack {
                    Button("Original") { if let api { model.play(current, master: false, api: api, resume: model.position) } }.buttonStyle(.bordered).disabled(!model.online || !model.currentMaster || model.loading)
                    Button("Mastered") { if let api { model.play(current, master: true, api: api, resume: model.position) } }.buttonStyle(.bordered).disabled(!model.online || model.currentMaster || model.loading)
                }
                Text("Library playback uses original levels. Use Master for level-matched A/B.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            HStack {
                Button { model.repeatOne.toggle() } label: {
                    Label("Repeat", systemImage: "repeat.1").foregroundStyle(model.repeatOne ? libraryAccent : .secondary)
                }.buttonStyle(.bordered).accessibilityValue(model.repeatOne ? "On" : "Off")
                if let current = model.current {
                    Button("Share", systemImage: "square.and.arrow.up") { expandedPlayer = false; exportTrack(current, master: model.currentMaster) }
                        .buttonStyle(.bordered).disabled(downloadInProgress || !model.online)
                }
            }
            if showQueue {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Playback queue").font(.headline)
                    ForEach(model.queue) { track in
                        Button {
                            if let api { model.play(track, master: model.currentMaster && track.master_id != nil, api: api) }
                        } label: {
                            HStack { Text(track.title); Spacer(); if track.id == model.current?.id { Image(systemName: "waveform") } }
                        }.buttonStyle(.plain).disabled(!model.online)
                    }
                }.padding(16).background(librarySurface, in: RoundedRectangle(cornerRadius: 18))
            }
            if model.loading { ProgressView("Downloading…") }
        }.padding(24).frame(maxWidth: .infinity)
        }.background(libraryBackground)
    }

    private var playbackWaveform: some View {
        Canvas { context, size in
            guard let wave = model.waveform, !wave.bins.isEmpty else { return }
            let fraction = model.length > 0 ? model.position / model.length : 0
            let width = size.width / CGFloat(wave.bins.count)
            for (i, bin) in wave.bins.enumerated() {
                let height = max(2, CGFloat(min(1, bin.peak)) * size.height)
                let rect = CGRect(x: CGFloat(i) * width, y: (size.height-height)/2, width: max(1, width-1), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(Double(i)/Double(wave.bins.count) <= fraction ? libraryAccent : .secondary.opacity(0.5)))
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
        PhotosPicker(selection: $item, matching: .images) { Label("Choose cover art", systemImage: "photo") }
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
