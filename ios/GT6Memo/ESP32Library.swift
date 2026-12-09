import Foundation
import NetworkExtension

struct ESP32Hotspot {
    let ssid: String
    let password: String
    private let token: String
    private static let address = "http://192.168.4.1"

    init(credentials: Data, device: String) throws {
        let fields = String(decoding: credentials, as: UTF8.self).split(separator: "\n")
        guard fields.count == 3, fields[0].hasPrefix(device + "-"), fields[0].count == device.count + 5,
              fields[1].count == 12, fields[2].count == 32,
              fields[1...2].allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } })
        else { throw AppIssue("录音卡返回的热点信息无效，请重试。") }
        ssid = String(fields[0])
        password = String(fields[1])
        token = String(fields[2])
    }

    @MainActor
    func join() async throws -> Bool {
        let config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        config.joinOnce = true
        do {
            try await NEHotspotConfigurationManager.shared.apply(config)
            return true
        } catch {
            try Task.checkCancellation()
            let failure = error as NSError
            return failure.domain == NEHotspotConfigurationErrorDomain &&
                failure.code == NEHotspotConfigurationError.alreadyAssociated.rawValue
        }
    }

    func request(path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: Self.address + path)!, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func session(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.timeoutIntervalForRequest = min(timeout, 15)
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = true
        return URLSession(configuration: config, delegate: DirectConnection(), delegateQueue: nil)
    }

    private final class DirectConnection: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

private final class WAVDownload: NSObject, URLSessionDataDelegate {
    enum Event {
        case response(URLResponse)
        case data(Data)
    }

    let events: AsyncThrowingStream<Event, Error>
    private let continuation: AsyncThrowingStream<Event, Error>.Continuation

    override init() {
        (events, continuation) = AsyncThrowingStream.makeStream()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        continuation.yield(.response(response))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        continuation.yield(.data(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        continuation.finish(throwing: error)
    }
}

struct ESP32Session: Identifiable {
    static let titleByteLimit = 96
    let id: String
    let startedAt: Date?
    var customTitle: String? = nil

    var title: String { customTitle ?? startedAt.map(Self.timestamp) ?? "时间未记录" }

    static func validTitle(_ title: String) -> Bool {
        (1...titleByteLimit).contains(title.utf8.count) && title.rangeOfCharacter(from: .newlines) == nil &&
            title.utf8.allSatisfy { $0 >= 32 && $0 != 127 }
    }

    static func timestamp(_ date: Date) -> String { formatter.string(from: date) }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.dateFormat = "yyyy年MM月dd日 HH:mm:ss"
        return formatter
    }()
}

struct ESP32DeviceStatus {
    let usbConnected: Bool
    let recording: Bool
    let coverSupported: Bool
    let coverInstalled: Bool
    let batteryMillivolts: Int?
    let storageSeconds: Int?
    let storageFreeBytes: UInt64?
    let fullBatteryMinutes: Int?
    let hasResourceDetails: Bool

    init(data: Data) throws {
        let bytes = Array(data)
        let extended = bytes.count == 18 && bytes[0] == 2
        guard extended || (bytes.count == 8 && bytes[0] == 1) else {
            throw AppIssue("录音卡返回的状态无法读取。")
        }
        hasResourceDetails = extended
        let flags = bytes[1]
        usbConnected = flags & 1 != 0
        recording = flags & 4 != 0
        coverSupported = flags & 8 != 0
        coverInstalled = flags & 16 != 0
        let voltage = Int(bytes[2]) | (Int(bytes[3]) << 8)
        batteryMillivolts = (2500...4600).contains(voltage) ? voltage : nil
        let seconds = (0..<4).reduce(0) { $0 | (Int(bytes[4 + $1]) << (8 * $1)) }
        storageSeconds = flags & 2 != 0 ? seconds : nil
        if extended {
            let free = (0..<8).reduce(UInt64(0)) { $0 | (UInt64(bytes[8 + $1]) << (8 * $1)) }
            storageFreeBytes = flags & 2 != 0 ? free : nil
            let minutes = Int(bytes[16]) | (Int(bytes[17]) << 8)
            fullBatteryMinutes = (1...10_080).contains(minutes) ? minutes : nil
        } else {
            storageFreeBytes = nil
            fullBatteryMinutes = nil
        }
    }

