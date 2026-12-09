import AVFoundation
import Combine
import SwiftUI

struct RecordingDetail: View {
    let recording: Recording
    let folder: URL
    var analyzeOnOpen = false
    @Environment(\.scenePhase) private var scene
    @State private var jobs = AnalysisJobs.shared
    @State private var didAutoAnalyze = false
    @State private var scope: RecordingScope?
    @State private var origin: RecordingStore.Origin?
    @State private var pickingScope = false
    @State private var loadingScope = false
    @State private var previewEnd: Double?
    @State private var scopePreviewIssue: String?
    @State private var editingNotes = false
    @State private var confirmingDelivery = false
    @State private var sending = false
    @State private var sent = false
    @State private var transcript: Transcript?
    @State private var tab = 0
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var speaker: Int?
    @State private var status: String?
    @State private var player: AVAudioPlayer?
    @State private var localAudio: URL?
    @State private var preparing = false
    @State private var playing = false
    @State private var position: Double = 0
    @State private var duration: Double = 0
    @State private var dragging = false
    @State private var playbackRequest = UUID()
    @State private var bookmarkJump: BookmarkJump?
    @State private var skipSilence = false
    @State private var silenceGaps: [Range<TimeInterval>]?
    @State private var silenceScanFailed = false
    private let ticks = Timer.publish(every: 0.15, on: .main, in: .common).autoconnect()

    private struct BookmarkAnchor: Hashable { let milliseconds: Int }
    private struct BookmarkJump: Equatable {
        let anchor: BookmarkAnchor
        let id = UUID()
    }

    private var recordingKey: String { recording.cacheKey(in: folder) }
    private var cacheKey: String { scope?.key(recordingKey) ?? recordingKey }
    private var meetingTitle: String { origin?.startedAt.map { ESP32Session.timestamp($0) } ?? recording.displayTitle }
    private var pending: Bool { (try? RecordingStore.pendingAnalysis(for: cacheKey)) != nil }
    private var processing: Bool { jobs.progress[cacheKey] != nil }
    private var speakers: [Int] { Array(Set(transcript?.segments.compactMap(\.speakerId) ?? [])).sorted() }
    private var bookmarks: [Int] {
        guard let origin, origin.durationMs > 0 else { return [] }
        return Set(origin.bookmarks.filter { (0...origin.durationMs).contains($0) }).sorted()
    }
    private var bookmarkRanges: [Range<Int>] {
        guard let origin else { return [] }
        let ranges = bookmarks.compactMap { RecordingScope.bookmarkRange(at: $0, durationMs: origin.durationMs) }
        return (try? RecordingScope(ranges: ranges, sourceDurationMs: origin.durationMs))?.ranges ?? []
    }
    private var silenceScanURL: URL? { skipSilence ? localAudio : nil }

