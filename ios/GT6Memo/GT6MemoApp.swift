import SwiftUI
import UniformTypeIdentifiers

enum Theme {
    static let ink = Color(red: 0.08, green: 0.16, blue: 0.15)
    static let green = Color(red: 0.08, green: 0.21, blue: 0.19)
    static let mint = Color(red: 0.86, green: 0.92, blue: 0.88)
    static let paper = Color(red: 0.96, green: 0.97, blue: 0.95)
    static let surface = Color.white
    static let muted = Color(red: 0.32, green: 0.40, blue: 0.37)
    static let signal = Color(red: 0.70, green: 0.23, blue: 0.14)
    static let line = Color(red: 0.87, green: 0.90, blue: 0.87)
    static let signalWash = Color(red: 0.98, green: 0.91, blue: 0.88)
}

struct RecorderMark: View {
    var body: some View {
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(red: 0.19, green: 0.32, blue: 0.29))
                .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.mint.opacity(0.28)) }
            VStack(spacing: 13) {
                Image(systemName: "waveform")
                    .font(.system(size: 24, weight: .medium))
                    .frame(width: 59, height: 46)
                    .foregroundStyle(Theme.green)
                    .background(Theme.mint, in: RoundedRectangle(cornerRadius: 8))
                Capsule().fill(Color(red: 0.91, green: 0.47, blue: 0.32))
                    .frame(width: 24, height: 5)
            }.padding(.top, 12)
        }
        .frame(width: 84, height: 100)
        .accessibilityHidden(true)
    }
}

struct AudioLevel: View {
    let level: Double
    let active: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<22) { index in
                RoundedRectangle(cornerRadius: 2)
                    .fill(active && Double(index) / 22 < level ? Theme.signal : Theme.mint)
                    .frame(height: 8 + CGFloat(index) * 0.75)
            }
        }
        .accessibilityHidden(true)
    }
}

@main
struct GT6MemoApp: App {
    var body: some Scene {
        WindowGroup {
            RecordingList().tint(Theme.green).preferredColorScheme(.light)
                .task { _ = FeishuWorkflow.load() }
                #if DEBUG
                .task {
                    guard ProviderAnalysis.load() == nil else { return }
                    if let endpoint = AnalysisEndpoint.importLocalSetup() {
                        try? await AnalysisAPI.service(endpoint).check()
                    }
                }
                #endif
        }
    }
}

struct RecordingList: View {
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("recordings-folder") private var bookmark = Data()
    @AppStorage("auto-analysis-session") private var autoSession = ""
    @AppStorage("auto-analysis-seen") private var autoSeen = Data()
    @State private var folder: URL?
    @State private var recordings: [Recording] = []
    @State private var phoneRecordings: [Recording] = []
    @State private var mosaicoRecordings: [Recording] = []
    @State private var esp32Recordings: [Recording] = []
    @State private var choosing = false
    @State private var issue: String?
    @State private var autoStatus: String?
    @State private var autoBusy = false
    @State private var listVisible = false
    @State private var enablingAutomation = false
    @State private var choosingSettings = false
    @State private var query = ""
    @State private var filter = LibraryFilter.all
    @State private var jobs = AnalysisJobs.shared

    private enum LibraryFilter: String, CaseIterable, Identifiable {
        case all = "全部", card = "录音卡", phone = "手机", imported = "文件导入"
        var id: Self { self }
    }

    private struct LibraryEntry: Identifiable {
        let recording: Recording
        let folder: URL
        let source: LibraryFilter
        let sourceTitle: String

        var id: String { folder.path + "/" + recording.name }
        var symbol: String {
            switch source {
            case .card: "sdcard"
            case .phone: "mic"
            case .all, .imported: "doc"
            }
        }
    }

