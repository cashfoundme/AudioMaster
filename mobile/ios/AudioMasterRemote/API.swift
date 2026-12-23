import Foundation
import Security
import Combine

struct RemoteError: LocalizedError {
    let message: String
    let httpStatus: Int?
    init(message: String, httpStatus: Int? = nil) {
        self.message = message
        self.httpStatus = httpStatus
    }
    var errorDescription: String? { message }
}

struct Health: Decodable { let api: Int; let service: String }
struct BackendHealth: Decodable { let backends: [String: Bool] }
struct PairResponse: Decodable { let token: String }
struct Metadata: Decodable {
    let sample_rate: Int
    let channels: Int
    let duration_secs: Double
    let bit_depth: Int?
    let format: String
}
struct Analysis: Decodable {
    let metadata: Metadata
    let lufs_integrated: Double?
    let lufs_short_term_max: Double?
    let lufs_momentary_max: Double?
    let rms_db: Double?
    let peak_db: Double?
    let true_peak_db: Double?
    let dynamic_range_db: Double?
    let loudness_range_lu: Double?
    let peak_to_loudness_ratio: Double?
    let stereo_width: Double?
    let stereo_correlation: Double?
    let clipped_samples: Int
    let frequency_bands: [String: Double?]
}
struct MasterWarning: Decodable, Hashable { let code: String; let message: String }
struct TrackResult: Decodable, Identifiable {
    let index: Int
    let name: String
    let source: Analysis?
    let delivered: Analysis?
    let warnings: [MasterWarning]
    let assigned_target_lufs: Double?
    let output_id: String?
    let output_name: String?
    var id: Int { index }
}
struct AlbumReport: Decodable {
    let album_target_lufs: Double
    let source_median_lufs: Double
    let delivered_loudness_spread_lu: Double
    let max_relative_offset_lu: Double?
    let loudness_warning_tolerance_lu: Double?
    let tracks: [AlbumTrack]
}
struct AlbumTrack: Decodable {
    let order: Int
    let assigned_target_lufs: Double
    let delivered_lufs: Double?
    let source_lufs: Double?
    let retained_relative_offset_lu: Double?
    let manual_track_adjustment_lu: Double?
    let target_deviation_lu: Double?
}
struct JobStatus: Decodable {
    let id: String
    let state: String
    let message: String
    let uploaded: Int
    let expected: Int
    let progress_completed: Int?
    let progress_total: Int?
    let results: [TrackResult]
    let report: AlbumReport?
    var terminal: Bool { ["complete", "failed", "cancelled"].contains(state) }
}
struct BakuageSettings: Encodable {
    var target_loudness_mode = "loudness"
    var target_loudness = -9.0
    var ceiling_mode = "lowpass_true_peak"
    var ceiling = -0.5
    var oversample = 1
    var mastering = true
    var mastering_matching_level = 0.5
    var mastering_algorithm = "v2"
    var preset = "general"
    var low_cut_freq = 20.0
    var high_cut_freq = 20000.0
    var bass_preservation = true
    var noise_reduction = false
    var output_format = "wav"
    var bit_depth = 16
    var sample_rate = 44100
}

struct NativeMix: Encodable {
    var bass = 2.5
    var presence = 2.0
    var space = 10.0
}

struct JobSpec: Encodable {
    var native_mix: NativeMix? = nil
    let bakuage: BakuageSettings?
    let tracks: [String]
    let reference: String?
    let mode: String
    let backend: String
    let provider: String?
    let format: String
    let bit_depth: Int
    let target_lufs: Double
    let max_relative_offset_lu: Double
    let offsets: [Double]
}

