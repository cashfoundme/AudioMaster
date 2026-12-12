import Foundation
import Security

struct RemoteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct Health: Decodable { let api: Int; let service: String }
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
    let results: [TrackResult]
    let report: AlbumReport?
    var terminal: Bool { ["complete", "failed", "cancelled"].contains(state) }
}
struct JobSpec: Encodable {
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
            throw RemoteError(message: body?["error"] ?? "Request failed (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))")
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
    func health() async throws -> Health { try await json("v1/health") }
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