    var estimatedBatteryPercent: Int? {
        guard !usbConnected, let voltage = batteryMillivolts else { return nil }
        // An approximate one-cell voltage curve. The board has no fuel-gauge or charge-status input.
        let curve = [(3400, 0), (3500, 10), (3660, 25), (3800, 55), (4000, 80), (4180, 100)]
        if voltage <= 3400 { return 0 }
        for (lower, upper) in zip(curve, curve.dropFirst()) where voltage <= upper.0 {
            let interpolated = Double(lower.1) + Double(voltage - lower.0) / Double(upper.0 - lower.0) * Double(upper.1 - lower.1)
            // Round to five points to avoid presenting ADC voltage as precise state of charge.
            return Int((interpolated / 5).rounded()) * 5
        }
        return 100
    }

    func batteryRecordingSeconds(fullBatteryMinutes: Int) -> Int? {
        guard (1...10_080).contains(fullBatteryMinutes), let estimatedBatteryPercent else { return nil }
        return fullBatteryMinutes * 60 * estimatedBatteryPercent / 100
    }
}

struct ESP32Recording: Decodable {
    struct Segment: Decodable, Identifiable {
        let seq: Int
        let filename: String
        let startSample: Int
        let samples: Int

        var id: Int { seq }
        var duration: TimeInterval { Double(samples) / Double(ESP32Recording.rate) }
    }

    static let rate = 16_000
    // RIFF stores the size of the PCM payload plus 36 header bytes in a UInt32.
    private static let maxWAVSamples = (Int(UInt32.max) - 36) / 2
    let sessionId: String
    let sampleRate: Int
    let samples: Int
    let closeReason: String
    let segments: [Segment]
    var startTime: String?
    var bookmarks: [Int]?

    var startedAt: Date? { startTime.flatMap { ISO8601DateFormatter().date(from: $0) } }

    var duration: TimeInterval { Double(samples) / Double(Self.rate) }
    var canImportWhole: Bool { !segments.isEmpty && (1...Self.maxWAVSamples).contains(samples) }

    func valid(for id: String) -> Bool {
        guard sessionId == id, sampleRate == Self.rate, segments.count <= 9_999 else { return false }
        var offset = 0
        let stamp = startedAt.map { ESP32Session.timestamp($0).replacingOccurrences(of: ":", with: "-") }
        for (index, part) in segments.enumerated() {
            let oldName = String(format: "%04d.WAV", part.seq)
            guard part.seq == index + 1, part.startSample == offset,
                  part.filename == oldName || part.filename == stamp.map({ $0 + "-" + oldName }),
                  (1...15 * 60 * Self.rate).contains(part.samples) else { return false }
            offset += part.samples
        }
        return offset == samples
    }
}

@MainActor
struct ESP32Library {
    let device: ESP32Bluetooth.Device
    var folder = RecordingStore.esp32Folder
    private let bluetooth = ESP32Bluetooth.shared

    func deviceStatus() async throws -> ESP32DeviceStatus {
        var data = Data()
        do {
            try await bluetooth.receive(Data([14]), from: device, limit: 18) { data.append($0) }
        } catch is ESP32Bluetooth.UnsupportedResources {
            data.removeAll()
            try await bluetooth.receive(Data([9]), from: device, limit: 8) { data.append($0) }
        }
        return try ESP32DeviceStatus(data: data)
    }