enum PairingKey {
    static let service = "com.cashfoundme.audiomaster.remote"
    static func read() -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: "pairing",
                                    kSecReturnData as String: true]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let value = String(data: data, encoding: .utf8) else { return "" }
        return value
    }
    static func remove() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: "pairing"]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw RemoteError(message: "Could not remove saved pairing")
        }
    }
    static func write(_ token: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: "pairing"]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(token.utf8)] as CFDictionary)
        if status == errSecItemNotFound {
            var entry = query
            entry[kSecValueData as String] = Data(token.utf8)
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(entry as CFDictionary, nil) == errSecSuccess else { throw RemoteError(message: "Could not save pairing token") }
        } else if status != errSecSuccess {
            throw RemoteError(message: "Could not update pairing token")
        }
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct RemoteAPI {
    let base: URL
    let token: String

    init(address: String, token: String) throws {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme, ["http", "https"].contains(scheme), let host = url.host,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { throw RemoteError(message: "Enter the Mac server URL including http:// or https:// and port.") }
        if scheme == "http" {
            let components = host.split(separator: ".", omittingEmptySubsequences: false)
            let parts = components.compactMap { Int($0) }
            let privateIP = components.count == 4 && parts.count == 4 && parts.allSatisfy { (0...255).contains($0) } &&
                (parts[0] == 10 || parts[0] == 127 || (parts[0] == 172 && (16...31).contains(parts[1])) ||
                 (parts[0] == 192 && parts[1] == 168) || (parts[0] == 100 && (64...127).contains(parts[1])))
            guard privateIP || host == "localhost" || host.hasSuffix(".local") else {
                throw RemoteError(message: "Use HTTPS for non-local addresses.")
            }
        }
        let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 24, !cleaned.contains(where: { $0.isNewline }) else {
            throw RemoteError(message: "Enter the pairing token printed by the Mac.")
        }
        base = url
        self.token = cleaned
    }
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 1800
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }
    private func request(_ path: String, method: String = "GET") -> URLRequest {
        let url = path.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }
    private func check(_ response: URLResponse, data: Data? = nil) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let body = data.flatMap { try? JSONDecoder().decode([String:String].self, from: $0) }
            throw RemoteError(message: body?["error"] ?? "Request failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))",
                              httpStatus: (response as? HTTPURLResponse)?.statusCode)
        }
    }
    private func json<T: Decodable>(_ path: String, method: String = "GET", body: Data? = nil) async throws -> T {
        var req = request(path, method: method)
        if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if method == "POST" && body == nil { req.httpBody = Data() }
        let s = session()
        defer { s.finishTasksAndInvalidate() }
        let (data, response) = try await s.data(for: req)
        try check(response, data: data)
        return try JSONDecoder().decode(T.self, from: data)
    }
    func health() async throws -> Health {
        var req = request("v1/health")
        req.timeoutInterval = 8
        let s = session()
        defer { s.finishTasksAndInvalidate() }
        let (data, response) = try await s.data(for: req)
        try check(response, data: data)
        return try JSONDecoder().decode(Health.self, from: data)
    }
    func backends() async throws -> BackendHealth { try await json("v1/backends") }
    static func pair(address: String, code: String) async throws -> String {
        guard code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw RemoteError(message: "Enter the six-digit code shown on your Mac.")
        }
        let api = try RemoteAPI(address: address, token: String(repeating: "x", count: 24))
        var req = URLRequest(url: api.base.appendingPathComponent("v1").appendingPathComponent("pair"))
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["code": code])
        let s = api.session()
        defer { s.finishTasksAndInvalidate() }
        let (data, response) = try await s.data(for: req)
        try api.check(response, data: data)
        return try JSONDecoder().decode(PairResponse.self, from: data).token
    }
    func create(_ spec: JobSpec) async throws -> JobStatus { try await json("v1/jobs", method: "POST", body: JSONEncoder().encode(spec)) }
    func status(_ id: String) async throws -> JobStatus { try await json("v1/jobs/\(id)") }
    func start(_ id: String) async throws -> JobStatus { try await json("v1/jobs/\(id)/start", method: "POST") }
    func cancel(_ id: String) async throws -> JobStatus { try await json("v1/jobs/\(id)/cancel", method: "POST") }
    func delete(_ id: String) async throws { let _: [String: Bool] = try await json("v1/jobs/\(id)", method: "DELETE") }
    func upload(_ url: URL, job: String, index: Int) async throws -> JobStatus {
        var req = request("v1/jobs/\(job)/inputs/\(index)", method: "PUT")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 && size <= 512 * 1024 * 1024 else { throw RemoteError(message: "Audio file exceeds the 512 MiB upload limit or is empty.") }
        req.setValue(String(size), forHTTPHeaderField: "Content-Length")
        let s = session()
        defer { s.finishTasksAndInvalidate() }
        let (data, response) = try await s.upload(for: req, fromFile: url)
        try check(response, data: data)
        return try JSONDecoder().decode(JobStatus.self, from: data)
    }
    func archiveMasters(_ job: String) async throws -> [String: Int] { try await json("v1/jobs/\(job)/archive", method: "POST") }
    func uploadToProject(_ url: URL, release: String) async throws -> LibrarySnapshot {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 512 * 1024 * 1024 else { throw RemoteError(message: "Choose audio up to 512 MB.") }
        var req = request("v1/library/import/\(release)", method: "PUT")
        req.setValue(url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics), forHTTPHeaderField: "X-Audio-Name")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let client = session()
        defer { client.finishTasksAndInvalidate() }
        let (data, response) = try await client.upload(for: req, fromFile: url)
        try check(response, data: data)
        return try JSONDecoder().decode(LibrarySnapshot.self, from: data)
    }
    func library() async throws -> LibrarySnapshot { try await json("v1/library") }
    func refreshLibrary() async throws -> LibrarySnapshot { try await json("v1/library/refresh", method: "POST") }
    func autoMatchLibrary() async throws -> LibrarySnapshot { try await json("v1/library/auto-match", method: "POST") }
    func editLibrary(_ edit: LibraryEdit) async throws -> LibrarySnapshot {
        try await json("v1/library/edit", method: "POST", body: JSONEncoder().encode(edit))
    }
    func libraryAudio(_ id: String, name: String) async throws -> URL {
        guard id.count == 32, id.allSatisfy({ $0.isHexDigit }),
              !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else {
            throw RemoteError(message: "Invalid library file")
        }
        let s = session()
        defer { s.finishTasksAndInvalidate() }
        let (tmp, response) = try await s.download(for: request("v1/library/audio/\(id)"))
        try check(response)
        let size = try tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 512 * 1024 * 1024 else { throw RemoteError(message: "Invalid library audio size") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: tmp, to: destination)
            // The selected temporary audio needs to remain readable after the
            // first device unlock for legitimate Lock Screen playback.
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: destination.path)
        } catch { try? FileManager.default.removeItem(at: folder); throw error }
        return destination
    }
    func download(job: String, file: String, name: String) async throws -> URL {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else { throw RemoteError(message: "Invalid output name") }
        let s = session()
        defer { s.finishTasksAndInvalidate() }
        let (tmp, response) = try await s.download(for: request("v1/jobs/\(job)/files/\(file)"))
        try check(response)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent(name)
        try FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }
}



