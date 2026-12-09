import SwiftUI
import UniformTypeIdentifiers

struct ESP32RecordingsView: View {
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var devices: [ESP32Bluetooth.Device] = []
    @State private var selected: ESP32Bluetooth.Device?
    @State private var sessions: [ESP32Session] = []
    @State private var searched = false
    @State private var loaded = false
    @State private var searching = false
    @State private var loading = false
    @State private var issue: String?
    @State private var operation: Task<Void, Never>?
    @State private var deviceStatus: ESP32DeviceStatus?
    @State private var statusNotice: String?
    @State private var statusSupported = true
    @State private var readingStatus = false
    @State private var visible = false
    @State private var calibrating = false
    @State private var runtimeInput = ""
    @State private var fullBatteryMinutes = 0
    @State private var attemptedRuntimeMigration = false
    @State private var editingCover = false
    @State private var canManage = false
    @State private var renameTarget: ESP32Session?
    @State private var titleInput = ""
    @State private var deletion: ESP32Session?
    @State private var managingNotice: String?

    private var monitorID: UUID? {
        visible && !editingCover && !calibrating && renameTarget == nil && deletion == nil && scene == .active ? selected?.id : nil
    }

    private var editedTitle: String { titleInput.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            Section {
                if let selected {
                    deviceHeading(selected)
                } else {
                    setup
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .font(.subheadline).foregroundStyle(Theme.signal)
                }
                if let managingNotice { ProgressView(managingNotice) }
            }.listRowBackground(Theme.surface)

            if selected != nil {
                Section {
                    Button { editingCover = true } label: {
                        HStack {
                            Label("墨水屏待机封面", systemImage: "photo.on.rectangle")
                            Spacer()
                            if deviceStatus?.coverInstalled == true {
                                Text("已设置").font(.subheadline).foregroundStyle(Theme.muted)
                            }
                            Image(systemName: "chevron.right").font(.caption.bold())
                                .foregroundStyle(Theme.muted).accessibilityHidden(true)
                        }
                        .frame(minHeight: 38)
                    }
                    .buttonStyle(.plain)
                    .disabled(loading || readingStatus || operation != nil)
                    .accessibilityIdentifier("recorder-standby-cover")
                }.listRowBackground(Theme.surface)
            }

            if selected == nil, !devices.isEmpty {
                Section("附近的录音卡") {
                    ForEach(devices) { device in
                        Button {
                            selected = device
                            fullBatteryMinutes = UserDefaults.standard.integer(forKey: runtimeKey(device))
                            attemptedRuntimeMigration = false
                            deviceStatus = nil
                            statusNotice = nil
                            statusSupported = true
                            run { await refresh(device) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "sdcard")
                                    .frame(width: 38, height: 38).background(Theme.mint, in: RoundedRectangle(cornerRadius: 9))
                                    .accessibilityHidden(true)
                                Text(device.name).font(.headline)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption.bold())
                                    .foregroundStyle(Theme.muted).accessibilityHidden(true)
                            }.frame(minHeight: 48)
                        }.accessibilityIdentifier("recorder-device-\(device.name)")
                    }
                }.listRowBackground(Theme.surface)
            }

            if let selected, loaded {
                Section {
                    if sessions.isEmpty {
                        Text("还没有已保存的录音。短按录音键开始，长按保存后在这里刷新。")
                            .foregroundStyle(Theme.muted)
                    }
                    ForEach(sessions) { session in
                        NavigationLink {
                            ESP32RecordingView(session: session, library: ESP32Library(device: selected))
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(session.title).font(.subheadline.weight(.semibold)).monospacedDigit()
                                    if session.customTitle != nil, let date = session.startedAt {
                                        Text(ESP32Session.timestamp(date)).font(.caption).foregroundStyle(Theme.muted)
                                    } else if session.startedAt == nil {
                                        Text("录音编号 \(session.id)").font(.caption).foregroundStyle(Theme.muted)
                                    }
                                }
                            } icon: {
                                Image(systemName: "waveform")
                            }.frame(minHeight: 46)
                        }
                        .accessibilityIdentifier("esp32-session-\(session.id)")
                        .swipeActions(allowsFullSwipe: false) {
                            if canManage, operation == nil, !loading, !readingStatus {
                                Button("删除", systemImage: "trash") { deletion = session }.tint(Theme.signal)
                                Button("重命名", systemImage: "pencil") {
                                    titleInput = session.customTitle ?? ""
                                    renameTarget = session
                                }.tint(Theme.green)
                            }
                        }
                        .disabled(managingNotice != nil)
                    }
                } header: {
                    HStack {
                        Text("卡上录音")
                        Spacer()
                        Text("\(sessions.count) 条")
                    }.textCase(nil)
                } footer: {
                    if canManage, !sessions.isEmpty { Text("左滑录音可重命名或删除。") }
                }.listRowBackground(Theme.surface)
            }
        }
        .navigationTitle("录音卡")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Theme.paper)
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            operation?.cancel()
        }
        .task(id: monitorID) {
            guard monitorID != nil, let selected else { return }
            while !Task.isCancelled {
                if operation == nil, !loading, statusSupported { await refreshStatus(selected) }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        .refreshable { if let selected { await refresh(selected) } }
        .sheet(isPresented: $editingCover) {
            if let selected {
                NavigationStack { ESP32StandbyCoverView(library: ESP32Library(device: selected)) }
            }
        }
        .alert("设置实测续航", isPresented: $calibrating) {
            TextField("满电连续录音分钟数", text: $runtimeInput).keyboardType(.numberPad)
            Button("取消", role: .cancel) {}
            Button("保存") {
                guard let selected, let minutes = Int(runtimeInput), (1...10_080).contains(minutes) else { return }
                run { await saveRuntime(minutes, for: selected) }
            }.disabled(!(1...10_080).contains(Int(runtimeInput) ?? 0))
        } message: {
            Text("填写这块录音卡从满电开始连续录音的实测分钟数。固件 0.9.1 起，录音卡也会用这个基准估算。")
        }
        .alert("重命名录音", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }),
               presenting: renameTarget) { session in
            TextField("录音名称", text: $titleInput)
            Button("取消", role: .cancel) {}
            Button("保存") { manage(session, title: editedTitle) }
                .disabled(!ESP32Session.validTitle(editedTitle))
        } message: { _ in
            Text("最多可输入 32 个汉字，名称会保存在录音卡上。")
        }
        .confirmationDialog("删除卡上录音", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { session in
            Button("删除卡上录音", role: .destructive) { manage(session) }
        } message: { session in
            Text("将永久删除「\(session.title)」在录音卡上的全部分段。已导入 iPhone 的副本会保留。")
        }
    }

    private func manage(_ session: ESP32Session, title: String? = nil) {
        guard let device = selected, operation == nil else { return }
        issue = nil
        managingNotice = title == nil ? "正在删除卡上录音…" : "正在保存录音名称…"
        run {
            defer { managingNotice = nil }
            let library = ESP32Library(device: device)
            do {
                if let title {
                    try await library.renameRecording(session, to: title)
                    if let index = sessions.firstIndex(where: { $0.id == session.id }) {
                        sessions[index].customTitle = title
                    }
                } else {
                    try await library.deleteRecording(session)
                    sessions.removeAll { $0.id == session.id }
                    await refreshStatus(device)
                }
            } catch {
                if !Task.isCancelled { issue = ESP32Library.connectionMessage(error) }
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 13) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("连接录音卡").font(.title2.bold()).foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text("待机时长按设备录音键，直到墨水屏显示配对码。")
                        .font(.subheadline).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
                if !typeSize.isAccessibilitySize { RecorderMark() }
            }
            if searching {
                ProgressView("正在搜索附近的录音卡…")
            } else if searched, devices.isEmpty, issue == nil {
                Label("没找到设备。请靠近录音卡，并确认配对码仍显示在屏幕上。", systemImage: "info.circle")
                    .font(.subheadline).foregroundStyle(Theme.muted)
            } else if !devices.isEmpty {
                Text("选择与墨水屏尾号一致的设备。").font(.subheadline).foregroundStyle(Theme.muted)
            }
            Button {
                run { await search() }
            } label: {
                Label(searched ? "重新搜索" : "搜索录音卡", systemImage: "antenna.radiowaves.left.and.right")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).disabled(searching)
            .accessibilityIdentifier("recorder-search")
        }.padding(.vertical, 12)
    }

    private func deviceHeading(_ device: ESP32Bluetooth.Device) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                Label(device.name, systemImage: "sdcard").font(.title3.bold()).foregroundStyle(Theme.ink)
                Spacer(minLength: 0)
                if deviceStatus != nil {
                    Label("已连接", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.green)
                }
            }.accessibilityAddTraits(.isHeader)
            if let deviceStatus {
                statusRows(deviceStatus)
            } else if let statusNotice {
                Text(statusNotice).font(.caption).foregroundStyle(Theme.muted)
            }
            if loading {
                ProgressView("正在连接并读取录音…")
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { deviceActions(device) }
                    VStack(alignment: .leading, spacing: 8) { deviceActions(device) }
                }
            }
        }.padding(.vertical, 10)
    }

    @ViewBuilder
    private func deviceActions(_ device: ESP32Bluetooth.Device) -> some View {
        Button("刷新录音", systemImage: "arrow.clockwise") { run { await refresh(device) } }
            .buttonStyle(.bordered).disabled(readingStatus)
        Button("更换录音卡") {
            selected = nil
            sessions = []
            loaded = false
            run { await search() }
        }.buttonStyle(.borderless).disabled(readingStatus)
    }

    private func statusRows(_ status: ESP32DeviceStatus) -> some View {
        let batterySeconds = status.batteryRecordingSeconds(fullBatteryMinutes: fullBatteryMinutes)
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 15) { statusMetrics(status, batterySeconds: batterySeconds) }
                    VStack(alignment: .leading, spacing: 12) { statusMetrics(status, batterySeconds: batterySeconds) }
                }
                if status.recording {
                    Label("正在录音", systemImage: "record.circle").font(.caption.bold()).foregroundStyle(.white)
                } else if let storageSeconds = status.storageSeconds, let batterySeconds {
                    let limit = storageSeconds <= batterySeconds ? "存储" : "电量"
                    Text("预计连续可录 \(recordableTime(min(storageSeconds, batterySeconds))) · 受\(limit)限制")
                        .font(.caption).foregroundStyle(Theme.mint)
                }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.green, in: RoundedRectangle(cornerRadius: 16))
            Button(fullBatteryMinutes > 0 ? "修改续航基准" : "设置实测续航") {
                runtimeInput = fullBatteryMinutes > 0 ? String(fullBatteryMinutes) : ""
                calibrating = true
            }
            .buttonStyle(.borderless)
            .disabled(status.recording || readingStatus || loading || operation != nil)
        }.font(.subheadline)
    }

    @ViewBuilder
    private func statusMetrics(_ status: ESP32DeviceStatus, batterySeconds: Int?) -> some View {
        let percent = status.estimatedBatteryPercent
        let freeSpace = status.storageFreeBytes.map {
            ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .decimal)
        } ?? (status.hasResourceDetails ? "暂不可读" : "固件待更新")
        metric("存储剩余", value: freeSpace,
               detail: status.storageSeconds.map { "可录 \(estimatedTime($0))" } ?? "未读到存储卡") {
            Image(systemName: "sdcard")
        }.accessibilityIdentifier("recorder-storage")
        metric("电量", value: batteryLabel(status, percent: percent),
               detail: batterySeconds.map { "可录 \(estimatedTime($0))" }
                ?? (status.usbConnected ? "电池供电时估算" : (fullBatteryMinutes > 0 ? "可录时长暂不可读" : "可录时长待校准"))) {
            if status.usbConnected { Image(systemName: "powerplug") }
            else if let percent { BatteryIcon(percent: percent) }
            else { Image(systemName: "questionmark.circle") }
        }.accessibilityIdentifier("recorder-battery")
    }

    private func metric<Icon: View>(_ title: String, value: String, detail: String,
                                    @ViewBuilder icon: () -> Icon) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label { Text(title) } icon: { icon().accessibilityHidden(true) }
                .font(.caption.weight(.semibold)).foregroundStyle(Theme.mint)
            Text(value).font(.subheadline.weight(.semibold).monospacedDigit()).foregroundStyle(.white)
                .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
            Text(detail).font(.caption).foregroundStyle(Theme.mint)
                .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private func batteryLabel(_ status: ESP32DeviceStatus, percent: Int?) -> String {
        if status.usbConnected {
            let voltage = status.batteryMillivolts.map { String(format: " · %.2f V", Double($0) / 1000) } ?? ""
            return "USB 供电" + voltage
        }
        guard let percent else { return "暂不可读" }
        return percent == 100 ? "接近满电（估算）" : "约 \(percent)%"
    }

    private func recordableTime(_ seconds: Int) -> String {
        if seconds == 0 { return "不足以继续录音" }
        if seconds < 60 { return "不足 1 分钟" }
        let hours = seconds / 3600
        let minutes = seconds / 60 % 60
        return hours > 0 ? "\(hours) 小时 \(minutes) 分" : "\(minutes) 分钟"
    }

    private func estimatedTime(_ seconds: Int) -> String {
        let time = recordableTime(seconds)
        return seconds >= 60 ? "约 " + time : time
    }

    private func runtimeKey(_ device: ESP32Bluetooth.Device) -> String {
        "recorder-measured-runtime-" + device.id.uuidString
    }

    private func rememberRuntime(_ minutes: Int, for device: ESP32Bluetooth.Device) {
        guard fullBatteryMinutes != minutes else { return }
        fullBatteryMinutes = minutes
        UserDefaults.standard.set(minutes, forKey: runtimeKey(device))
    }

    private func saveRuntime(_ minutes: Int, for device: ESP32Bluetooth.Device) async {
        issue = nil
        attemptedRuntimeMigration = true
        do {
            if deviceStatus?.hasResourceDetails == true {
                try await ESP32Library(device: device).setFullBatteryMinutes(minutes)
            }
            guard selected?.id == device.id, !Task.isCancelled else { return }
            rememberRuntime(minutes, for: device)
            await refreshStatus(device)
        } catch {
            if !Task.isCancelled { issue = ESP32Library.connectionMessage(error) }
        }
    }

    private func refreshStatus(_ device: ESP32Bluetooth.Device) async {
        guard !readingStatus, statusSupported else { return }
        readingStatus = true
        defer { readingStatus = false }
        do {
            let library = ESP32Library(device: device)
            let status = try await library.deviceStatus()
            guard selected?.id == device.id, !Task.isCancelled else { return }
            deviceStatus = status
            statusNotice = nil
            if let minutes = status.fullBatteryMinutes {
                rememberRuntime(minutes, for: device)
            } else if status.hasResourceDetails, !status.recording, (1...10_080).contains(fullBatteryMinutes),
                      !attemptedRuntimeMigration {
                attemptedRuntimeMigration = true
                do {
                    try await library.setFullBatteryMinutes(fullBatteryMinutes)
                } catch {
                    if !Task.isCancelled { issue = "手机上的续航基准还没同步到录音卡，可点「修改续航基准」重新保存。" }
                }
            }
        } catch {
            guard selected?.id == device.id, !Task.isCancelled else { return }
            deviceStatus = nil
            if error is ESP32Bluetooth.UnsupportedDeviceStatus {
                statusSupported = false
                statusNotice = "电量和可录时长需要固件 0.8.7。"
            } else {
                statusNotice = "暂未读到录音卡状态，可刷新重试。"
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        guard operation == nil else { return }
        operation = Task {
            await action()
            operation = nil
        }
    }

    private func search() async {
        searching = true
        searched = true
        devices = []
        issue = nil
        defer { searching = false }
        do { devices = try await ESP32Bluetooth.shared.discover() }
        catch { if !Task.isCancelled { issue = ESP32Library.connectionMessage(error) } }
    }

    private func refresh(_ device: ESP32Bluetooth.Device) async {
        guard !loading, !readingStatus else { return }
        loading = true
        issue = nil
        defer { loading = false }
        await refreshStatus(device)
        guard !Task.isCancelled else { return }
        if deviceStatus?.recording == true {
            issue = "录音保存后可刷新卡上录音。"
            return
        }
        do {
            let result = try await ESP32Library(device: device).sessions()
            sessions = result.items
            canManage = result.canManage
            issue = result.clockIssue
            loaded = true
            await refreshStatus(device)
        } catch {
            if !Task.isCancelled { issue = ESP32Library.connectionMessage(error) }
        }
    }
}

private struct BatteryIcon: View {
    let percent: Int
    @ScaledMetric(relativeTo: .caption) private var width = 21.0

    var body: some View {
        HStack(spacing: 1) {
            RoundedRectangle(cornerRadius: 2).strokeBorder(lineWidth: 1)
                .overlay(alignment: .leading) {
                    GeometryReader { geometry in
                        if percent > 0 {
                            RoundedRectangle(cornerRadius: 1)
                                .frame(width: geometry.size.width * CGFloat(percent) / 100)
                        }
                    }.padding(2)
                }
            Capsule().frame(width: 2, height: width * 0.24)
        }.frame(width: width, height: width * 0.52)
    }
}

private struct ESP32RecordingView: View {
    let session: ESP32Session
    let library: ESP32Library
    @State private var item: ESP32Recording?
    @State private var status: String?
    @State private var progress: Double?
    @State private var loading = false
    @State private var opened: Recording?
    @State private var showingRecording = false
    @State private var importTask: Task<Void, Never>?
    @State private var manualHotspot: ESP32Hotspot?
    @State private var analyzeAfterImport = false

    var body: some View {
        List {
            if let item {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        if let title = session.customTitle {
                            Text(title).font(.title2.weight(.semibold)).foregroundStyle(Theme.ink)
                        }
                        if let date = session.startedAt {
                            Text(ESP32Session.timestamp(date)).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                        }
                        Text(duration(item.duration)).font(.largeTitle.weight(.medium))
                            .monospacedDigit().foregroundStyle(Theme.ink)
                        Label(ByteCountFormatter.string(fromByteCount: Int64(44 + 2 * item.samples), countStyle: .file),
                              systemImage: "waveform")
                            .font(.subheadline).foregroundStyle(Theme.muted)
                        if item.closeReason == "recovered" || item.closeReason == "interrupted" {
                            Label("录音曾中断，末尾可能缺失。", systemImage: "exclamationmark.circle")
                                .font(.subheadline).foregroundStyle(Theme.ink)
                        }
                        if item.segments.isEmpty {
                            Text("没有可导入的音频。").foregroundStyle(Theme.muted)
                        } else if !item.canImportWhole {
                            Text("整场超出单个 WAV 文件的容量，请选择下方分段导入。").foregroundStyle(Theme.muted)
                        }
                    }.padding(.vertical, 8)
                    if item.canImportWhole { action(item, part: nil) }
                } footer: {
                    if item.canImportWhole, item.segments.count > 1 {
                        Text("整场导入会自动合并 \(item.segments.count) 段为一条录音。")
                        if !canAnalyzeWhole(item) {
                            Text("导入后可在录音详情中选段分析。")
                        }
                    }
                }.listRowBackground(Theme.surface)
            }

            if let manualHotspot, let item {
                Section("手动连接 Wi‑Fi") {
                    Text("在「设置 → Wi‑Fi」选择下方热点，输入密码后回到这里继续。")
                        .foregroundStyle(Theme.muted)
                    LabeledContent("热点", value: manualHotspot.ssid)
                    LabeledContent("密码", value: manualHotspot.password)
                    Button("复制密码", systemImage: "document.on.document") {
                        UIPasteboard.general.setItems([[UTType.plainText.identifier: manualHotspot.password]],
                                                     options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
                    }
                    Button("继续下载", systemImage: "arrow.down.circle") {
                        self.manualHotspot = nil
                        startImport(item, part: nil, fast: true, joinedHotspot: manualHotspot)
                    }.font(.headline)
                    Button("取消快传", role: .cancel) { cancelManualHotspot() }
                }.listRowBackground(Theme.surface)
            }

            if let status, importTask == nil, manualHotspot == nil {
                Section {
                    if loading { ProgressView(status) }
                    else {
                        Text(status).foregroundStyle(Theme.ink)
                        if item == nil { Button("重试") { Task { await load() } } }
                    }
                }.listRowBackground(Theme.surface)
            }

            if let item, item.segments.count > 1 {
                Section {
                    if item.canImportWhole {
                        DisclosureGroup("只导入指定分段") { segments(item) }
                    } else {
                        segments(item)
                    }
                }.listRowBackground(Theme.surface)
            }
        }
        .navigationTitle("卡上录音")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Theme.paper)
        .safeAreaInset(edge: .bottom) {
            if importTask != nil, let status {
                VStack(alignment: .leading, spacing: 12) {
                    if let progress {
                        ProgressView(value: progress) { Text(status) } currentValueLabel: {
                            Text(progress, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        }
                    } else { ProgressView(status) }
                    Button(progress == nil ? "取消" : "暂停导入", systemImage: "pause.circle") { importTask?.cancel() }
                        .buttonStyle(.bordered).controlSize(.regular)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    Theme.surface.overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
                        .ignoresSafeArea(edges: .bottom)
                }
            }
        }
        .onDisappear {
            importTask?.cancel()
            if manualHotspot != nil { cancelManualHotspot() }
        }
        .task { if item == nil { await load() } }
        .navigationDestination(isPresented: $showingRecording) {
            if let opened {
                RecordingDetail(recording: opened, folder: RecordingStore.esp32Folder, analyzeOnOpen: analyzeAfterImport)
            }
        }
    }

    private func segments(_ item: ESP32Recording) -> some View {
        ForEach(item.segments) { part in
            DisclosureGroup("第 \(part.seq) 段  \(duration(part.duration))") { action(item, part: part) }
        }
    }

    private func canAnalyzeWhole(_ item: ESP32Recording) -> Bool {
        item.duration * 1000 <= Double(ProviderAnalysis.maxDurationMs)
    }

    @ViewBuilder
    private func action(_ item: ESP32Recording, part: ESP32Recording.Segment?) -> some View {
        let imported = library.imported(item, part: part)
        let localMerge = part == nil && library.canMergeLocally(item)
        let partial = library.hasPartial(item, part: part)
        Group {
            if let imported {
                Button("回听本机录音", systemImage: "play.circle") {
                    try? library.saveOrigin(item, for: imported, part: part)
                    analyzeAfterImport = false
                    opened = imported
                    showingRecording = true
                }
            } else if localMerge {
                Button("合并为一条录音", systemImage: "waveform") { startImport(item, part: part) }
            } else if part == nil {
                let label = partial ? "继续 Wi‑Fi 快传" : item.segments.count > 1 ? "Wi‑Fi 快传全部" : "Wi‑Fi 快传"
                Button {
                    startImport(item, part: nil, fast: true)
                } label: {
                    Label(label, systemImage: "wifi")
                        .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 35)
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("esp32-wifi-import")
                if canAnalyzeWhole(item) {
                    Button("Wi‑Fi 快传并分析", systemImage: "waveform.badge.magnifyingglass") {
                        startImport(item, part: nil, fast: true, analyze: true)
                    }.accessibilityIdentifier("esp32-import-analyze")
                }
                Button(partial ? "用蓝牙继续导入" : item.segments.count > 1 ? "蓝牙导入全部" : "蓝牙导入",
                       systemImage: "arrow.down.circle") {
                    startImport(item, part: nil)
                }
            } else {
                Button(partial ? "继续导入这一段" : "导入这一段", systemImage: "arrow.down.circle") {
                    startImport(item, part: part)
                }
            }
        }.disabled(importTask != nil || manualHotspot != nil)
    }

    private func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = total / 60 % 60
        let remainder = total % 60
        return [hours > 0 ? "\(hours) 小时" : "", minutes > 0 ? "\(minutes) 分" : "",
                remainder > 0 || total == 0 ? "\(remainder) 秒" : ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        status = "正在读取录音详情…"
        defer { loading = false }
        do {
            item = try await library.recording(session.id)
            status = nil
        } catch { if !Task.isCancelled { status = ESP32Library.connectionMessage(error) } }
    }

    private func cancelManualHotspot() {
        guard let hotspot = manualHotspot else { return }
        manualHotspot = nil
        status = "正在关闭录音卡热点…"
        importTask = Task {
            await library.stopHotspot(hotspot, joined: false)
            status = "已取消 Wi‑Fi 快传。"
            importTask = nil
        }
    }

    private func startImport(_ item: ESP32Recording, part: ESP32Recording.Segment?,
                             fast: Bool = false, analyze: Bool = false, joinedHotspot: ESP32Hotspot? = nil) {
        guard importTask == nil else { return }
        if joinedHotspot == nil { analyzeAfterImport = analyze }
        progress = nil
        let localMerge = part == nil && library.canMergeLocally(item)
        status = localMerge ? "正在合并本机录音…" : fast ? "正在准备 Wi‑Fi 快传…" : "正在连接录音卡…"
        importTask = Task {
            let wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
                importTask = nil
                progress = nil
            }
            var hotspot = joinedHotspot
            var joined = joinedHotspot != nil
            var finished = false
            do {
                if fast, hotspot == nil {
                    let started = try await library.startHotspot()
                    hotspot = started
                    status = "请在系统提示中加入录音卡热点…"
                    joined = try await started.join()
                    try Task.checkCancellation()
                    guard joined else {
                        manualHotspot = started
                        status = nil
                        return
                    }
                }
                if fast { status = "正在连接热点并读取录音…" }
                opened = try await library.download(item, part: part, hotspot: hotspot) { fraction, index, count in
                    progress = fraction
                    if localMerge { status = "正在合并为一条录音" }
                    else if count > 1 { status = "\(fast ? "Wi‑Fi 快传 · " : "正在读取")第 \(index) / \(count) 段，完成后合成一条" }
                    else { status = fast ? "正在 Wi‑Fi 快传" : "正在导入录音" }
                }
                finished = true
            } catch {
                if Task.isCancelled { status = "已暂停，下次可继续导入。" }
                else if fast, error is URLError {
                    status = "Wi‑Fi 连接中断。请确认已加入录音卡热点，并在系统设置中允许「AI 录音」访问本地网络。再次快传可继续。"
                } else { status = ESP32Library.connectionMessage(error) }
            }
            if let hotspot {
                if finished { status = "已保存 WAV，正在关闭录音卡热点…" }
                await Task { await library.stopHotspot(hotspot, joined: joined) }.value
            }
            if finished {
                status = analyzeAfterImport ? "已保存 WAV，准备分析…" : "已保存到此 iPhone。"
                if !Task.isCancelled { showingRecording = true }
            }
        }
    }
}