    func setFullBatteryMinutes(_ minutes: Int) async throws {
        guard (1...10_080).contains(minutes) else { throw AppIssue("请填写 1 到 10080 分钟。") }
        let request = Data([15, UInt8(truncatingIfNeeded: minutes), UInt8(minutes >> 8)])
        try await bluetooth.receive(request, from: device, limit: 0, timeout: 12) { _ in }
    }

    func standbyCover() async throws -> EpaperCover? {
        var bitmap = Data()
        try await bluetooth.receive(Data([13]), from: device, limit: EpaperCover.byteCount, timeout: 12) {
            bitmap.append($0)
        }
        return bitmap.isEmpty ? nil : try EpaperCover(bitmap: bitmap)
    }

    func setStandbyCover(_ cover: EpaperCover?) async throws {
        guard let cover else {
            try await bluetooth.receive(Data([12]), from: device, limit: 0, timeout: 12) { _ in }
            return
        }
        let chunkSize = min(160, try await bluetooth.writeLimit(for: device) - 3)
        guard chunkSize > 0 else { throw AppIssue("蓝牙连接无法传输封面，请重新连接录音卡。") }
        for offset in stride(from: 0, to: cover.bitmap.count, by: chunkSize) {
            var request = Data([10, UInt8(truncatingIfNeeded: offset), UInt8(offset >> 8)])
            request.append(cover.bitmap[offset..<min(cover.bitmap.count, offset + chunkSize)])
            try await bluetooth.receive(request, from: device, limit: 0, timeout: 12) { _ in }
        }
        try await bluetooth.receive(Data([11]), from: device, limit: 0, timeout: 12) { _ in }
    }

    func sessions() async throws -> (items: [ESP32Session], clockIssue: String?, canManage: Bool) {
        var data = Data()
        let items: [ESP32Session]
        let canManage: Bool
        do {
            try await bluetooth.receive(Data([16]), from: device, limit: 10_000 * (13 + ESP32Session.titleByteLimit)) { data.append($0) }
            items = try Self.decodeSessions(data, dated: true, titled: true)
            canManage = true
        } catch is ESP32Bluetooth.UnsupportedRecordingManagement {
            data.removeAll()
            do {
                try await bluetooth.receive(Data([4]), from: device, limit: 120_000, datedList: true) { data.append($0) }
                items = try Self.decodeSessions(data, dated: true)
                canManage = false
            } catch is ESP32Bluetooth.UnsupportedDatedList {
                data.removeAll()
                try await bluetooth.receive(Data([1]), from: device, limit: 80_000) { data.append($0) }
                return (try Self.decodeSessions(data, dated: false), nil, false)
            }
        }

        // The list request has completed any first-time pairing, so its delay cannot skew the clock.
        guard let seconds = UInt32(exactly: Date().timeIntervalSince1970.rounded(.down)) else {
            return (items, "请检查 iPhone 的日期和时间，再刷新录音。", canManage)
        }
        var request = Data([5])
        withUnsafeBytes(of: seconds.littleEndian) { request.append(contentsOf: $0) }
        do {
            try await bluetooth.receive(request, from: device, limit: 0) { _ in }
            return (items, nil, canManage)
        } catch {
            try Task.checkCancellation()
            return (items, "录音卡未能校时，请稍后刷新录音。", canManage)
        }
    }