    private var entries: [LibraryEntry] {
        var items = esp32Recordings.map { LibraryEntry(recording: $0, folder: RecordingStore.esp32Folder, source: .card, sourceTitle: "录音卡") }
        items += phoneRecordings.map { LibraryEntry(recording: $0, folder: RecordingStore.phoneFolder, source: .phone, sourceTitle: "手机") }
        if let folder {
            items += recordings.map { LibraryEntry(recording: $0, folder: folder, source: .imported, sourceTitle: "文件导入") }
        }
        items += mosaicoRecordings.map { LibraryEntry(recording: $0, folder: RecordingStore.mosaicoFolder, source: .imported, sourceTitle: "Mosaico 已导入") }
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }.sorted {
            if $0.recording.changed != $1.recording.changed { return $0.recording.changed > $1.recording.changed }
            let order = $0.recording.name.localizedStandardCompare($1.recording.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private var polling: Bool { scene == .active && listVisible && !autoSession.isEmpty }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    recorderShortcut
                    shortcuts
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.subheadline).foregroundStyle(Theme.signal)
                    }
                    if autoBusy, let autoStatus {
                        ProgressView(autoStatus).font(.caption).foregroundStyle(Theme.muted)
                            .accessibilityIdentifier("home-auto-status")
                    }
                    library
                }
                .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 28)
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity)
            }
            .background(Theme.paper)
            .navigationTitle("AI 录音")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("设置", systemImage: "gearshape") { choosingSettings = true }
                    .labelStyle(.iconOnly).accessibilityIdentifier("recording-settings")
            }
            .scrollDismissesKeyboard(.interactively)
            .sheet(isPresented: $choosingSettings) { settings }
            .refreshable { await refresh() }
            .task(id: bookmark) { await refresh() }
            .onAppear {
                listVisible = true
                Task { await refresh() }
            }
            .onDisappear { listVisible = false }
            .task(id: polling) {
                guard polling else { return }
                while !Task.isCancelled && polling {
                    try? await Task.sleep(for: .seconds(5))
                    if !Task.isCancelled && polling { await refresh() }
                }
            }
            .onChange(of: scene) { _, state in
                if state == .active { Task { await refresh() } }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
                do {
                    let saved = try RecordingStore.bookmark(for: result.get())
                    if saved != bookmark {
                        toggleAutomation(false)
                        folder = nil
                        recordings = []
                    }
                    issue = nil
                    bookmark = saved
                } catch let error as CocoaError where error.code == .userCancelled {
                    return
                } catch {
                    issue = "无法保存目录权限，请重新选择。"
                }
            }
        }
    }

    private var recorderShortcut: some View {
        NavigationLink {
            ESP32RecordingsView()
        } label: {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("录音卡").font(.largeTitle.weight(.semibold))
                    Text("查看电量与录音 · Wi‑Fi 快传")
                        .font(.subheadline).foregroundStyle(Theme.mint)
                        .fixedSize(horizontal: false, vertical: true)
                    Label("连接录音卡", systemImage: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .padding(.top, 8)
                }
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize { RecorderMark().padding(.trailing, 1) }
            }
            .padding(18)
            .foregroundStyle(.white)
            .background(Theme.green, in: RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("esp32-recordings")
    }

    private var shortcuts: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { recordShortcut; folderShortcut }
            VStack(spacing: 10) { recordShortcut; folderShortcut }
        }
    }

    private var recordShortcut: some View {
        NavigationLink {
            PhoneRecordingView()
        } label: {
            shortcut("手机录音", symbol: "mic.fill", tint: Theme.signal, fill: Theme.signalWash)
        }.buttonStyle(.plain).accessibilityIdentifier("phone-recording")
    }

    private var folderShortcut: some View {
        Button { choosing = true } label: {
            shortcut(bookmark.isEmpty ? "导入目录" : "切换导入目录", symbol: "folder", tint: Theme.green, fill: Theme.mint)
        }.buttonStyle(.plain).accessibilityIdentifier("choose-folder")
    }

    private func shortcut(_ title: String, symbol: String, tint: Color, fill: Color) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).font(.subheadline.weight(.semibold))
                .foregroundStyle(tint).frame(width: 33, height: 33)
                .background(fill, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 13))
        .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(Theme.line) }
        .contentShape(.rect)
    }

    private var library: some View {
        let all = entries
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = all.filter { entry in
            (filter == .all || entry.source == filter) &&
                (search.isEmpty || entry.recording.displayTitle.localizedCaseInsensitiveContains(search) ||
                 entry.recording.name.localizedCaseInsensitiveContains(search))
        }
        let byDate = Dictionary(grouping: filtered) { Calendar.current.startOfDay(for: $0.recording.changed) }
        return LazyVStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("录音库").font(.title2.bold()).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                Spacer()
                if !all.isEmpty { Text("\(filtered.count) 条").font(.subheadline).foregroundStyle(Theme.muted) }
            }.padding(.top, 5)
            if !all.isEmpty {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted).accessibilityHidden(true)
                    TextField("搜索录音名称", text: $query)
                        .submitLabel(.search).autocorrectionDisabled()
                        .accessibilityIdentifier("library-search")
                    if !query.isEmpty {
                        Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(Theme.muted)
                            .frame(minWidth: 30, minHeight: 44)
                    }
                }
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line) }

                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(LibraryFilter.allCases) { choice in
                            Button(choice.rawValue) { filter = choice }
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(filter == choice ? Theme.surface : Theme.ink)
                                .padding(.horizontal, 13).frame(minHeight: 44)
                                .background(filter == choice ? Theme.green : Theme.surface, in: Capsule())
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(filter == choice ? .isSelected : [])
                        }
                    }
                }.scrollIndicators(.hidden)
            }
            if filtered.isEmpty {
                Text(all.isEmpty ? "录音和导入的音频会显示在这里。" : "没有找到符合条件的录音。")
                    .font(.subheadline).foregroundStyle(Theme.muted).padding(.vertical, 14)
            } else {
                ForEach(byDate.keys.sorted(by: >), id: \.self) { day in
                    Text(dayLabel(day))
                        .font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted).accessibilityAddTraits(.isHeader)
                    ForEach(byDate[day] ?? []) { row($0) }
                }
            }
        }
    }

    private func dayLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "今天" }
        if Calendar.current.isDateInYesterday(date) { return "昨天" }
        return date.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN")))
    }

    private func row(_ entry: LibraryEntry) -> some View {
        let recording = entry.recording
        let key = recording.cacheKey(in: entry.folder)
        let running = jobs.progress[key] != nil
        return NavigationLink {
            RecordingDetail(recording: recording, folder: entry.folder)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: entry.symbol).font(.body.weight(.semibold)).foregroundStyle(Theme.green)
                    .frame(width: 40, height: 40).background(Theme.mint, in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(recording.displayTitle).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                        .lineLimit(2)
                    Text(entry.sourceTitle + "  ·  " + ByteCountFormatter.string(fromByteCount: Int64(recording.size), countStyle: .file))
                        .font(.caption).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
                if running {
                    ProgressView().controlSize(.small).accessibilityLabel("正在处理录音")
                } else {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
                        .accessibilityHidden(true)
                }
            }.padding(12).frame(minHeight: 63)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line) }
        }.buttonStyle(.plain).accessibilityIdentifier("recording-\(recording.name)")
    }

    private var settings: some View {
        NavigationStack {
            Form {
                Section("转写与发送") {
                    NavigationLink { AnalysisSettings() } label: { Label("分析服务", systemImage: "waveform.badge.magnifyingglass") }
                    NavigationLink { FeishuSettings() } label: { Label("飞书会议台账", systemImage: "paperplane") }
                }
                Section {
                    LabeledContent("录音目录", value: folder.map { $0 == URL.documentsDirectory ? "本机文稿" : $0.lastPathComponent } ?? "尚未选择")
                    Toggle("自动分析新录音", isOn: Binding(get: { enablingAutomation || !autoSession.isEmpty }, set: toggleAutomation))
                        .disabled(folder == nil || enablingAutomation).accessibilityIdentifier("auto-analyze")
                } header: {
                    Text("文件导入")
                } footer: {
                    Text(autoStatus ?? "开启后，目录中新加入的 WAV 会自动转写并整理纪要。")
                        .accessibilityIdentifier("auto-analysis-status")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.paper)
            .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { choosingSettings = false } } }
        }
    }

    @MainActor private func refresh(enableAfterReading: Bool = false) async {
        let saved = bookmark
        let (local, imported, esp32) = await Task.detached {
            ((try? RecordingStore.recordings(in: RecordingStore.phoneFolder)) ?? [],
             (try? RecordingStore.recordings(in: RecordingStore.mosaicoFolder)) ?? [],
             (try? RecordingStore.recordings(in: RecordingStore.esp32Folder)) ?? [])
        }.value
        guard saved == bookmark, !Task.isCancelled else { return }
        phoneRecordings = local
        mosaicoRecordings = imported
        esp32Recordings = esp32
        do {
            let (url, files) = try await Task.detached {
                let directory = saved.isEmpty ? URL.documentsDirectory : try RecordingStore.folder(for: saved)
                return (directory, try RecordingStore.recordings(in: directory))
            }.value
            guard saved == bookmark, !Task.isCancelled else { return }
            let previous = folder == url ? Set(recordings) : []
            folder = url
            recordings = files
            issue = nil
            if enableAfterReading && enablingAutomation {
                autoSeen = (try? JSONEncoder().encode(Set(files.map(\.name)))) ?? Data()
                autoSession = UUID().uuidString
                enablingAutomation = false
                autoStatus = "正在检查新录音，已有录音可手动分析。"
            } else if polling {
                submitNewRecording(in: url, previous: previous, files: files)
            }
        } catch {
            guard saved == bookmark else { return }
            folder = nil
            recordings = []
            issue = "无法读取已授权的目录，请重新选择。"
            if enableAfterReading {
                enablingAutomation = false
                autoStatus = "无法读取目录，请刷新后再开启自动分析。"
            }
        }
    }

    @MainActor private func toggleAutomation(_ enabled: Bool) {
        if enabled {
            enablingAutomation = true
            autoStatus = "正在确认目录中已有录音…"
            Task { await refresh(enableAfterReading: true) }
        } else {
            enablingAutomation = false
            autoSession = ""
            autoSeen = Data()
            autoStatus = nil
        }
    }

    @MainActor private func submitNewRecording(in folder: URL, previous: Set<Recording>, files: [Recording]) {
        guard !autoBusy, let seen = try? JSONDecoder().decode(Set<String>.self, from: autoSeen),
              let recording = files.first(where: { previous.contains($0) && !seen.contains($0.name) }) else { return }
        guard let analysis = AnalysisAPI.load() else {
            autoStatus = "请先连接分析服务。"
            return
        }
        guard let updated = try? JSONEncoder().encode(seen.union([recording.name])) else { return }
        let session = autoSession
        autoSeen = updated
        autoBusy = true
        autoStatus = "正在分析 \(recording.name)"
        Task {
            defer { autoBusy = false }
            do {
                let result = try await analysis.analyze(recording, in: folder, mayUpload: { autoSession == session })
                if autoSession == session {
                    autoStatus = result == nil ? nil : "分析已保存 · \(recording.name)"
                }
            } catch {
                if autoSession == session { autoStatus = "未能自动分析 \(recording.name)，可打开录音重试。" }
            }
        }
    }
}

