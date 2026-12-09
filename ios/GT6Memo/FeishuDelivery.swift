import CryptoKit
import Foundation
import SwiftUI

struct FeishuWorkflow: Codable, Equatable {
    let webhook: URL?
    let table: URL?
    let token: String
    var direct: BitableAccess?
    private static let account = "feishu-meeting-workflow"

    init(address: String, table: String, token: String) throws {
        guard let endpoint = Self.safeURL(address),
              endpoint.path.hasPrefix("/flow/api/trigger-webhook/"),
              !endpoint.lastPathComponent.isEmpty else {
            throw AppIssue("请填入飞书多维表格「接收到 webhook 时」生成的地址。")
        }
        let rawTable = table.trimmingCharacters(in: .whitespacesAndNewlines)
        let tableURL = Self.safeURL(rawTable)
        guard rawTable.isEmpty || tableURL != nil else { throw AppIssue("请填入飞书表格链接。") }
        self.webhook = endpoint
        self.table = tableURL
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func load() -> Self? {
        // A connected development device can be provisioned through its private app container.
        let setup = URL.libraryDirectory.appendingPathComponent("GT6FeishuSetup.json")
        if let data = try? Data(contentsOf: setup),
           let imported = try? JSONDecoder().decode(Self.self, from: data),
           (try? imported.save()) != nil {
            try? FileManager.default.removeItem(at: setup)
            return imported
        }
        return AnalysisKeychain.load(Self.self, account: account)
    }

    init(direct: BitableAccess, table: String) throws {
        let rawTable = table.trimmingCharacters(in: .whitespacesAndNewlines)
        let tableURL = Self.safeURL(rawTable)
        guard rawTable.isEmpty || tableURL != nil else { throw AppIssue("请填入飞书表格链接。") }
        webhook = nil
        self.table = tableURL
        token = ""
        self.direct = direct
    }

    func save() throws {
        if direct == nil { _ = try Self(address: webhook?.absoluteString ?? "", table: table?.absoluteString ?? "", token: token) }
        else { try direct?.validate() }
        try AnalysisKeychain.save(self, account: Self.account)
    }
    static func remove() throws { try AnalysisKeychain.remove(account: account) }

    private func deliveryKey(_ id: String) -> String {
        let target = direct.map { $0.base + "/" + $0.tableID } ?? webhook?.absoluteString ?? ""
        let hash = SHA256.hash(data: Data((target + "|" + id).utf8)).map { String(format: "%02x", $0) }.joined()
        return "meeting-delivery-" + hash
    }

    func delivered(_ id: String) -> Bool { UserDefaults.standard.bool(forKey: deliveryKey(id) + "-full") }

    func submit(_ meeting: MeetingDelivery) async throws {
        let key = deliveryKey(meeting.recordingID)
        if let direct {
            let pending = key + "-full-uuid"
            let uuid = UserDefaults.standard.string(forKey: pending) ?? UUID().uuidString.lowercased()
            UserDefaults.standard.set(uuid, forKey: pending)
            try await direct.submit(meeting, uuid: uuid)
            UserDefaults.standard.removeObject(forKey: pending)
        } else {
            let encoder = AnalysisAPI.encoder
            encoder.outputFormatting = [.sortedKeys]
            let payload = try encoder.encode(meeting)
            let fingerprint = SHA256.hash(data: payload).description
            guard UserDefaults.standard.string(forKey: key + "-payload") != fingerprint else { return }
            try await submitWebhook(payload)
            UserDefaults.standard.set(fingerprint, forKey: key + "-payload")
        }
        UserDefaults.standard.set(true, forKey: key + "-full")
    }

    private func submitWebhook(_ payload: Data) async throws {
        guard let webhook, Self.safeURL(webhook.absoluteString) != nil,
              webhook.path.hasPrefix("/flow/api/trigger-webhook/") else { throw AppIssue("飞书工作流地址无效。") }
        let session = AnalysisAPI.requestSession(resourceTimeout: 25)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: webhook, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        guard payload.count <= 4_000_000 else {
            throw AppIssue("完整结果超过飞书 Webhook 的 4 MB 上限，请通过自建应用发送。")
        }
        request.httpBody = payload
        let (content, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw AppIssue("飞书未确认接收。请检查工作流地址和凭证。")
        }
        if let reply = (try? JSONSerialization.jsonObject(with: content)) as? [String: Any],
           let code = reply["code"] as? Int, code != 0 {
            throw AppIssue("飞书拒绝了提交（\(code)）。请检查工作流是否启用。")
        }
    }

    private static func safeURL(_ value: String) -> URL? {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", let host = url.host?.lowercased(),
              host == "feishu.cn" || host.hasSuffix(".feishu.cn"),
              url.user == nil, url.password == nil, url.fragment == nil, (url.port ?? 443) == 443 else { return nil }
        return url
    }
}

struct BitableAccess: Codable, Equatable {
    let appID: String
    let appSecret: String
    let base: String
    let tableID: String