    static func decodeSessions(_ data: Data, dated: Bool, titled: Bool = false) throws -> [ESP32Session] {
        let headerLength = titled ? 13 : dated ? 12 : 8
        var items: [ESP32Session] = []
        var ids: Set<String> = []
        var offset = data.startIndex
        while offset < data.endIndex {
            guard offset + headerLength <= data.endIndex else { throw AppIssue("录音卡返回了无效的录音列表。") }
            let id = String(decoding: data[offset..<(offset + 8)], as: UTF8.self)
            guard Self.validID(id) else { throw AppIssue("录音卡返回了无效的录音编号。") }
            guard ids.insert(id.uppercased()).inserted else { throw AppIssue("录音列表中有重复的编号。") }
            var startedAt: Date?
            if dated || titled {
                let seconds = data[(offset + 8)..<(offset + 12)].enumerated().reduce(UInt32(0)) {
                    $0 | (UInt32($1.element) << ($1.offset * 8))
                }
                if (1_704_067_200..<4_102_444_800).contains(seconds) {
                    startedAt = Date(timeIntervalSince1970: TimeInterval(seconds))
                }
            }
            let length = titled ? Int(data[offset + 12]) : 0
            offset += headerLength
            guard length <= ESP32Session.titleByteLimit, offset + length <= data.endIndex else {
                throw AppIssue("录音卡返回了无效的录音名称。")
            }
            let name = String(data: data[offset..<(offset + length)], encoding: .utf8)
            let title = name.flatMap { ESP32Session.validTitle($0) ? $0 : nil }
            items.append(ESP32Session(id: id, startedAt: startedAt, customTitle: title))
            offset += length
        }
        return items.reversed().sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
    }

    func renameRecording(_ session: ESP32Session, to title: String) async throws {
        guard Self.validID(session.id), ESP32Session.validTitle(title) else { throw AppIssue("录音名称无效。") }
        let request = Data([17]) + Data(session.id.utf8) + Data(title.utf8)
        try await bluetooth.receive(request, from: device, limit: 0, timeout: 20) { _ in }
    }

    func deleteRecording(_ session: ESP32Session) async throws {
        guard Self.validID(session.id) else { throw AppIssue("录音编号无效。") }
        try await bluetooth.receive(Data([18]) + Data(session.id.utf8), from: device, limit: 0, timeout: 120) { _ in }
    }

    func recording(_ id: String) async throws -> ESP32Recording {
        guard Self.validID(id) else { throw AppIssue("录音编号无效。") }
        var data = Data()
        try await bluetooth.receive(Data([2]) + Data(id.utf8), from: device, limit: 1_500_000) { data.append($0) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var item = try decoder.decode(ESP32Recording.self, from: data)
        guard item.valid(for: id) else { throw AppIssue("录音索引不完整，请刷新后重试。") }
        var marks = Data()
        do {
            try await bluetooth.receive(Data([8]) + Data(id.utf8), from: device, limit: 160_000) { marks.append($0) }
            item.bookmarks = String(decoding: marks, as: UTF8.self).split(whereSeparator: \.isNewline)
                .compactMap { Int($0) }.filter { (0...item.samples).contains($0) }.sorted()
        } catch is ESP32Bluetooth.UnsupportedBookmarks {} catch {
            try Task.checkCancellation()
        }
        if let recording = imported(item) { try? saveOrigin(item, for: recording) }
        return item
    }

    func imported(_ item: ESP32Recording, part: ESP32Recording.Segment? = nil) -> Recording? {
        let target = destination(item, part: part)
        let old = legacyDestination(item, part: part)
        return [target, old].lazy.compactMap { RecordingStore.recording(at: $0) }
            .first { $0.size == 44 + 2 * (part?.samples ?? item.samples) }
    }

    func canMergeLocally(_ item: ESP32Recording) -> Bool {
        item.segments.count > 1 && item.segments.allSatisfy { localSegment(item, part: $0) != nil }
    }

    func startHotspot() async throws -> ESP32Hotspot {
        var data = Data()
        try await bluetooth.receive(Data([6]), from: device, limit: 71) { data.append($0) }
        return try ESP32Hotspot(credentials: data, device: device.name)
    }

    func stopHotspot(_ hotspot: ESP32Hotspot, joined: Bool) async {
        if joined {
            let session = ESP32Hotspot.session(timeout: 3)
            defer { session.finishTasksAndInvalidate() }
            var request = hotspot.request(path: "/stop")
            request.httpMethod = "POST"
            _ = try? await session.data(for: request)
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: hotspot.ssid)
        } else {
            try? await bluetooth.receive(Data([7]), from: device, limit: 0) { _ in }
        }
    }

