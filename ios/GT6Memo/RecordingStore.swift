import AVFoundation
import CryptoKit
import Foundation

struct Recording: Identifiable, Hashable, Sendable {
    let name: String
    let size: Int
    let changed: Date

    var id: String { name }
    var displayTitle: String {
        let stem = (name as NSString).deletingPathExtension
        guard let prefix = stem.range(of: #"^\d{4}年\d{2}月\d{2}日 \d{2}-\d{2}-\d{2}"#, options: .regularExpression) else {
            return stem
        }
        let timestamp = String(stem[prefix]).replacingOccurrences(of: "-", with: ":")
        let suffix = stem[prefix.upperBound...].split(separator: "[").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return suffix.isEmpty ? timestamp : timestamp + " " + suffix
    }

    func cacheKey(in folder: URL) -> String {
        let local = URL.documentsDirectory.standardizedFileURL.path
        let path = folder.standardizedFileURL.path
        if path.hasPrefix(local + "/") {
            return hashIdentity("Documents" + path.dropFirst(local.count))
        }
        return legacyCacheKey(in: folder)
    }

    func legacyCacheKey(in folder: URL) -> String { hashIdentity(folder.absoluteString) }

    private func hashIdentity(_ location: String) -> String {
        let identity = "\(location)\n\(name)\n\(size)\n\(changed.timeIntervalSince1970)"
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct AppIssue: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum RecordingStore {
    struct Origin: Codable {
        let startedAt: Date?
        let durationMs: Int
        let bookmarks: [Int]
    }

    static let analysisSaved = Notification.Name("RecordingAnalysisSaved")
    static var phoneFolder: URL { URL.documentsDirectory.appendingPathComponent("手机录音", isDirectory: true) }
    static var mosaicoFolder: URL { URL.documentsDirectory.appendingPathComponent("Mosaico 录音", isDirectory: true) }

    static var esp32Folder: URL { URL.documentsDirectory.appendingPathComponent("ESP32 录音", isDirectory: true) }

    static func recording(at file: URL) -> Recording? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard file.pathExtension.lowercased() == "wav", let values = try? file.resourceValues(forKeys: keys),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0 else { return nil }
        return Recording(name: file.lastPathComponent, size: size, changed: values.contentModificationDate ?? .distantPast)
    }

    static func bookmark(for directory: URL) throws -> Data {
        try withAccess(directory) {
            try directory.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
    }

    static func folder(for bookmark: Data) throws -> URL {
        var stale = false
        let directory = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
        if stale { throw AppIssue("目录授权已变化，请重新选择。") }
        return directory
    }

    static func recordings(in directory: URL) throws -> [Recording] {
        try withAccess(directory) {
            try coordinatedRead(directory) { url in
                let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
                let children = try FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
                )
                return children.compactMap(recording(at:))
                    .sorted { $0.changed == $1.changed ? $0.name < $1.name : $0.changed > $1.changed }
            }
        }
    }

    static func stage(_ recording: Recording, in directory: URL) throws -> URL {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try withRecording(recording, in: directory) { url in
            do { try FileManager.default.copyItem(at: url, to: target) }
            catch { try? FileManager.default.removeItem(at: target); throw error }
        }
        return target
    }

    static func durationMs(of recording: Recording, in directory: URL) throws -> Int {
        try withRecording(recording, in: directory) { url in
            let audio = try AVAudioFile(forReading: url)
            return Int((Double(audio.length) / audio.fileFormat.sampleRate * 1000).rounded(.up))
        }
    }

    private static func withRecording<T>(_ recording: Recording, in directory: URL,
                                         _ operation: (URL) throws -> T) throws -> T {
        try withAccess(directory) {
            let source = directory.appendingPathComponent(recording.name)
            return try coordinatedRead(source) { url in
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                guard values.isRegularFile == true, values.isSymbolicLink == false,
                      values.fileSize == recording.size,
                      (values.contentModificationDate ?? .distantPast) == recording.changed else {
                    throw AppIssue("录音已变化，请返回列表刷新。")
                }
                return try operation(url)
            }
        }
    }

    static func readAnalysis(for key: String) -> Transcript? {
        guard let url = try? cacheURL(for: key), let data = try? Data(contentsOf: url) else { return nil }
        return try? AnalysisAPI.decoder.decode(Transcript.self, from: data)
    }

    static func saveAnalysis(_ transcript: Transcript, for key: String) throws {
        try AnalysisAPI.encoder.encode(transcript).write(to: cacheURL(for: key), options: [.atomic, .completeFileProtection])
        NotificationCenter.default.post(name: analysisSaved, object: key)
    }

    static func pendingAnalysis(for key: String) throws -> ProviderAnalysis.Job? {
        let url = try cacheURL(for: key).deletingPathExtension().appendingPathExtension("job")
        do {
            return try AnalysisAPI.decoder.decode(ProviderAnalysis.Job.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    static func savePendingAnalysis(_ job: ProviderAnalysis.Job, for key: String) throws {
        let url = try cacheURL(for: key).deletingPathExtension().appendingPathExtension("job")
        try AnalysisAPI.encoder.encode(job).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func clearPendingAnalysis(for key: String) throws {
        let url = try cacheURL(for: key).deletingPathExtension().appendingPathExtension("job")
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    static func origin(for key: String) -> Origin? {
        guard let url = try? cacheURL(for: key).deletingPathExtension().appendingPathExtension("origin"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? AnalysisAPI.decoder.decode(Origin.self, from: data)
    }

    static func migrateAnalysis(for recording: Recording, in folder: URL, scope: RecordingScope? = nil) {
        let old = recording.legacyCacheKey(in: folder)
        let stable = recording.cacheKey(in: folder)
        guard old != stable else { return }
        let source = scope?.key(old) ?? old
        let target = scope?.key(stable) ?? stable
        for ext in ["json", "job", "origin"] {
            guard let from = try? cacheURL(for: source).deletingPathExtension().appendingPathExtension(ext),
                  let to = try? cacheURL(for: target).deletingPathExtension().appendingPathExtension(ext),
                  FileManager.default.fileExists(atPath: from.path) else { continue }
            // A previously written stable entry takes precedence over its legacy copy.
            try? FileManager.default.moveItem(at: from, to: to)
        }
        let defaults = UserDefaults.standard
        if scope == nil, defaults.data(forKey: "analysis-scope-" + stable) == nil,
           let saved = defaults.data(forKey: "analysis-scope-" + old) {
            defaults.set(saved, forKey: "analysis-scope-" + stable)
            defaults.removeObject(forKey: "analysis-scope-" + old)
        }
    }

    static func saveOrigin(_ origin: Origin, for key: String) throws {
        let url = try cacheURL(for: key).deletingPathExtension().appendingPathExtension("origin")
        try AnalysisAPI.encoder.encode(origin).write(to: url, options: [.atomic, .completeFileProtection])
    }

    private static func cacheURL(for key: String) throws -> URL {
        let root = URL.applicationSupportDirectory.appendingPathComponent("Analysis", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var privateRoot = root
        try privateRoot.setResourceValues(values)
        return root.appendingPathComponent(key + ".json")
    }

    private static func withAccess<T>(_ directory: URL, _ operation: () throws -> T) throws -> T {
        let scope = directory.startAccessingSecurityScopedResource()
        defer { if scope { directory.stopAccessingSecurityScopedResource() } }
        return try operation()
    }

    private static func coordinatedRead<T>(_ url: URL, _ operation: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { readable in
            result = Result { try operation(readable) }
        }
        if let error { throw error }
        guard let result else { throw AppIssue("无法读取录音目录。") }
        return try result.get()
    }
}
