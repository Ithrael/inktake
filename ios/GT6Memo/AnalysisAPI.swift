import Foundation
import Observation
import Security

struct Transcript: Codable {
    let durationMs: Int
    var segments: [SpeechSegment]
    var notes: Notes?
    var transcriptionCost: ModelCost?
    var summaryCosts: [ModelCost]?
    var scope: RecordingScope?
}

struct ModelCost: Codable {
    struct Line: Codable {
        let label: String
        let tokens: Int
        let pricePerMillion: Decimal
        var upperPricePerMillion: Decimal? = nil

        var amount: Decimal { Decimal(tokens) * pricePerMillion / 1_000_000 }
        var upperAmount: Decimal { Decimal(tokens) * (upperPricePerMillion ?? pricePerMillion) / 1_000_000 }
    }

    let model: String
    let tariff: String
    let lines: [Line]

    var amount: Decimal { lines.reduce(.zero) { $0 + $1.amount } }
    var upperAmount: Decimal { lines.reduce(.zero) { $0 + $1.upperAmount } }

    static func bailian(model: String, host: String, usage: [String: Any]?) -> ModelCost? {
        guard let input = usage?["input_tokens"] as? Int, input >= 0,
              let output = usage?["output_tokens"] as? Int, output >= 0 else { return nil }
        let region = host.contains(".cn-beijing.") ? "北京" : host.contains(".ap-southeast-1.") ? "新加坡" : nil
        guard let region else { return nil }
        let domestic = region == "北京"
        return ModelCost(model: model, tariff: region, lines: [
            .init(label: "音频输入", tokens: input, pricePerMillion: domestic ? Decimal(8) / 10 : Decimal(1094) / 1000),
            .init(label: "转写输出", tokens: output, pricePerMillion: domestic ? Decimal(27) / 10 : Decimal(3427) / 1000)
        ])
    }

    static func deepSeek(model: String, response: [String: Any]) -> ModelCost? {
        guard let usage = response["usage"] as? [String: Any],
              let hit = usage["prompt_cache_hit_tokens"] as? Int, hit >= 0,
              let miss = usage["prompt_cache_miss_tokens"] as? Int, miss >= 0,
              let output = usage["completion_tokens"] as? Int, output >= 0 else { return nil }
        let peak = (response["created"] as? Double).flatMap { isPeak(Date(timeIntervalSince1970: $0)) }
        let multiplier: Decimal = peak == true ? 2 : 1
        let upper: Decimal? = peak == nil ? 2 : nil
        return ModelCost(model: model, tariff: peak == true ? "高峰" : peak == false ? "空闲" : "空闲至高峰", lines: [
            .init(label: "缓存命中输入", tokens: hit, pricePerMillion: multiplier / 50, upperPricePerMillion: upper.map { $0 / 50 }),
            .init(label: "缓存未命中输入", tokens: miss, pricePerMillion: multiplier, upperPricePerMillion: upper),
            .init(label: "摘要输出", tokens: output, pricePerMillion: multiplier * 4, upperPricePerMillion: upper.map { $0 * 4 })
        ])
    }

    private static func isPeak(_ date: Date) -> Bool? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let dateParts = calendar.dateComponents([.year, .month, .day, .weekday, .hour], from: date)
        guard let weekday = dateParts.weekday, let hour = dateParts.hour,
              (2...6).contains(weekday), (9..<12).contains(hour) || (14..<18).contains(hour) else { return false }
        guard let year = dateParts.year, let month = dateParts.month, let day = dateParts.day else { return nil }
        // State Council holiday schedules, forwarded workdays on weekends remain off-peak.
        let holidays: [ClosedRange<Int>]
        switch year {
        case 2026: holidays = [101...103, 215...223, 404...406, 501...505, 619...621, 925...927, 1001...1007]
        case 2027: holidays = [101...103, 205...213, 403...405, 501...505, 609...609, 915...915, 1001...1007]
        default: return nil
        }
        return !holidays.contains { $0.contains(month * 100 + day) }
    }
}

struct SpeechSegment: Codable {
    let text: String
    let startMs: Int?
    let endMs: Int?
    let speakerId: Int?
}

struct Notes: Codable {
    var summary: String
    let keyPoints: [String]
    var todos: [Todo]
    var decisions: [Decision]?
}

struct Decision: Codable {
    var text: String
    let segmentIndex: Int?
}

struct Todo: Codable {
    var task: String
    var owner: String
    var due: String
    let segmentIndex: Int?
}

enum AnalysisKeychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.ithrael.gt6memo",
         kSecAttrAccount as String: account]
    }

    static func load<Value: Decodable>(_ type: Value.Type, account: String) -> Value? {
        var query = query(account)
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess, let data = value as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func save<Value: Encodable>(_ value: Value, account: String) throws {
        let data = try JSONEncoder().encode(value)
        var query = query(account)
        let items = [kSecValueData as String: data]
        var result = SecItemUpdate(query as CFDictionary, items as CFDictionary)
        if result == errSecItemNotFound {
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            result = SecItemAdd(query as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw AppIssue("无法保存分析配置。") }
    }

    static func remove(account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AppIssue("无法移除设备关联。") }
    }
}