struct DiscoveredMac: Identifiable, Equatable {
    var id: String { address }
    let name: String
    let address: String
}

/// Browse advertised AudioMaster services. Never send stored credentials to a discovered
/// host automatically: the user explicitly selects it and enters its temporary code.
final class MacDiscovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published private(set) var hosts: [DiscoveredMac] = []
    @Published private(set) var searching = false
    @Published private(set) var note = ""
    private var browser: NetServiceBrowser?
    private var resolving: [NetService] = []
    func start() {
        stop()
        hosts = []
        note = "Looking for AudioMaster on this network…"
        let b = NetServiceBrowser()
        b.delegate = self
        browser = b
        searching = true
        b.searchForServices(ofType: "_audiomaster._tcp.", inDomain: "local.")
    }
    func stop() {
        browser?.stop()
        browser = nil
        for service in resolving { service.stop() }
        resolving.removeAll()
        searching = false
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard self.browser === browser else { return }
        resolving.append(service)
        service.delegate = self
        service.resolve(withTimeout: 8)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        hosts.removeAll { $0.name == service.name }
        resolving.removeAll { $0.name == service.name }
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        searching = false
        note = "Discovery unavailable. Check Local Network permission or use manual connection."
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard resolving.contains(where: { $0 === sender }), let hostname = sender.hostName, sender.port > 0 else { return }
        let host = hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname
        let txt = sender.txtRecordData().map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        let scheme = txt["scheme"].flatMap { String(data: $0, encoding: .utf8) } == "https" ? "https" : "http"
        let address = "\(scheme)://\(host):\(sender.port)"
        let candidate = DiscoveredMac(name: sender.name, address: address)
        if !hosts.contains(candidate) { hosts.append(candidate) }
        note = "Select your Mac and enter the code printed in Terminal."
    }
    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        note = "A Mac could not be resolved. Try discovery again or enter its address."
    }
}