    func download(_ item: ESP32Recording, part: ESP32Recording.Segment? = nil,
                  hotspot: ESP32Hotspot? = nil,
                  onProgress: @escaping (Double, Int, Int) -> Void) async throws -> Recording {
        guard item.valid(for: item.sessionId), Self.validID(item.sessionId),
              part.map({ selected in item.segments.contains { $0.seq == selected.seq && $0.samples == selected.samples && $0.filename == selected.filename } })
                ?? item.canImportWhole else {
            throw AppIssue("请选择可导入的录音分段。")
        }
        if let existing = imported(item, part: part) {
            try saveOrigin(item, for: existing, part: part)
            return existing
        }
        let parts = part.map { [$0] } ?? item.segments
        let totalBytes = parts.reduce(0) { $0 + 44 + 2 * $1.samples }
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        // The final WAV and resumable source segments coexist until the save succeeds.
        let remainingBytes = parts.reduce(44 + 2 * (part?.samples ?? item.samples)) { needed, segment in
            guard localSegment(item, part: segment) == nil else { return needed }
            let file = partialFile(item.sessionId, segment: segment)
            let segmentBytes = 44 + 2 * segment.samples
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            let saved = values?.fileSize ?? 0
            guard values?.isRegularFile == true, values?.isSymbolicLink == false,
                  (0...segmentBytes).contains(saved) else { return needed + segmentBytes }
            return needed + segmentBytes - saved
        }
        if let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, available < Int64(remainingBytes) {
            let required = ByteCountFormatter.string(fromByteCount: Int64(remainingBytes), countStyle: .file)
            throw AppIssue("iPhone 储存空间不足。本次导入还需要约 \(required) 可用空间。释放空间后可继续。")
        }
        let staging = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard files.createFile(atPath: staging.path, contents: nil) else { throw AppIssue("无法创建本地录音。") }
        defer { try? files.removeItem(at: staging) }

        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        try output.write(contentsOf: Self.wavHeader(samples: part?.samples ?? item.samples))
        let connection = hotspot.map { _ in ESP32Hotspot.session(timeout: 10 * 60) }
        defer { connection?.invalidateAndCancel() }

        var receivedFiles: [URL] = []
        var completedBytes = 0
        for (index, segment) in parts.enumerated() {
            try Task.checkCancellation()
            let file: URL
            if let local = localSegment(item, part: segment) {
                file = local
            } else {
                file = try await downloadSegment(item.sessionId, segment: segment, hotspot: hotspot, connection: connection) { received in
                    onProgress(Double(completedBytes + received) / Double(totalBytes), index + 1, parts.count)
                }
                receivedFiles.append(file)
            }
            try Self.appendPCM(from: file, samples: segment.samples, to: output)
            completedBytes += 44 + 2 * segment.samples
            onProgress(Double(completedBytes) / Double(totalBytes), index + 1, parts.count)
        }
        try Task.checkCancellation()
        try output.close()
        if let existing = imported(item, part: part) {
            try saveOrigin(item, for: existing, part: part)
            return existing
        }
        let target = destination(item, part: part)
        if files.fileExists(atPath: target.path) {
            _ = try files.replaceItemAt(target, withItemAt: staging)
        } else {
            try files.moveItem(at: staging, to: target)
        }
        guard let saved = RecordingStore.recording(at: target) else { throw AppIssue("无法读取保存后的录音。") }
        try saveOrigin(item, for: saved, part: part)
        for file in receivedFiles { try? files.removeItem(at: file) }
        return saved
    }

    func hasPartial(_ item: ESP32Recording, part: ESP32Recording.Segment?) -> Bool {
        (part.map { [$0] } ?? item.segments).contains {
            FileManager.default.fileExists(atPath: partialFile(item.sessionId, segment: $0).path)
        }
    }