    var body: some View {
        ScrollViewReader { proxy in
            content.onChange(of: bookmarkJump) { _, jump in
                if let jump { withAnimation { proxy.scrollTo(jump.anchor, anchor: .center) } }
            }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                detailHeader
                if let progress = jobs.progress[cacheKey] {
                    ProgressView(progress)
                        .font(.subheadline).foregroundStyle(Theme.green)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.mint, in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityIdentifier("analysis-status")
                } else if let status = status ?? jobs.errors[cacheKey] {
                    Text(status).font(.subheadline).foregroundStyle(Theme.ink)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
                        .accessibilityIdentifier("analysis-status")
                }
                scopeControls
                if let transcript {
                    fees(transcript)
                        .padding(13).background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
                    Picker("分析内容", selection: $tab) {
                        Text("逐句转写").tag(0)
                        Text("纪要与待办").tag(1)
                    }.pickerStyle(.segmented)
                    if tab == 0 {
                        deliveryAction.buttonStyle(.bordered)
                        timeline(transcript)
                    }
                    else if let notes = transcript.notes {
                        notesActions
                        notesPage(notes, segments: transcript.segments)
                    } else if !transcript.segments.isEmpty {
                        deliveryAction.buttonStyle(.bordered)
                        analyzeButton("生成纪要与待办")
                    } else {
                        Text("识别到发言后可以生成纪要。").foregroundStyle(Theme.muted)
                    }
                } else if !processing {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(pending ? "转写任务已提交" : "把录音整理成文字").font(.headline)
                        Text(pending ? "可以继续查询结果。" : "分析会将音频上传至转写服务，生成带时间戳的转写、纪要和待办。")
                            .font(.subheadline).foregroundStyle(Theme.muted)
                        analyzeButton(pending ? "继续查询" : "开始转写和分析")
                    }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 17))
                }
            }.padding(18)
        }
        .background(Theme.paper)
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) { transport }
        .navigationTitle("录音详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if folder == RecordingStore.esp32Folder {
                ShareLink(item: folder.appendingPathComponent(recording.name)) {
                    Label("分享 WAV", systemImage: "square.and.arrow.up")
                }
            }
            NavigationLink { AnalysisSettings() } label: {
                Label("分析服务", systemImage: "gearshape")
            }
        }
        .task {
            RecordingStore.migrateAnalysis(for: recording, in: folder)
            origin = RecordingStore.origin(for: recordingKey)
            if let origin, duration == 0 { duration = Double(origin.durationMs) / 1000 }
            if !analyzeOnOpen, let data = UserDefaults.standard.data(forKey: "analysis-scope-" + recordingKey) {
                scope = try? AnalysisAPI.decoder.decode(RecordingScope.self, from: data)
            }
            if let scope { RecordingStore.migrateAnalysis(for: recording, in: folder, scope: scope) }
            sent = FeishuWorkflow.load()?.delivered(cacheKey) == true
            let key = cacheKey
            if let cached = await Task.detached(operation: { RecordingStore.readAnalysis(for: key) }).value,
               !Task.isCancelled, transcript == nil {
                transcript = cached
                updateDuration(from: cached)
            }
            if !Task.isCancelled && !didAutoAnalyze && (analyzeOnOpen || (transcript == nil && pending)) {
                didAutoAnalyze = true
                startAnalysis()
            }
        }
        .task(id: silenceScanURL) {
            if let url = silenceScanURL, silenceGaps == nil { await scanSilence(at: url) }
        }
        .sheet(isPresented: $pickingScope, onDismiss: stopScopePreview) {
            if let origin {
                RecordingScopePicker(durationMs: origin.durationMs, bookmarks: bookmarks,
                    previewing: previewEnd != nil, preparing: preparing, previewIssue: scopePreviewIssue,
                    preview: { range in
                        Task { await play(at: Double(range.lowerBound) / 1000, until: Double(range.upperBound) / 1000) }
                    }, stopPreview: stopScopePreview,
                    submit: { selected in
                        selectScope(selected.ranges == [0..<origin.durationMs] ? nil : selected)
                        if transcript?.notes == nil { startAnalysis() }
                    }, initialRange: scope?.ranges.count == 1 ? scope?.ranges.first : nil)
            }
        }
        .sheet(isPresented: $editingNotes) {
            if let notes = transcript?.notes { MeetingNotesEditor(notes: notes, save: saveNotes) }
        }
        .confirmationDialog("发送当前转写结果到飞书？", isPresented: $confirmingDelivery, titleVisibility: .visible) {
            Button("确认发送") { Task { await sendMeeting() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("发送当前范围内全部字幕、说话人、时间戳，以及已生成的纪要、决定、待办和费用明细。")
        }
        .onChange(of: scene) { _, phase in
            if phase == .active && transcript == nil && pending && jobs.errors[cacheKey] == nil { startAnalysis() }
        }
        .onReceive(ticks) { _ in
            guard let player, playing, !dragging else { return }
            if let previewEnd, !player.isPlaying || player.currentTime >= previewEnd {
                stopScopePreview()
                player.currentTime = min(previewEnd, player.duration)
                position = player.currentTime
            } else {
                if previewEnd == nil, player.isPlaying, skipSilence {
                    let current = player.currentTime
                    if let gap = silenceGaps?.first(where: { $0.contains(current) }),
                       let next = PlaybackSilence.jump(from: current, to: gap.upperBound, keeping: bookmarkRanges) {
                        player.currentTime = next
                    }
                }
                position = player.isPlaying ? player.currentTime : duration
                playing = player.isPlaying
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.analysisSaved)) { event in
            guard event.object as? String == cacheKey, let saved = RecordingStore.readAnalysis(for: cacheKey) else { return }
            transcript = saved
            updateDuration(from: saved)
        }
        .onChange(of: tab) { _, selected in
            if selected == 1 { searchFocused = false }
        }
        .onDisappear {
            playbackRequest = UUID()
            player?.stop()
            if player != nil { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
            player = nil
            playing = false
            if let localAudio { try? FileManager.default.removeItem(at: localAudio) }
            localAudio = nil
            silenceGaps = nil
            silenceScanFailed = false
        }
    }

    private var detailHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(meetingTitle).font(.title.bold())
                .foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { detailMetadata }
                VStack(alignment: .leading, spacing: 4) { detailMetadata }
            }.font(.subheadline).foregroundStyle(Theme.muted)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 2)
    }

    @ViewBuilder private var detailMetadata: some View {
        if duration > 0 { Label(time(duration), systemImage: "clock").monospacedDigit() }
        if let transcript { Label("\(transcript.segments.count) 段发言", systemImage: "waveform") }
    }

    private var scopeControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let scope {
                Label(scope.label, systemImage: "scissors").font(.subheadline).foregroundStyle(Theme.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack { scopeButtons }
                VStack(alignment: .leading) { scopeButtons }
            }
        }.buttonStyle(.bordered)
    }

    @ViewBuilder private var scopeButtons: some View {
        Button {
            Task { await openScopePicker() }
        } label: {
            if loadingScope { ProgressView("读取时长…") }
            else { Label("选段分析", systemImage: "scissors") }
        }.disabled(processing || loadingScope || sending).accessibilityIdentifier("open-scope-picker")
        if scope != nil { Button("查看整场分析") { selectScope(nil) }.disabled(processing || sending) }
    }

    private var notesActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack { editNotesButton; Spacer(minLength: 8); deliveryAction }
            VStack(alignment: .leading) { editNotesButton; deliveryAction }
        }.buttonStyle(.bordered)
    }

    private var editNotesButton: some View {
        Button("编辑纪要", systemImage: "pencil") { editingNotes = true }.disabled(processing || sending)
    }

    private func selectScope(_ value: RecordingScope?) {
        scope = value
        if let value { RecordingStore.migrateAnalysis(for: recording, in: folder, scope: value) }
        UserDefaults.standard.set(value.flatMap { try? AnalysisAPI.encoder.encode($0) }, forKey: "analysis-scope-" + recordingKey)
        transcript = RecordingStore.readAnalysis(for: cacheKey)
        sent = FeishuWorkflow.load()?.delivered(cacheKey) == true
        status = nil
        if let transcript { updateDuration(from: transcript) }
    }

    private func updateDuration(from transcript: Transcript) {
        let milliseconds = origin?.durationMs ?? transcript.scope?.sourceDurationMs ?? transcript.durationMs
        duration = player?.duration ?? Double(milliseconds) / 1000
    }

    @MainActor private func openScopePicker() async {
        guard !loadingScope, !processing else { return }
        loadingScope = true
        defer { loadingScope = false }
        let request = playbackRequest
        do {
            if origin == nil {
                let item = recording
                let directory = folder
                let milliseconds = try await Task.detached { try RecordingStore.durationMs(of: item, in: directory) }.value
                guard request == playbackRequest else { return }
                origin = RecordingStore.Origin(startedAt: nil, durationMs: milliseconds, bookmarks: [])
            }
            guard let origin, origin.durationMs > 0 else { throw AppIssue("这条录音没有可选时段。") }
            if duration == 0 { duration = Double(origin.durationMs) / 1000 }
            player?.pause()
            playing = false
            scopePreviewIssue = nil
            pickingScope = true
        } catch { if request == playbackRequest { status = "无法读取录音时长，请检查 WAV 文件。" } }
    }

    private func stopScopePreview() {
        if preparing { playbackRequest = UUID() }
        guard previewEnd != nil else { return }
        previewEnd = nil
        player?.pause()
        playing = false
    }

    @ViewBuilder private var deliveryAction: some View {
        if let config = FeishuWorkflow.load() {
            ViewThatFits(in: .horizontal) {
                HStack { deliveryButtons(config) }
                VStack(alignment: .leading) { deliveryButtons(config) }
            }
        } else {
            NavigationLink("配置飞书") { FeishuSettings() }
        }
    }

    @ViewBuilder private func deliveryButtons(_ config: FeishuWorkflow) -> some View {
        if sent, let table = config.table { Link("查看飞书台账", destination: table) }
        let title = sent ? (config.direct == nil ? "再次发送" : "更新飞书") : "发送飞书"
        Button(sending ? "正在发送…" : title, systemImage: "paperplane") { confirmingDelivery = true }
            .disabled(sending || processing).accessibilityIdentifier("send-feishu")
    }

    @MainActor private func sendMeeting() async {
        guard !sending, let transcript, let config = FeishuWorkflow.load() else { return }
        sending = true
        defer { sending = false }
        do {
            try await config.submit(MeetingDelivery(title: meetingTitle, originalID: cacheKey,
                                                     startedAt: origin?.startedAt, transcript: transcript))
            sent = true
            status = config.direct == nil ? "飞书工作流已接收，请在台账查看写入结果。" : "完整结果已写入飞书台账。"
        } catch { status = error.localizedDescription }
    }

    private func saveNotes(_ notes: Notes) {
        guard var saved = transcript else { return }
        saved.notes = notes
        do {
            try RecordingStore.saveAnalysis(saved, for: cacheKey)
            transcript = saved
        } catch { status = error.localizedDescription }
    }

    private func analyzeButton(_ label: String) -> some View {
        Button(action: startAnalysis) {
            Label(label, systemImage: "text.document").frame(maxWidth: .infinity)
        }
            .buttonStyle(.borderedProminent).controlSize(.large).disabled(processing)
            .accessibilityIdentifier("analyze-recording")
    }

    private func fees(_ transcript: Transcript) -> some View {
        let summaries = transcript.summaryCosts ?? []
        let costs = [transcript.transcriptionCost].compactMap { $0 } + summaries
        let total = costs.reduce(Decimal.zero) { $0 + $1.amount }
        let upper = costs.reduce(Decimal.zero) { $0 + $1.upperAmount }
        let incomplete = transcript.transcriptionCost == nil || (transcript.notes != nil && summaries.isEmpty)
        return DisclosureGroup {
            VStack(alignment: .leading, spacing: 12) {
                if let cost = transcript.transcriptionCost { feeRows("百炼转写", cost: cost) }
                else { Text("百炼转写 · 暂无用量明细").foregroundStyle(Theme.muted) }
                ForEach(Array(summaries.enumerated()), id: \.offset) { index, cost in
                    feeRows(summaries.count == 1 ? "DeepSeek 摘要" : "DeepSeek 摘要 · 第 \(index + 1) 次", cost: cost)
                }
                if summaries.isEmpty {
                    Text(transcript.notes == nil ? "DeepSeek 摘要 · 暂无费用明细" : "DeepSeek 摘要 · 暂无用量明细")
                        .foregroundStyle(Theme.muted)
                }
                Text("按实际 Token 用量和公开价估算。优惠与实扣金额以平台账单为准。")
                    .font(.caption).foregroundStyle(Theme.muted)
            }.font(.subheadline).padding(.top, 8)
        } label: {
            Text(costs.isEmpty ? "费用明细 · 暂无用量" : "\(incomplete ? "已知费用估算" : "费用估算") · \(money(total, upper: upper))")
                .font(.subheadline.bold())
        }.accessibilityIdentifier("analysis-cost")
    }

    private func feeRows(_ title: String, cost: ModelCost) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title, value: money(cost.amount, upper: cost.upperAmount))
                .fontWeight(.semibold)
            Text("\(cost.model) · \(cost.tariff)").font(.caption).foregroundStyle(Theme.muted)
            ForEach(Array(cost.lines.enumerated()), id: \.offset) { _, line in
                Text("\(line.label) \(line.tokens.formatted()) Token × \(money(line.pricePerMillion, upper: line.upperPricePerMillion, digits: 3)) / 百万")
                    .font(.caption).foregroundStyle(Theme.muted)
            }
        }
    }

    private func money(_ amount: Decimal, upper: Decimal? = nil, digits: Int = 8) -> String {
        let format = Decimal.FormatStyle.number.precision(.fractionLength(0...digits))
        let low = "¥" + amount.formatted(format)
        guard let upper, upper != amount else { return low }
        return low + "–¥" + upper.formatted(format)
    }

    private func timeline(_ transcript: Transcript) -> some View {
        let segments = transcript.segments
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = !query.isEmpty || speaker != nil
        let ranges = bookmarkRanges
        let cues = bookmarkCues(in: transcript)
        let matches = segments.indices.filter { index in
            let segment = segments[index]
            return (speaker == nil || segment.speakerId == speaker)
                && (query.isEmpty || segment.text.localizedCaseInsensitiveContains(query))
        }
        return VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack { searchField; speakerMenu }
                VStack(alignment: .leading) { searchField; speakerMenu }
            }
            Text(matches.isEmpty ? (segments.isEmpty ? "未识别到语音" : "没有匹配的发言") : "\(matches.count) 段发言")
                .font(.subheadline).foregroundStyle(Theme.muted).accessibilityIdentifier("match-count")
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(matches, id: \.self) { index in
                    let segment = segments[index]
                    bookmarkCues(cues[index] ?? [])
                    HStack(alignment: .top, spacing: 14) {
                        if let start = segment.startMs { timeButton(start) }
                        VStack(alignment: .leading, spacing: 5) {
                            if let id = segment.speakerId {
                                Text("说话人 \(id + 1)").font(.subheadline).foregroundStyle(Theme.muted)
                            }
                            Text(highlight(segment.text, query: query)).foregroundStyle(Theme.ink).lineSpacing(3)
                        }
                    }
                    .padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(alignment: .leading) {
                        if let start = segment.startMs,
                           ranges.contains(where: { start < $0.upperBound && (segment.endMs ?? start) >= $0.lowerBound }) {
                            RoundedRectangle(cornerRadius: 8).fill(Theme.signalWash).padding(.horizontal, -5)
                        }
                    }
                    Divider()
                }
                if !filtering { bookmarkCues(cues[segments.count] ?? []) }
            }
        }
    }

    private func bookmarkIsInTranscript(_ milliseconds: Int, _ transcript: Transcript) -> Bool {
        guard let selection = transcript.scope ?? scope else { return true }
        return selection.ranges.contains {
            $0.contains(milliseconds) || (milliseconds == selection.sourceDurationMs && $0.upperBound == milliseconds)
        }
    }

    private func bookmarkCues(in transcript: Transcript) -> [Int: [Int]] {
        var remaining = bookmarks.filter { bookmarkIsInTranscript($0, transcript) }[...]
        var rows: [Int: [Int]] = [:]
        for (index, segment) in transcript.segments.enumerated() {
            guard let mark = remaining.first else { break }
            guard let start = segment.startMs, mark <= max(start, segment.endMs ?? start) else { continue }
            let cues = remaining.prefix { $0 <= max(start, segment.endMs ?? start) }
            rows[index] = Array(cues)
            remaining = remaining.dropFirst(cues.count)
        }
        if !remaining.isEmpty { rows[transcript.segments.count] = Array(remaining) }
        return rows
    }

    private func bookmarkCues(_ positions: [Int]) -> some View {
        ForEach(positions, id: \.self) { milliseconds in
            Button { openBookmark(milliseconds, showSubtitle: false) } label: {
                Label("书签 \(time(Double(milliseconds) / 1000, precision: true))", systemImage: "bookmark.fill")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 10).frame(minHeight: 44)
            }
            .buttonStyle(.plain).foregroundStyle(Theme.signal)
            .accessibilityHint("从书签播放原音")
            .accessibilityIdentifier("subtitle-bookmark-\(milliseconds)")
            .id(BookmarkAnchor(milliseconds: milliseconds))
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted).accessibilityHidden(true)
            TextField("搜索转写内容", text: $search).focused($searchFocused)
                .accessibilityIdentifier("transcript-search")
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(Theme.muted).accessibilityLabel("清除搜索")
            }
        }.padding(.horizontal, 12).frame(minHeight: 44)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var speakerMenu: some View {
        if !speakers.isEmpty {
            Picker("筛选说话人", selection: $speaker) {
                Text("全部说话人").tag(nil as Int?)
                ForEach(speakers, id: \.self) { id in Text("说话人 \(id + 1)").tag(Optional(id)) }
            }.pickerStyle(.menu).accessibilityIdentifier("speaker-filter")
        }
    }

    private func notesPage(_ notes: Notes, segments: [SpeechSegment]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("摘要").font(.title3.bold())
            Text(notes.summary).lineSpacing(4)
            if !notes.keyPoints.isEmpty {
                Text("关键结论").font(.title3.bold()).padding(.top, 8)
                ForEach(notes.keyPoints.indices, id: \.self) { index in Text("• \(notes.keyPoints[index])") }
            }
            if let decisions = notes.decisions, !decisions.isEmpty {
                Text("会议决定").font(.title3.bold()).padding(.top, 8)
                ForEach(decisions.indices, id: \.self) { index in
                    let decision = decisions[index]
                    Text(decision.text).font(.headline)
                    if let origin = decision.segmentIndex, segments.indices.contains(origin), let start = segments[origin].startMs {
                        timeButton(start, title: "播放原句")
                    }
                }
            }
            Text("待办").font(.title3.bold()).padding(.top, 8)
            if notes.todos.isEmpty { Text("录音里没有明确待办。").foregroundStyle(Theme.muted) }
            ForEach(notes.todos.indices, id: \.self) { index in
                let todo = notes.todos[index]
                Text(todo.task).font(.headline)
                if !todo.owner.isEmpty { Text("负责人  \(todo.owner)").font(.subheadline).foregroundStyle(Theme.muted) }
                if !todo.due.isEmpty { Text("期限  \(todo.due)").font(.subheadline).foregroundStyle(Theme.muted) }
                if let origin = todo.segmentIndex, segments.indices.contains(origin), let start = segments[origin].startMs {
                    timeButton(start, title: "播放原句")
                }
                Divider()
            }
        }.foregroundStyle(Theme.ink)
    }

    private func timeButton(_ milliseconds: Int, title: String? = nil) -> some View {
        let marker = time(Double(milliseconds) / 1000, precision: true)
        return Button {
            Task { await play(at: Double(milliseconds) / 1000) }
        } label: {
            Label(title.map { "\(marker)  \($0)" } ?? marker, systemImage: "play.fill")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 10).frame(minHeight: 44).background(Theme.mint, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain).foregroundStyle(Theme.green)
        .accessibilityLabel("从 \(marker) 播放\(title == nil ? "" : "原句")")
        .accessibilityIdentifier("play-\(milliseconds)")
    }

    private var transport: some View {
        HStack(spacing: 14) {
            Button {
                if playing { player?.pause(); playing = false }
                else { Task { await play(at: position >= duration ? 0 : position) } }
            } label: {
                Group {
                    if preparing { ProgressView().tint(Theme.ink) }
                    else { Image(systemName: playing ? "pause.fill" : "play.fill").font(.headline) }
                }.frame(width: 48, height: 48).background(Theme.mint, in: Circle())
            }.buttonStyle(.plain).foregroundStyle(Theme.ink)
                .disabled(preparing).accessibilityLabel(playing ? "暂停" : "播放原音")
                .accessibilityIdentifier("play-toggle")
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(duration > 0 ? "\(time(position)) / \(time(duration))" : "原音")
                        .font(.footnote.monospacedDigit()).accessibilityIdentifier("player-time")
                    if !bookmarks.isEmpty {
                        Spacer(minLength: 4)
                        Menu {
                            ForEach(bookmarks, id: \.self) { milliseconds in
                                Button("书签 \(time(Double(milliseconds) / 1000, precision: true))", systemImage: "bookmark") {
                                    openBookmark(milliseconds, showSubtitle: true)
                                }
                            }
                        } label: {
                            Label("书签 \(bookmarks.count)", systemImage: "bookmark.fill")
                                .font(.caption.weight(.semibold)).frame(minHeight: 36)
                                .foregroundStyle(Color(red: 1, green: 0.76, blue: 0.61))
                        }.accessibilityIdentifier("player-bookmarks")
                    }
                }
                Slider(value: $position, in: 0...(duration > 0 ? duration : 1)) { moving in
                    dragging = moving
                    if !moving { player?.currentTime = position }
                }
                .disabled(duration <= 0).tint(Theme.mint).accessibilityLabel("录音播放进度")
                if !bookmarks.isEmpty && duration > 0 { bookmarkTrack }
                Toggle(isOn: $skipSilence) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("跳过空白").font(.footnote.weight(.semibold))
                        if skipSilence, let notice = silenceNotice {
                            Text(notice).font(.caption)
                        }
                    }
                }
                .tint(.green).frame(minHeight: 44)
                .accessibilityIdentifier("skip-silence")
            }
        }.padding(.horizontal, 18).padding(.vertical, 9)
            .foregroundStyle(Theme.mint).background(Theme.green)
    }

    private var silenceNotice: String? {
        if localAudio == nil { return "开始播放后识别" }
        if silenceScanFailed { return "无法识别空白，可关闭后重试" }
        guard let silenceGaps else { return "正在识别空白…" }
        return silenceGaps.isEmpty ? "未发现可跳过的长空白" : nil
    }

    @MainActor private func scanSilence(at url: URL) async {
        silenceScanFailed = false
        let scan = Task.detached(priority: .utility) { try PlaybackSilence.scan(url) }
        do {
            let ranges = try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
            if !Task.isCancelled, silenceScanURL == url { silenceGaps = ranges }
        } catch {
            if !Task.isCancelled, silenceScanURL == url { silenceScanFailed = true }
        }
    }

    private var bookmarkTrack: some View {
        let positions = bookmarks
        let ranges = bookmarkRanges
        let fullLength = max(duration * 1000, 1)
        let color = Color(red: 1, green: 0.61, blue: 0.40)
        return GeometryReader { geometry in
            Canvas { context, size in
                func x(_ milliseconds: Int) -> CGFloat {
                    size.width * min(Double(milliseconds) / fullLength, 1)
                }
                let middle = size.height / 2
                for range in ranges {
                    let start = x(range.lowerBound)
                    let rect = CGRect(x: start, y: middle - 2, width: max(1, x(range.upperBound) - start), height: 4)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(color.opacity(0.52)))
                }
                for milliseconds in positions {
                    let tick = CGRect(x: x(milliseconds) - 1.5, y: middle - 5, width: 3, height: 10)
                    context.fill(Path(roundedRect: tick, cornerRadius: 1.5), with: .color(color))
                }
            }
            .contentShape(.rect)
            .gesture(SpatialTapGesture().onEnded { value in
                guard geometry.size.width > 0 else { return }
                let target = Double(value.location.x / geometry.size.width) * fullLength
                if let closest = positions.min(by: { abs(Double($0) - target) < abs(Double($1) - target) }) {
                    openBookmark(closest, showSubtitle: true)
                }
            })
        }.frame(height: 23).padding(.horizontal, 9).accessibilityHidden(true)
    }

    private func openBookmark(_ milliseconds: Int, showSubtitle: Bool) {
        if showSubtitle, let transcript, bookmarkIsInTranscript(milliseconds, transcript) {
            tab = 0
            searchFocused = false
            search = ""
            speaker = nil
            bookmarkJump = BookmarkJump(anchor: BookmarkAnchor(milliseconds: milliseconds))
        }
        Task { await play(at: Double(milliseconds) / 1000) }
    }

    @MainActor private func startAnalysis() {
        guard !processing else { return }
        guard let analysis = AnalysisAPI.load() else {
            status = "请先在右上角连接分析服务。"
            return
        }
        status = nil
        // The task belongs to the recording, so leaving this view does not cancel it.
        let selected = scope
        Task { _ = try? await analysis.analyze(recording, in: folder, scope: selected, mayUpload: { true }) }
    }

    @MainActor private func play(at start: Double, until end: Double? = nil) async {
        guard !preparing else { return }
        preparing = true
        defer { preparing = false }
        if end != nil { scopePreviewIssue = nil }
        let request = playbackRequest
        do {
            if player == nil {
                let staged = try await stageAudio()
                guard playbackRequest == request else {
                    try? FileManager.default.removeItem(at: staged)
                    return
                }
                do {
                    player = try AVAudioPlayer(contentsOf: staged)
                    localAudio = staged
                } catch {
                    try? FileManager.default.removeItem(at: staged)
                    throw error
                }
            }
            guard let player, end == nil || pickingScope else { return }
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            duration = player.duration
            position = min(max(0, start), max(0, duration - 0.001))
            player.currentTime = position
            playing = player.play()
            previewEnd = playing ? end : nil
            if !playing {
                if end != nil { scopePreviewIssue = "无法试听这段录音。" }
                else { status = "无法播放这条录音。" }
            }
        } catch {
            if end != nil { scopePreviewIssue = "无法试听，请检查 WAV 文件。" }
            else { status = "无法播放原音，请检查 WAV 文件。" }
        }
    }

    private func stageAudio() async throws -> URL {
        let item = recording
        let directory = folder
        return try await Task.detached { try RecordingStore.stage(item, in: directory) }.value
    }

    private func highlight(_ value: String, query: String) -> AttributedString {
        guard !query.isEmpty else { return AttributedString(value) }
        var result = AttributedString()
        var remainder = value[...]
        while let match = remainder.range(of: query, options: .caseInsensitive) {
            result += AttributedString(String(remainder[..<match.lowerBound]))
            var hit = AttributedString(String(remainder[match]))
            hit.backgroundColor = Color(red: 0.98, green: 0.90, blue: 0.63)
            result += hit
            remainder = remainder[match.upperBound...]
        }
        return result + AttributedString(String(remainder))
    }

    private func time(_ value: Double, precision: Bool = false) -> String {
        let milliseconds = Int(max(value, 0) * 1000)
        let seconds = milliseconds / 1000
        let clock = seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
        return precision ? "\(clock).\(milliseconds % 1000 / 100)" : clock
    }
}

private struct MeetingNotesEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Notes
    @State private var decisions: [Decision]
    let save: (Notes) -> Void

    init(notes: Notes, save: @escaping (Notes) -> Void) {
        _draft = State(initialValue: notes)
        _decisions = State(initialValue: notes.decisions ?? [])
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("摘要") { TextField("摘要", text: $draft.summary, axis: .vertical) }
                Section("会议决定") {
                    ForEach(decisions.indices, id: \.self) { index in
                        TextField("决定", text: $decisions[index].text, axis: .vertical)
                    }.onDelete { decisions.remove(atOffsets: $0) }
                }
                Section("待办") {
                    ForEach(draft.todos.indices, id: \.self) { index in
                        TextField("待办", text: $draft.todos[index].task, axis: .vertical)
                        TextField("负责人", text: $draft.todos[index].owner)
                        TextField("期限", text: $draft.todos[index].due)
                    }.onDelete { draft.todos.remove(atOffsets: $0) }
                }
            }
            .navigationTitle("编辑会议纪要")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        draft.decisions = decisions.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        draft.todos.removeAll { $0.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        save(draft)
                        dismiss()
                    }
                }
            }
        }
    }
}
