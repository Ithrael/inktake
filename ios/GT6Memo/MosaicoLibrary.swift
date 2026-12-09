import CryptoKit
import Foundation
import Security

struct MosaicoPairing: Codable {
    let endpoint: URL
    let token: String
    let fingerprint: String

    private static let account = "mosaico-recorder"

    init(code: String) throws {
        let input = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.utf8.count <= 350, let link = URLComponents(string: input),
              link.scheme == "mosaico-rec", link.host == "pair", link.user == nil, link.password == nil,
              link.fragment == nil, link.port == nil, link.path.isEmpty,
              let values = link.queryItems, values.count == 3, Set(values.map(\.name)) == ["host", "key", "pin"],
              let host = values.first(where: { $0.name == "host" })?.value, Self.isLocal(host),
              let key = values.first(where: { $0.name == "key" })?.value, Self.isHex(key, length: 64),
              let pin = values.first(where: { $0.name == "pin" })?.value, Self.isHex(pin, length: 64),
              let endpoint = URL(string: "https://\(host):8443") else {
            throw AppIssue("请扫描声笺连接页上的二维码。")
        }
        self.endpoint = endpoint
        token = key
        fingerprint = pin
    }

    static func load() -> Self? { AnalysisKeychain.load(Self.self, account: account) }
    func save() throws { try AnalysisKeychain.save(self, account: Self.account) }
    static func remove() throws { try AnalysisKeychain.remove(account: account) }

    static func isHex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func isLocal(_ value: String) -> Bool {
        if value.range(of: #"\A[a-z0-9][a-z0-9-]{0,61}\.local\z"#, options: .regularExpression) != nil { return true }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part -> UInt8? in
            guard let number = UInt8(part), String(number) == part else { return nil }
            return number
        }
        guard parts.count == 4, numbers.count == 4 else { return false }
        return numbers[0] == 10 || (numbers[0] == 172 && (16...31).contains(numbers[1]))
            || (numbers[0] == 192 && numbers[1] == 168) || (numbers[0] == 169 && numbers[1] == 254)
    }
}

struct MosaicoAudio: Decodable, Identifiable {
    let id: String
    let bytes: Int
    let modified: TimeInterval

    var date: Date? { modified >= 1_577_836_800 ? Date(timeIntervalSince1970: modified) : nil }
    var title: String { date.map { "声笺 \($0.formatted(.dateTime.month().day().hour().minute()))" } ?? "声笺 \(id.suffix(6))" }
}

struct MosaicoLibrary {
    let pairing: MosaicoPairing

    func recordings() async throws -> [MosaicoAudio] {
        let session = makeSession(timeout: 15)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request("v1/recordings"))
        try check(response)
        struct Listing: Decodable { let recordings: [MosaicoAudio] }
        let items = try JSONDecoder().decode(Listing.self, from: data).recordings
        guard items.allSatisfy({ MosaicoPairing.isHex($0.id, length: 16) && (45...268_435_456).contains($0.bytes) }),
              Set(items.map(\.id)).count == items.count else {
            throw AppIssue("Mosaico 返回了无效的录音列表。")
        }
        return items.sorted { $0.modified == $1.modified ? $0.id > $1.id : $0.modified > $1.modified }
    }

    func imported(_ item: MosaicoAudio) -> Recording? {
        let file = RecordingStore.mosaicoFolder.appendingPathComponent(
            "声笺 \(pairing.fingerprint.prefix(8))-\(item.id).wav")
        guard let recording = RecordingStore.recording(at: file), recording.size == item.bytes else { return nil }
        return recording
    }

    func download(_ item: MosaicoAudio) async throws -> Recording {
        if let imported = imported(item) { return imported }
        let session = makeSession(timeout: 330)
        defer { session.finishTasksAndInvalidate() }
        let (temporary, response) = try await session.download(for: request("v1/recordings/\(item.id)"))
        defer { try? FileManager.default.removeItem(at: temporary) }
        try check(response)
        let input = try FileHandle(forReadingFrom: temporary)
        defer { try? input.close() }
        let header = try input.read(upToCount: 12) ?? Data()
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard size == item.bytes, header.prefix(4) == Data("RIFF".utf8), header.suffix(4) == Data("WAVE".utf8) else {
            throw AppIssue("录音传输不完整，请重试。")
        }
        let directory = RecordingStore.mosaicoFolder
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent("声笺 \(pairing.fingerprint.prefix(8))-\(item.id).wav")
        if FileManager.default.fileExists(atPath: output.path) {
            _ = try FileManager.default.replaceItemAt(output, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: output)
        }
        if let date = item.date { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: output.path) }
        guard let saved = RecordingStore.recording(at: output) else { throw AppIssue("无法读取保存后的录音。") }
        return saved
    }

    func delete(_ item: MosaicoAudio) async throws {
        let session = makeSession(timeout: 15)
        defer { session.finishTasksAndInvalidate() }
        var deletion = request("v1/recordings/\(item.id)")
        deletion.httpMethod = "DELETE"
        let (_, response) = try await session.data(for: deletion)
        try check(response)
    }

    private func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: pairing.endpoint.appendingPathComponent(path))
        request.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func makeSession(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = min(30, timeout)
        config.timeoutIntervalForResource = timeout
        return URLSession(configuration: config, delegate: MosaicoTrust(pairing: pairing), delegateQueue: nil)
    }

    private func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw AppIssue("Mosaico 未返回响应。") }
        switch http.statusCode {
        case 200..<300: return
        case 401, 403: throw AppIssue("设备连接已失效，请重新扫码。")
        case 404: throw AppIssue("这条录音已从设备移除，请刷新列表。")
        default: throw AppIssue("Mosaico 暂时无法完成操作（\(http.statusCode)）。")
        }
    }
}

private final class MosaicoTrust: NSObject, URLSessionTaskDelegate {
    let pairing: MosaicoPairing
    init(pairing: MosaicoPairing) { self.pairing = pairing }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == pairing.endpoint.host, space.port == pairing.endpoint.port,
              let trust = space.serverTrust, let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = certificates.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let hash = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        guard hash == pairing.fingerprint,
              SecTrustSetPolicies(trust, SecPolicyCreateBasicX509()) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