    private func partialFile(_ id: String, segment: ESP32Recording.Segment) -> URL {
        folder.appendingPathComponent(".\(device.id.uuidString)-\(id)-\(segment.seq)-\(segment.samples).part")
    }

    private func downloadSegment(_ id: String, segment: ESP32Recording.Segment,
                                 hotspot: ESP32Hotspot?, connection: URLSession?,
                                 onProgress: @escaping (Int) -> Void) async throws -> URL {
        let files = FileManager.default
        let file = partialFile(id, segment: segment)
        let total = 44 + 2 * segment.samples
        let existing = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        var offset = existing?.fileSize ?? 0
        if let existing, existing.isRegularFile != true || existing.isSymbolicLink != false || offset > total {
            try files.removeItem(at: file)
            offset = 0
        }
        if offset == 0, !files.fileExists(atPath: file.path) {
            guard files.createFile(atPath: file.path, contents: nil) else { throw AppIssue("无法保存传输文件。") }
        }
        if offset < total {
            let output = try FileHandle(forWritingTo: file)
            var batch = Data()
            func flush() throws {
                guard !batch.isEmpty else { return }
                defer { batch.removeAll(keepingCapacity: true) }
                try output.write(contentsOf: batch)
            }
            defer {
                // Preserve the last batch when the transfer is paused or disconnected.
                try? flush()
                try? output.close()
            }
            try output.seek(toOffset: UInt64(offset))
            var received = offset
            var percent = received * 100 / total
            onProgress(received)
            func write(_ block: Data) throws {
                batch.append(block)
                if batch.count >= 64 * 1024 { try flush() }
                received += block.count
                let updated = received * 100 / total
                if updated != percent { percent = updated; onProgress(received) }
            }
            if let hotspot, let connection {
                try await receiveWiFi(hotspot, connection: connection, id: id, segment: segment, offset: offset, total: total,
                                      onData: write)
            } else {
                var request = Data([3]) + Data(id.utf8)
                withUnsafeBytes(of: UInt16(segment.seq).littleEndian) { request.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(offset).littleEndian) { request.append(contentsOf: $0) }
                try await bluetooth.receive(request, from: device, limit: total - offset, onData: write)
            }
            try flush()
            guard received == total else { throw AppIssue("录音尚未传完，重新导入可续传。") }
        }
        guard try Self.hasWAVHeader(at: file, samples: segment.samples) else {
            try files.removeItem(at: file)
            throw AppIssue("录音格式校验失败，请重新导入。")
        }
        onProgress(total)
        return file
    }

    private func receiveWiFi(_ hotspot: ESP32Hotspot, connection: URLSession, id: String, segment: ESP32Recording.Segment,
                             offset: Int, total: Int, onData: (Data) throws -> Void) async throws {
        let seq = String(format: "%04d", segment.seq)
        var request = hotspot.request(path: "/wav?id=\(id)&seg=\(seq)")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let download = WAVDownload()
        let task = connection.dataTask(with: request)
        task.delegate = download
        task.resume()
        defer { task.cancel() }
        var incoming = download.events.makeAsyncIterator()
        guard case .response(let metadata)? = try await incoming.next(), let response = metadata as? HTTPURLResponse
        else { throw AppIssue("录音卡热点响应异常。") }
        switch response.statusCode {
        case 403: throw AppIssue("热点已关闭或换新，请重新点「Wi‑Fi 快传」。")
        case 404: throw AppIssue("录音分段已移除，请刷新卡上录音。")
        case 503: throw AppIssue("录音卡正在读写存储卡，请保存后重试。")
        default: break
        }
        guard response.statusCode == (offset == 0 ? 200 : 206), response.mimeType == "audio/wav",
              offset == 0 || response.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(total - 1)/\(total)"
        else { throw AppIssue("录音卡返回的 WAV 信息不符，请刷新录音后重试。") }

        var remaining = total - offset
        while case .data(let block)? = try await incoming.next() {
            try Task.checkCancellation()
            guard block.count <= remaining else { throw AppIssue("录音卡返回的 WAV 超出预期长度。") }
            try onData(block)
            remaining -= block.count
        }
    }