struct AnalysisSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address = AnalysisEndpoint.load()?.base.absoluteString ?? ""
    @State private var token = AnalysisEndpoint.load()?.token ?? ""
    @State private var checking = false
    @State private var issue: String?
    private let usesProviders = ProviderAnalysis.load() != nil

    var body: some View {
        Form {
            Section {
                NavigationLink("飞书会议台账", destination: FeishuSettings())
            }
            if usesProviders {
                Section {
                    Label("已配置千问和 DeepSeek", systemImage: "checkmark.circle")
                } footer: {
                    Text("分析时直接连接百炼和 DeepSeek。API Key 保存在此 iPhone 的钥匙串中。")
                }
            } else {
                Section {
                    TextField("HTTPS 服务地址", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("endpoint-address")
                    SecureField("连接码", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("endpoint-token")
                } footer: {
                    Text("连接码由分析服务管理员提供。")
                }
                Section {
                    Button(checking ? "正在验证连接…" : "验证并保存") { Task { await connect() } }
                        .disabled(checking).accessibilityIdentifier("save-endpoint")
                    if let issue { Text(issue).foregroundStyle(Theme.ink) }
                }
            }
        }
        .scrollContentBackground(.hidden).background(Theme.paper)
        .navigationTitle("分析服务").navigationBarTitleDisplayMode(.inline)
    }

    @MainActor private func connect() async {
        checking = true
        issue = nil
        defer { checking = false }
        do {
            let endpoint = try AnalysisEndpoint(address: address, token: token)
            try await AnalysisAPI.service(endpoint).check()
            try endpoint.save()
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
    }
}
