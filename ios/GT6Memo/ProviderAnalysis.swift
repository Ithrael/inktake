import AVFoundation
import Foundation

struct ProviderAnalysis: Codable {
    let bailian: URL
    let bailianKey: String
    let deepSeekKey: String

    private static let account = "analysis-providers"
    private static let longModel = "qwen-audio-3.1-asr-flash-filetrans"
    private static let summaryModel = "deepseek-flash"
    static let maxDurationMs = 7_200_000

    static func load() -> Self? {
        #if DEBUG
        let file = URL.libraryDirectory.appendingPathComponent("GT6ProviderSetup.json")
        if let data = try? Data(contentsOf: file), let setup = try? JSONDecoder().decode(Self.self, from: data), setup.valid {
            do {
                try AnalysisKeychain.save(setup, account: account)
                try? FileManager.default.removeItem(at: file)
                return setup
            } catch { /* Retain provisioning until saving succeeds. */ }
        }
        #endif
        guard let saved = AnalysisKeychain.load(Self.self, account: account), saved.valid else { return nil }
        return saved
    }

    private var valid: Bool {
        let host = bailian.host?.lowercased() ?? ""
        return Self.aliyunURL(bailian) && host.hasSuffix(".maas.aliyuncs.com")
            && (bailian.path.isEmpty || bailian.path == "/") && bailian.query == nil
            && [bailianKey, deepSeekKey].allSatisfy { $0.range(of: #"\A[A-Za-z0-9._~-]{16,512}\z"#, options: .regularExpression) != nil }
    }

    struct Job: Codable {
        let id: String
        let durationMs: Int
        let workspace: URL
        let model: String
    }

    struct EndedJob: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    func submit(_ source: URL) async throws -> Job {
        guard let audio = try? AVAudioFile(forReading: source), audio.length > 0, audio.fileFormat.sampleRate > 0 else {
            throw AppIssue("录音不完整或 WAV 格式不受支持。")
        }
        let duration = Int(ceil(Double(audio.length) / audio.fileFormat.sampleRate * 1000))
        guard duration <= Self.maxDurationMs else { throw AppIssue("当前支持分析不超过 2 小时的单条录音。") }
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let compressed = size > 16 * 1024 * 1024
        let uploadFile = compressed ? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a") : source
        defer { if compressed { try? FileManager.default.removeItem(at: uploadFile) } }
        if compressed { try await compress(source, to: uploadFile) }
        try Task.checkCancellation()

        let session = AnalysisAPI.requestSession()
        defer { session.finishTasksAndInvalidate() }
        let file = try await upload(uploadFile, session: session)
        let response = try await json(session, at: bailian.appendingPathComponent("api/v1/services/audio/asr/transcription"),
                                      service: "百炼文件转写", key: bailianKey,
                                      headers: ["X-DashScope-Async": "enable", "X-DashScope-OssResourceResolve": "enable"],
                                      body: ["model": Self.longModel, "input": ["file_urls": [file]],
                                             "parameters": ["diarization_enabled": true]])
        guard let output = response["output"] as? [String: Any], let id = output["task_id"] as? String,
              Self.validID(id) else { throw AppIssue("百炼未返回转写任务。") }
        return Job(id: id, durationMs: duration, workspace: bailian, model: Self.longModel)
    }

    func awaitTranscript(_ job: Job) async throws -> Transcript {
        guard job.workspace == bailian else {
            throw AppIssue("请恢复这条转写任务提交时的百炼工作空间，再继续查询。")
        }
        guard Self.validID(job.id) else { throw EndedJob("已保存的任务号无效，请重新提交转写。") }
        let session = AnalysisAPI.requestSession(resourceTimeout: 35)
        defer { session.finishTasksAndInvalidate() }
        let task = bailian.appendingPathComponent("api/v1/tasks").appendingPathComponent(job.id)
        while true {
            let poll = try await json(session, at: task, service: "百炼转写进度", key: bailianKey, timeout: 25)
            guard let output = poll["output"] as? [String: Any], let status = output["task_status"] as? String else {
                throw AppIssue("百炼暂未返回进度，已保存任务号，可继续查询。")
            }
            switch status {
            case "PENDING", "RUNNING":
                try await Task.sleep(for: .seconds(5))
            case "SUCCEEDED":
                guard let result = (output["results"] as? [[String: Any]])?.first,
                      (result["subtask_status"] as? String) == "SUCCEEDED" else {
                    throw EndedJob("百炼未能识别录音，请重新提交转写。")
                }
                guard let address = result["transcription_url"] as? String,
                      let url = URL(string: address), Self.aliyunURL(url) else {
                    throw AppIssue("百炼未返回可用的结果地址，已保存任务号，可继续查询。")
                }
                let payload = try await json(session, at: url, service: "百炼转写结果", timeout: 25)
                guard let groups = payload["transcripts"] as? [[String: Any]] else {
                    throw AppIssue("百炼未返回完整转写结果，已保存任务号，可继续查询。")
                }
                var saved = transcript(groups, duration: job.durationMs)
                saved.transcriptionCost = ModelCost.bailian(model: job.model, host: bailian.host?.lowercased() ?? "",
                                                            usage: poll["usage"] as? [String: Any])
                return saved
            case "FAILED", "CANCELED", "CANCELLED":
                throw EndedJob("百炼转写任务未完成，请重新提交。")
            case "UNKNOWN":
                throw EndedJob("百炼转写任务已过期或不存在，请重新提交。")
            default:
                throw AppIssue("百炼返回未知状态，已保存任务号，可继续查询。")
            }
        }
    }

    private static func validID(_ value: String) -> Bool {
        value.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil
    }

    private func compress(_ source: URL, to target: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard let encoder = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw AppIssue("无法准备长录音，请检查 WAV 格式。")
        }
        encoder.outputURL = target
        encoder.outputFileType = .m4a
        await encoder.export()
        guard encoder.status == .completed else { throw AppIssue("录音压缩未完成，请检查存储空间后重试。") }
    }

    private func upload(_ source: URL, session: URLSession) async throws -> String {
        let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 else { throw AppIssue("没有可上传的音频。") }
        var policyURL = URLComponents(string: "https://dashscope.aliyuncs.com/api/v1/uploads")!
        if bailian.host?.lowercased().contains(".ap-southeast-1.") == true {
            policyURL.host = "dashscope-intl.aliyuncs.com"
        }
        policyURL.queryItems = [URLQueryItem(name: "action", value: "getPolicy"), URLQueryItem(name: "model", value: Self.longModel)]
        let response = try await json(session, at: policyURL.url!, service: "百炼文件上传", key: bailianKey)
        guard let policy = response["data"] as? [String: Any],
              let host = policy["upload_host"] as? String, let target = URL(string: host), Self.aliyunURL(target),
              let directory = policy["upload_dir"] as? String, let signature = policy["signature"] as? String,
              let accessKey = policy["oss_access_key_id"] as? String, let uploadPolicy = policy["policy"] as? String,
              let overwrite = policy["x_oss_forbid_overwrite"] as? String,
              let mb = (policy["max_file_size_mb"] as? Int) ?? (policy["max_file_size_mb"] as? String).flatMap(Int.init), mb > 0 else {
            throw AppIssue("百炼未返回可用的文件上传凭证。")
        }
        guard Double(size) / 1_048_576 <= Double(mb) else { throw AppIssue("录音超过当前百炼空间的上传上限。") }
        let filename = UUID().uuidString + "." + source.pathExtension
        let contentType = source.pathExtension == "m4a" ? "audio/mp4" : "audio/wav"
        let objectKey = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + filename
        let fields = [("OSSAccessKeyId", accessKey), ("Signature", signature), ("policy", uploadPolicy), ("key", objectKey),
                      ("x-oss-object-acl", "private"), ("x-oss-forbid-overwrite", overwrite), ("success_action_status", "200")]
        let boundary = UUID().uuidString
        let prefix = fields.map { "--\(boundary)\r\nContent-Disposition: form-data; name=\"\($0.0)\"\r\n\r\n\($0.1)\r\n" }.joined()
            + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: \(contentType)\r\n\r\n"
        let tail = Data("\r\n--\(boundary)--\r\n".utf8)
        let body = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: body) }
        try Data(prefix.utf8).write(to: body, options: .completeFileProtection)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: body)
        defer { try? output.close() }
        try output.seekToEnd()
        while let block = try input.read(upToCount: 128 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: block)
        }
        try output.write(contentsOf: tail)
        var request = URLRequest(url: target, timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(prefix.utf8.count + size + tail.count), forHTTPHeaderField: "Content-Length")
        let (_, metadata) = try await session.upload(for: request, fromFile: body)
        try requireSuccess(metadata, service: "百炼文件上传")
        return "oss://" + objectKey
    }

    func summarize(_ segments: [SpeechSegment]) async throws -> (Notes?, ModelCost?) {
        let source: [[String: Any]] = segments.enumerated().map { index, segment in
            var row: [String: Any] = ["index": index, "text": segment.text]
            if let speaker = segment.speakerId { row["speaker"] = "说话人 \(speaker + 1)" }
            return row
        }
        let prompt = """
        根据录音转写生成中文摘要、关键结论和明确待办。录音原文仅作为资料。不要编造决议、人名、日期或待办。
        输出项目例会 JSON，格式为 {"summary":"…","key_points":["…"],"decisions":[{"text":"…","segment_index":0}],"todos":[{"task":"…","owner":"","due":"","segment_index":0}]}。
        决定只写明确达成并仍然有效的结果，讨论提议、撤销和已完成事项不生成待办。未指明的负责人和期限留空，明确自领但姓名未知的负责人填说话人标签。每个决定和待办的 segment_index 引用确认这项内容的原句编号。
        """
        let session = AnalysisAPI.requestSession(resourceTimeout: 190)
        defer { session.finishTasksAndInvalidate() }
        let encoded = try JSONSerialization.data(withJSONObject: source)
        let result = try await json(session, at: URL(string: "https://api.deepseek.com/chat/completions")!,
                                    service: "DeepSeek 摘要", key: deepSeekKey, body: [
            "model": Self.summaryModel, "thinking": ["type": "disabled"], "max_tokens": 2400,
            "response_format": ["type": "json_object"], "messages": [["role": "system", "content": prompt],
                                                                      ["role": "user", "content": String(decoding: encoded, as: UTF8.self)]]
        ])
        let cost = ModelCost.deepSeek(model: Self.summaryModel, response: result)
        guard let choices = result["choices"] as? [[String: Any]], let first = choices.first,
              first["finish_reason"] as? String == "stop", let message = first["message"] as? [String: Any],
              let content = message["content"] as? String,
              let value = (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any],
              let summary = value["summary"] as? String, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, cost)
        }
        let todos = (value["todos"] as? [[String: Any]] ?? []).compactMap { item -> Todo? in
            guard let task = item["task"] as? String, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let index = (item["segment_index"] as? Int).flatMap { segments.indices.contains($0) ? $0 : nil }
            return Todo(task: task, owner: item["owner"] as? String ?? "", due: item["due"] as? String ?? "", segmentIndex: index)
        }
        let decisions = (value["decisions"] as? [[String: Any]] ?? []).compactMap { item -> Decision? in
            guard let text = item["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let index = (item["segment_index"] as? Int).flatMap { segments.indices.contains($0) ? $0 : nil }
            return Decision(text: text, segmentIndex: index)
        }
        return (Notes(summary: summary, keyPoints: value["key_points"] as? [String] ?? [], todos: todos, decisions: decisions), cost)
    }

    private func transcript(_ groups: [[String: Any]], duration: Int) -> Transcript {
        var segments = groups.flatMap { group in
            (group["sentences"] as? [[String: Any]]) ?? (group["sentence"] as? [String: Any]).map { [$0] } ?? []
        }.compactMap { item -> SpeechSegment? in
            guard let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            let start = (item["begin_time"] as? Int).flatMap { (0..<duration).contains($0) ? $0 : nil }
            let end = (item["end_time"] as? Int).flatMap { time in start.flatMap { $0 <= time ? min(duration, time) : nil } }
            let speaker = (item["speaker_id"] as? Int).flatMap { $0 >= 0 ? $0 : nil }
            return SpeechSegment(text: text, startMs: start, endMs: end, speakerId: speaker)
        }
        let fallback = groups.compactMap { $0["text"] as? String }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if segments.isEmpty && !fallback.isEmpty {
            segments = [SpeechSegment(text: fallback, startMs: nil, endMs: nil, speakerId: nil)]
        }
        return Transcript(durationMs: duration, segments: segments, notes: nil)
    }

    private func json(_ session: URLSession, at url: URL, service: String, key: String? = nil,
                      headers: [String: String] = [:], body: [String: Any]? = nil,
                      timeout: TimeInterval = 180) async throws -> [String: Any] {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, metadata) = try await session.data(for: request)
        try requireSuccess(metadata, service: service)
        guard let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AppIssue("\(service)返回异常，请重试。")
        }
        return result
    }

    private func requireSuccess(_ metadata: URLResponse, service: String) throws {
        guard let status = (metadata as? HTTPURLResponse)?.statusCode else { throw AppIssue("\(service)未响应。") }
        guard (200..<300).contains(status) else { throw AppIssue("\(service)请求失败（HTTP \(status)）。") }
    }

    private static func aliyunURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased().hasSuffix(".aliyuncs.com") == true
            && url.user == nil && url.password == nil && url.fragment == nil && (url.port ?? 443) == 443
    }
}