    static func connectionMessage(_ error: Error) -> String {
        if error is DecodingError { return "录音卡返回的数据无法读取，请刷新后重试。" }
        return error.localizedDescription
    }

    private static func validID(_ value: String) -> Bool {
        value.utf8.count == 8 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    private func destination(_ item: ESP32Recording, part: ESP32Recording.Segment?) -> URL {
        guard let date = item.startedAt else { return legacyDestination(item, part: part) }
        let name = ESP32Session.timestamp(date).replacingOccurrences(of: ":", with: "-")
        let suffix = part.map { " 第\($0.seq)段" } ?? ""
        return folder.appendingPathComponent("\(name)\(suffix) [\(device.name.suffix(4))-\(item.sessionId.uppercased())].wav")
    }

    private func legacyDestination(_ item: ESP32Recording, part: ESP32Recording.Segment?) -> URL {
        let suffix = part.map { " 第\($0.seq)段" } ?? ""
        return folder.appendingPathComponent("录音卡 \(device.name.suffix(4)) \(item.sessionId.uppercased())\(suffix).wav")
    }

    private static func wavHeader(samples: Int) -> Data {
        var header = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        let bytes = UInt32(samples * 2)
        append(UInt32(36) + bytes)
        header.append(Data("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(ESP32Recording.rate))
        append(UInt32(ESP32Recording.rate * 2))
        append(UInt16(2))
        append(UInt16(16))
        header.append(Data("data".utf8))
        append(bytes)
        return header
    }

    private func localSegment(_ item: ESP32Recording, part: ESP32Recording.Segment) -> URL? {
        guard let existing = imported(item, part: part) else { return nil }
        let file = folder.appendingPathComponent(existing.name)
        return (try? Self.hasWAVHeader(at: file, samples: part.samples)) == true ? file : nil
    }

    func saveOrigin(_ item: ESP32Recording, for recording: Recording, part: ESP32Recording.Segment? = nil) throws {
        let key = recording.cacheKey(in: folder)
        let cached = RecordingStore.origin(for: key)
        let start = part?.startSample ?? 0
        let count = part?.samples ?? item.samples
        let end = start + count
        let bookmarks = item.bookmarks?.compactMap { sample -> Int? in
            guard sample >= start, sample < end || (sample == end && end == item.samples) else { return nil }
            return (sample - start) * 1000 / ESP32Recording.rate
        }
        try RecordingStore.saveOrigin(.init(startedAt: part == nil ? item.startedAt ?? cached?.startedAt : nil,
                                            durationMs: count * 1000 / ESP32Recording.rate,
                                            bookmarks: bookmarks ?? cached?.bookmarks ?? []),
                                      for: key)
    }

    private static func hasWAVHeader(at file: URL, samples: Int) throws -> Bool {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try input.read(upToCount: 44) == wavHeader(samples: samples)
    }

    private static func appendPCM(from temporary: URL, samples: Int, to output: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: temporary)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        try input.seek(toOffset: 0)
        guard size == UInt64(44 + 2 * samples), try input.read(upToCount: 44) == wavHeader(samples: samples) else {
            throw AppIssue("WAV 传输不完整或格式不符，请重新导入。")
        }
        var remaining = 2 * samples
        while remaining > 0 {
            try Task.checkCancellation()
            let count = try autoreleasepool {
                guard let block = try input.read(upToCount: min(remaining, 256 * 1024)), !block.isEmpty else {
                    throw AppIssue("WAV 传输不完整，请重新导入。")
                }
                try output.write(contentsOf: block)
                return block.count
            }
            remaining -= count
        }
    }
}