struct AnalysisEndpoint: Codable {
    let base: URL
    let token: String

    init(address: String, token: String) throws {
        guard var url = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/", (1...65535).contains(url.port ?? 443) else {
            throw AppIssue("请填写 HTTPS 服务根地址，可包含端口。")
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"\A[A-Za-z0-9._~-]{32,200}\z"#, options: .regularExpression) != nil else {
            throw AppIssue("请填写分析服务提供的连接码。")
        }
        url.path = ""
        guard let base = url.url else { throw AppIssue("无法识别服务地址。") }
        self.base = base
        self.token = trimmed
    }

    static func load() -> Self? {
        #if DEBUG
        if let endpoint = importLocalSetup() { return endpoint }
        #endif
        return AnalysisKeychain.load(Self.self, account: "analysis-endpoint")
    }

    #if DEBUG
    static func importLocalSetup() -> Self? {
        struct Setup: Decodable { let address: String; let token: String }
        let file = URL.libraryDirectory.appendingPathComponent("GT6AnalysisSetup.json")
        guard let data = try? Data(contentsOf: file),
              let setup = try? JSONDecoder().decode(Setup.self, from: data),
              let endpoint = try? Self(address: setup.address, token: setup.token),
              let host = Bundle.main.object(forInfoDictionaryKey: "GT6LocalAnalysisHost") as? String,
              endpoint.base.host?.caseInsensitiveCompare(host) == .orderedSame,
              endpoint.base.port == Bundle.main.object(forInfoDictionaryKey: "GT6LocalAnalysisPort") as? Int else { return nil }
        do {
            try endpoint.save()
            try? FileManager.default.removeItem(at: file)
            return endpoint
        } catch { return nil }
    }
    #endif

    func save() throws {
        try AnalysisKeychain.save(self, account: "analysis-endpoint")
    }
}

enum AnalysisAPI {
    case service(AnalysisEndpoint)
    case providers(ProviderAnalysis)

    static func load() -> Self? {
        if let providers = ProviderAnalysis.load() { return .providers(providers) }
        return AnalysisEndpoint.load().map(Self.service)
    }
    @MainActor func analyze(_ recording: Recording, in folder: URL, scope: RecordingScope? = nil,
                            mayUpload: () -> Bool) async throws -> Transcript? {
        let baseKey = recording.cacheKey(in: folder)
        let cacheKey = scope?.key(baseKey) ?? baseKey
        RecordingStore.migrateAnalysis(for: recording, in: folder, scope: scope)
        let jobs = AnalysisJobs.shared
        guard jobs.progress[cacheKey] == nil else { return nil }
        jobs.errors[cacheKey] = nil
        jobs.progress[cacheKey] = "正在准备录音…"
        defer { jobs.progress[cacheKey] = nil }

        let cached = RecordingStore.readAnalysis(for: cacheKey)
        do {
            return try await perform(recording, in: folder, cacheKey: cacheKey, cached: cached, scope: scope, mayUpload: mayUpload)
        } catch {
            if !Task.isCancelled { jobs.errors[cacheKey] = error.localizedDescription }
            throw error
        }
    }

    @MainActor private func perform(_ recording: Recording, in folder: URL, cacheKey: String,
                                    cached: Transcript?, scope: RecordingScope?, mayUpload: () -> Bool) async throws -> Transcript? {
        let jobs = AnalysisJobs.shared
        var result: Transcript
        if let cached {
            result = cached
        } else {
            guard mayUpload() else { return nil }
            if case .providers(let provider) = self {
                let job: ProviderAnalysis.Job
                if let pending = try RecordingStore.pendingAnalysis(for: cacheKey) {
                    job = pending
                } else {
                    let wav = try await Self.staged(recording, in: folder, scope: scope)
                    defer { try? FileManager.default.removeItem(at: wav) }
                    guard mayUpload() else { return nil }
                    jobs.progress[cacheKey] = "正在准备并上传录音…"
                    job = try await provider.submit(wav)
                    try RecordingStore.savePendingAnalysis(job, for: cacheKey)
                }
                jobs.progress[cacheKey] = "已提交云端转写，可退出此页"
                do {
                    result = try await provider.awaitTranscript(job)
                } catch let error as ProviderAnalysis.EndedJob {
                    try RecordingStore.clearPendingAnalysis(for: cacheKey)
                    throw error
                } catch is URLError {
                    throw AppIssue("云端任务已保存。网络恢复后点「继续查询」，无需重新上传。")
                }
            } else if case .service(let endpoint) = self {
                let wav = try await Self.staged(recording, in: folder, scope: scope)
                defer { try? FileManager.default.removeItem(at: wav) }
                guard mayUpload() else { return nil }
                try await check()
                guard mayUpload() else { return nil }
                jobs.progress[cacheKey] = "正在通过分析服务转写…"
                result = try await transcribe(wav, through: endpoint)
            } else {
                return nil
            }
            if let scope {
                result.segments = result.segments.map(scope.originalTimes)
                result.scope = scope
            }
            try RecordingStore.saveAnalysis(result, for: cacheKey)
            if case .providers = self { try RecordingStore.clearPendingAnalysis(for: cacheKey) }
        }
        guard result.notes == nil, !result.segments.isEmpty, mayUpload() else { return result }
        if cached != nil {
            try await check()
            guard mayUpload() else { return result }
        }
        jobs.progress[cacheKey] = "转写已保存，正在生成摘要与待办…"
        switch self {
        case .providers(let provider):
            let (notes, cost) = try await provider.summarize(result.segments)
            result.notes = notes
            if let cost { result.summaryCosts = (result.summaryCosts ?? []) + [cost] }
        case .service(let endpoint):
            result.notes = try await summarize(result, through: endpoint)
        }
        try RecordingStore.saveAnalysis(result, for: cacheKey)
        guard result.notes != nil else { throw AppIssue("DeepSeek 未返回完整摘要，可重试摘要。") }
        return result
    }