    func validate() throws {
        guard appID.range(of: #"^cli_[A-Za-z0-9]+$"#, options: .regularExpression) != nil,
              appSecret.range(of: #"^[A-Za-z0-9_-]{16,128}$"#, options: .regularExpression) != nil,
              base.range(of: #"^[A-Za-z0-9]{8,64}$"#, options: .regularExpression) != nil,
              tableID.range(of: #"^tbl[A-Za-z0-9]{8,64}$"#, options: .regularExpression) != nil else {
            throw AppIssue("请核对 App ID、App Secret、多维表格 app_token 和数据表 ID。")
        }
    }

    func submit(_ meeting: MeetingDelivery, uuid: String) async throws {
        try validate()
        let session = AnalysisAPI.requestSession(resourceTimeout: 25)
        defer { session.finishTasksAndInvalidate() }
        let credentials = try await request(session, path: "/auth/v3/tenant_access_token/internal",
                                            body: ["app_id": appID, "app_secret": appSecret])
        guard let token = credentials["tenant_access_token"] as? String, !token.isEmpty else {
            throw AppIssue("飞书未返回访问凭证。")
        }

        let tablePath = "/bitable/v1/apps/\(base)/tables/\(tableID)"
        let recordPath = tablePath + "/records"
        let match = try await request(session, path: recordPath + "/search", body: [
            "field_names": ["录音编号"],
            "filter": ["conjunction": "and", "conditions": [["field_name": "录音编号", "operator": "is", "value": [meeting.recordingID]]]]
        ], token: token, query: [URLQueryItem(name: "page_size", value: "2")])
        guard let matches = match["data"] as? [String: Any], let total = matches["total"] as? Int else {
            throw AppIssue("飞书未返回匹配的录音记录，请重试。")
        }
        guard total <= 1 else { throw AppIssue("飞书台账中有多条同编号录音，请先核对这些记录。") }

        var fields: [String: Any] = [
            "会议名": meeting.title, "录音时间": meeting.recordedAt, "范围": meeting.scope,
            "摘要": meeting.summary, "决定": meeting.decisions, "待办": meeting.todos, "录音编号": meeting.recordingID
        ]
        let extra = meeting.additionalFields
        let existingFields = try await ensureTextFields(extra.map { $0.name }, session: session, path: tablePath + "/fields", token: token)
        for field in extra { fields[field.name] = field.value }
        if total == 1 {
            guard let record = (matches["items"] as? [[String: Any]])?.first,
                  let id = record["record_id"] as? String,
                  id.range(of: #"^rec[A-Za-z0-9]+$"#, options: .regularExpression) != nil else {
                throw AppIssue("飞书未返回有效的记录编号，请重试。")
            }
            for (name, type) in existingFields where fields[name] == nil && type == 1 {
                if name.range(of: #"^字幕原文 [0-9]+$"#, options: .regularExpression) != nil { fields[name] = NSNull() }
            }
            if meeting.transcript.notes == nil {
                for name in ["摘要", "关键结论", "决定", "待办"] { fields.removeValue(forKey: name) }
            }
            _ = try await request(session, path: recordPath + "/" + id, method: "PUT", body: ["fields": fields], token: token)
        } else {
            _ = try await request(session, path: recordPath, body: ["fields": fields], token: token,
                                  query: [URLQueryItem(name: "client_token", value: uuid)])
        }
    }

    private func ensureTextFields(_ names: [String], session: URLSession, path: String, token: String) async throws -> [String: Int] {
        var types: [String: Int] = [:]
        var cursor: String?
        repeat {
            var query = [URLQueryItem(name: "page_size", value: "100")]
            if let cursor { query.append(URLQueryItem(name: "page_token", value: cursor)) }
            let reply = try await request(session, path: path, method: "GET", token: token, query: query)
            guard let data = reply["data"] as? [String: Any],
                  let items = data["items"] as? [[String: Any]], let more = data["has_more"] as? Bool else {
                throw AppIssue("飞书未返回表格字段，请重试。")
            }
            for item in items {
                if let name = item["field_name"] as? String, let type = item["type"] as? Int { types[name] = type }
            }
            let next = data["page_token"] as? String
            if more, next == nil || next == "" || next == cursor { throw AppIssue("未能读取完整的飞书表格字段。") }
            cursor = more ? next : nil
        } while cursor != nil

        for name in names {
            if let type = types[name] {
                guard type == 1 else { throw AppIssue("请将飞书表格的「\(name)」字段设为文本，再重试。") }
            } else {
                _ = try await request(session, path: path, body: ["field_name": name, "type": 1], token: token)
            }
        }
        return types
    }

    private func request(_ session: URLSession, path: String, method: String = "POST", body: [String: Any]? = nil,
                         token: String? = nil, query: [URLQueryItem] = []) async throws -> [String: Any] {
        var components = URLComponents(string: "https://open.feishu.cn/open-apis" + path)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json, let code = json["code"] as? Int, code == 0 else {
            let code = json?["code"] as? Int ?? (response as? HTTPURLResponse)?.statusCode ?? 0
            throw AppIssue("飞书暂未写入表格（\(code)）。请检查应用授权、表格字段或连接配置。")
        }
        return json
    }
}

struct MeetingDelivery: Encodable {
    let recordingID: String
    let title: String
    let recordedAt: String
    let scope: String
    let summary: String
    let decisions: String
    let todos: String
    let subtitleText: String
    let subtitleParts: [String]
    let keyPoints: String
    let analysisDetails: String
    let transcript: Transcript

    init(title: String, originalID: String, startedAt: Date?, transcript: Transcript) {
        recordingID = originalID
        self.title = title
        self.transcript = transcript
        recordedAt = startedAt.map { ESP32Session.timestamp($0) } ?? "时间未记录"
        scope = transcript.scope?.label ?? "整场"
        summary = transcript.notes?.summary ?? ""
        decisions = (transcript.notes?.decisions ?? []).map {
            $0.text + Self.reference($0.segmentIndex, in: transcript)
        }.joined(separator: "\n")
        todos = (transcript.notes?.todos ?? []).map {
            var items = [$0.task]
            if !$0.owner.isEmpty { items.append("负责人 \($0.owner)") }
            if !$0.due.isEmpty { items.append("期限 \($0.due)") }
            return items.joined(separator: " · ") + Self.reference($0.segmentIndex, in: transcript)
        }.joined(separator: "\n")
        let subtitles = transcript.segments.map(Self.subtitleLine).joined(separator: "\n")
        subtitleText = subtitles
        subtitleParts = Self.splitSubtitles(subtitles)
        keyPoints = (transcript.notes?.keyPoints ?? []).joined(separator: "\n")
        var details = ["转写时长：\(Self.timestamp(transcript.durationMs))"]
        if let scope = transcript.scope {
            let ranges = scope.ranges.map { "\(Self.timestamp($0.lowerBound))–\(Self.timestamp($0.upperBound))" }
            details.append("选段：" + ranges.joined(separator: "、"))
        }
        if let cost = transcript.transcriptionCost { details.append(Self.costLines("转写", cost)) }
        for (index, cost) in (transcript.summaryCosts ?? []).enumerated() {
            details.append(Self.costLines("纪要第 \(index + 1) 次", cost))
        }
        analysisDetails = details.joined(separator: "\n\n")
    }

    var additionalFields: [(name: String, value: String)] {
        subtitleParts.enumerated().map { ("字幕原文" + ($0.offset == 0 ? "" : " \($0.offset + 1)"), $0.element) }
            + [("关键结论", keyPoints), ("分析明细", analysisDetails)]
    }

    private static func splitSubtitles(_ subtitleText: String) -> [String] {
        var chunks: [String] = []
        var part = ""
        var units = 0
        // Base text fields accept at most 100,000 characters. Count UTF-16 to leave room for any input.
        for scalar in subtitleText.unicodeScalars {
            let count = scalar.value > 0xffff ? 2 : 1
            if units + count > 80_000 {
                chunks.append(part)
                part = ""
                units = 0
            }
            part.unicodeScalars.append(scalar)
            units += count
        }
        chunks.append(part)
        return chunks
    }

    private static func subtitleLine(_ segment: SpeechSegment) -> String {
        var labels: [String] = []
        if let start = segment.startMs { labels.append(timestamp(start)) }
        if let end = segment.endMs { labels.append(timestamp(end)) }
        let time = labels.isEmpty ? "" : "[" + labels.joined(separator: "–") + "] "
        let speaker = segment.speakerId.map { "说话人 \($0 + 1)：" } ?? ""
        return time + speaker + segment.text
    }

    private static func timestamp(_ milliseconds: Int) -> String {
        RecordingScope.time(milliseconds) + String(format: ".%03d", max(0, milliseconds) % 1000)
    }

    private static func costLines(_ label: String, _ cost: ModelCost) -> String {
        func price(_ value: Decimal, _ upper: Decimal) -> String {
            value == upper ? "¥\(value)" : "¥\(value)–¥\(upper)"
        }
        let header = "\(label) · \(cost.model) · \(cost.tariff) · 估算 \(price(cost.amount, cost.upperAmount))"
        let lines = cost.lines.map { line in
            "\(line.label)：\(line.tokens) Token × \(price(line.pricePerMillion, line.upperPricePerMillion ?? line.pricePerMillion))/百万 Token"
        }
        return ([header] + lines).joined(separator: "\n")
    }

    private static func reference(_ index: Int?, in transcript: Transcript) -> String {
        guard let index, transcript.segments.indices.contains(index), let ms = transcript.segments[index].startMs else { return "" }
        let seconds = ms / 1000
        return String(format: " [%02d:%02d:%02d]", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
}

struct FeishuSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var webhook = ""
    @State private var table = ""
    @State private var token = ""
    @State private var useDirect = true
    @State private var appID = ""
    @State private var appSecret = ""
    @State private var base = ""
    @State private var tableID = ""
    @State private var status: String?

    var body: some View {
        Form {
            Section {
                Picker("连接方式", selection: $useDirect) {
                    Text("自建应用").tag(true)
                    Text("工作流 Webhook").tag(false)
                }
                if useDirect {
                    TextField("App ID", text: $appID)
                    SecureField("App Secret", text: $appSecret)
                    TextField("多维表格 app_token", text: $base)
                    TextField("数据表 ID", text: $tableID)
                } else {
                    SecureField("Webhook 地址", text: $webhook)
                    SecureField("授权 Token（如果已启用）", text: $token)
                }
                TextField("表格链接（可选）", text: $table).keyboardType(.URL).textInputAutocapitalization(.never)
            } header: {
                Text("飞书多维表格")
            } footer: {
                if !useDirect {
                    Text("工作流可映射 subtitle_text（字幕原文）、key_points（关键结论）和 analysis_details（分析明细）。长字幕可用 subtitle_parts，结构化结果在 transcript 中。")
                }
            }.textInputAutocapitalization(.never).autocorrectionDisabled()
            Section {
                Button("保存") {
                    do {
                        let config = try useDirect ? FeishuWorkflow(direct: .init(appID: appID, appSecret: appSecret, base: base, tableID: tableID),
                                                                    table: table) : FeishuWorkflow(address: webhook, table: table, token: token)
                        try config.save()
                        dismiss()
                    } catch { status = error.localizedDescription }
                }
                if let status { Text(status) }
                if !webhook.isEmpty || !appID.isEmpty {
                    Button("解除关联", role: .destructive) {
                        do { try FeishuWorkflow.remove(); dismiss() }
                        catch { status = error.localizedDescription }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden).background(Theme.paper)
        .navigationTitle("飞书会议台账").navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard let saved = FeishuWorkflow.load() else { return }
            webhook = saved.webhook?.absoluteString ?? ""
            table = saved.table?.absoluteString ?? ""
            token = saved.token
            useDirect = saved.direct != nil
            appID = saved.direct?.appID ?? ""
            appSecret = saved.direct?.appSecret ?? ""
            base = saved.direct?.base ?? ""
            tableID = saved.direct?.tableID ?? ""
        }
    }
}