    private static func staged(_ recording: Recording, in folder: URL, scope: RecordingScope?) async throws -> URL {
        guard recording.size <= 256 * 1024 * 1024 else { throw AppIssue("录音超过 256 MB。") }
        return try await Task.detached {
            let original = try RecordingStore.stage(recording, in: folder)
            guard let scope else { return original }
            defer { try? FileManager.default.removeItem(at: original) }
            return try scope.clip(from: original)
        }.value
    }

    static func requestSession(resourceTimeout: TimeInterval = 1520) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = min(1500, resourceTimeout)
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }

    func check() async throws {
        guard case .service(let endpoint) = self else { return }
        let session = Self.requestSession(resourceTimeout: 8)
        defer { session.finishTasksAndInvalidate() }
        do {
            let response = try await session.data(for: request(endpoint, "health", timeout: 8))
            guard try decode(Health.self, response).ok else { throw AppIssue("该地址未返回分析服务状态。") }
        } catch let error as URLError {
            switch error.code {
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                 .notConnectedToInternet, .networkConnectionLost, .timedOut:
                if endpoint.base.host?.lowercased().hasSuffix(".local") == true {
                    throw AppIssue("无法连接 Mac 上的分析服务。请确认 Mac 在线、两台设备在同一局域网，并允许此 App 访问本地网络。")
                }
                throw AppIssue("无法连接分析服务。请检查网络和「分析服务」里的地址后重试。")
            default:
                throw error
            }
        }
    }

    private func transcribe(_ wav: URL, through endpoint: AnalysisEndpoint) async throws -> Transcript {
        let session = Self.requestSession()
        defer { session.finishTasksAndInvalidate() }
        var upload = request(endpoint, "v1/transcribe", type: "audio/wav")
        let size = try wav.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 256 * 1024 * 1024 else { throw AppIssue("录音为空或超过 256 MB。") }
        upload.setValue(String(size), forHTTPHeaderField: "Content-Length")
        return try decode(Transcript.self, await session.upload(for: upload, fromFile: wav))
    }

    private func summarize(_ transcript: Transcript, through endpoint: AnalysisEndpoint) async throws -> Notes {
        let session = Self.requestSession()
        defer { session.finishTasksAndInvalidate() }
        let data = try Self.encoder.encode(transcript)
        return try decode(Notes.self, await session.upload(for: request(endpoint, "v1/summary", type: "application/json"), from: data))
    }

    private func request(_ endpoint: AnalysisEndpoint, _ path: String, type: String? = nil, timeout: Double = 1500) -> URLRequest {
        var request = URLRequest(url: endpoint.base.appendingPathComponent(path), timeoutInterval: timeout)
        request.setValue("Bearer " + endpoint.token, forHTTPHeaderField: "Authorization")
        if let type {
            request.httpMethod = "POST"
            request.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func decode<T: Decodable>(_ type: T.Type, _ response: (Data, URLResponse)) throws -> T {
        let (data, metadata) = response
        guard (metadata as? HTTPURLResponse)?.statusCode == 200 else {
            throw AppIssue((try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "分析请求未成功，请重试。")
        }
        return try Self.decoder.decode(type, from: data)
    }

    private struct Failure: Decodable { let error: String }
    private struct Health: Decodable { let ok: Bool }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        #if DEBUG
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let space = challenge.protectionSpace
            guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let host = Bundle.main.object(forInfoDictionaryKey: "GT6LocalAnalysisHost") as? String,
                  space.host.caseInsensitiveCompare(host) == .orderedSame,
                  space.port == Bundle.main.object(forInfoDictionaryKey: "GT6LocalAnalysisPort") as? Int,
                  let data = Bundle.main.object(forInfoDictionaryKey: "GT6LocalAnalysisCA") as? Data,
                  let anchor = SecCertificateCreateWithData(nil, data as CFData),
                  let trust = space.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            let policy = SecPolicyCreateSSL(true, space.host as CFString)
            guard SecTrustSetPolicies(trust, policy) == errSecSuccess,
                  SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
        #endif
    }
}

@MainActor @Observable
final class AnalysisJobs {
    static let shared = AnalysisJobs()
    var progress: [String: String] = [:]
    var errors: [String: String] = [:]
}
