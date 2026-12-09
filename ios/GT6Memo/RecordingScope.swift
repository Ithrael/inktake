import AVFoundation
import CryptoKit
import SwiftUI

struct RecordingScope: Codable, Equatable {
    let ranges: [Range<Int>]
    let sourceDurationMs: Int

    var durationMs: Int { ranges.reduce(0) { $0 + $1.count } }
    var label: String {
        let selection = if ranges.count == 1, let range = ranges.first {
            Self.interval(range)
        } else {
            "\(ranges.count) 段选区"
        }
        return "\(selection) · 共 \(Self.time(durationMs))"
    }

    static func interval(_ range: Range<Int>) -> String {
        "\(time(range.lowerBound))–\(time(range.upperBound))"
    }

    init(ranges: [Range<Int>], sourceDurationMs: Int) throws {
        var merged: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let begin = max(0, range.lowerBound)
            let end = min(sourceDurationMs, range.upperBound)
            guard begin < end else { continue }
            if let previous = merged.last, begin <= previous.upperBound {
                merged[merged.count - 1] = previous.lowerBound..<max(previous.upperBound, end)
            } else {
                merged.append(begin..<end)
            }
        }
        guard !merged.isEmpty else { throw AppIssue("请选择录音里有效的时间范围。") }
        self.ranges = merged
        self.sourceDurationMs = sourceDurationMs
    }

    func key(_ base: String) -> String {
        let ranges = ranges.map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ",")
        let suffix = SHA256.hash(data: Data(ranges.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return base + "-" + suffix
    }

    func clip(from source: URL) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        let output = try AVAudioFile(forWriting: url, settings: input.fileFormat.settings,
                                     commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else {
            throw AppIssue("无法创建选段音频。")
        }
        do {
            for range in ranges {
                try Task.checkCancellation()
                let start = AVAudioFramePosition(Double(range.lowerBound) * format.sampleRate / 1000)
                let end = min(input.length, AVAudioFramePosition(Double(range.upperBound) * format.sampleRate / 1000))
                input.framePosition = start
                while input.framePosition < end {
                    try Task.checkCancellation()
                    try input.read(into: buffer, frameCount: AVAudioFrameCount(min(16384, end - input.framePosition)))
                    guard buffer.frameLength > 0 else { throw AppIssue("选段内的音频不完整。") }
                    try output.write(from: buffer)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return url
    }

    func originalTimes(_ segment: SpeechSegment) -> SpeechSegment {
        guard let start = segment.startMs else { return segment }
        var cursor = 0
        for range in ranges {
            let limit = cursor + range.count
            if start < limit {
                return SpeechSegment(text: segment.text, startMs: range.lowerBound + start - cursor,
                                     endMs: segment.endMs.map { range.lowerBound + min($0, limit) - cursor },
                                     speakerId: segment.speakerId)
            }
            cursor = limit
        }
        return SpeechSegment(text: segment.text, startMs: nil, endMs: nil, speakerId: segment.speakerId)
    }

    static func time(_ ms: Int) -> String {
        let seconds = max(0, ms) / 1000
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    static func bookmarkRange(at milliseconds: Int, durationMs: Int) -> Range<Int>? {
        guard durationMs > 0, (0...durationMs).contains(milliseconds) else { return nil }
        let before = min(milliseconds, 60_000)
        let after = min(durationMs - milliseconds, 60_000)
        return (milliseconds - before)..<(milliseconds + after)
    }

    static func milliseconds(_ text: String) -> Int? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard (2...3).contains(parts.count), numbers.count == parts.count,
              let first = numbers.first, (0...999).contains(first),
              numbers.dropFirst().allSatisfy({ (0..<60).contains($0) }) else { return nil }
        return numbers.reduce(0) { $0 * 60 + $1 } * 1000
    }
}

struct RecordingScopePicker: View {
    let durationMs: Int
    let bookmarks: [Int]
    let previewing: Bool
    let preparing: Bool
    let previewIssue: String?
    let preview: (Range<Int>) -> Void
    let stopPreview: () -> Void
    let submit: (RecordingScope) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var useBookmarks = false
    @State private var selection: Range<Int>?
    @State private var editingStart = true
    @State private var editingTime = false
    @State private var typedTime = ""
    @State private var invalidTime = false

    var initialRange: Range<Int>?

    private var manualRange: Range<Int> {
        if let selection { return selection }
        if let initialRange, initialRange.lowerBound >= 0, initialRange.upperBound <= durationMs,
           initialRange.count >= min(1_000, durationMs) { return initialRange }
        return 0..<durationMs
    }

    private var selected: RecordingScope? {
        let ranges = useBookmarks
            ? bookmarks.compactMap { RecordingScope.bookmarkRange(at: $0, durationMs: durationMs) }
            : [manualRange]
        return try? RecordingScope(ranges: ranges, sourceDurationMs: durationMs)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !bookmarks.isEmpty {
                        Picker("选取方式", selection: $useBookmarks) {
                            Text("拖动选段").tag(false)
                            Text("按书签").tag(true)
                        }.pickerStyle(.segmented)
                    }
                    if useBookmarks {
                        Text("每个书签前后各一分钟，重叠区间会合并。")
                            .font(.footnote).foregroundStyle(Theme.muted)
                        ForEach(selected?.ranges ?? [], id: \.self) { range in
                            Button(RecordingScope.interval(range), systemImage: "play.circle") { preview(range) }
                                .buttonStyle(.bordered).disabled(preparing)
                        }
                    } else {
                        rangeControls
                    }
                    if !useBookmarks || previewing {
                        Button(previewing ? "停止试听" : preparing ? "正在读取音频…" : "试听选段",
                               systemImage: previewing ? "stop.circle" : "play.circle") {
                            if previewing { stopPreview() }
                            else { preview(manualRange) }
                        }.buttonStyle(.bordered).disabled(preparing)
                            .accessibilityIdentifier("scope-preview")
                    }
                    if let previewIssue { Text(previewIssue).font(.footnote).foregroundStyle(Theme.signal) }
                }
                .padding(16)
            }
            .background(Theme.paper)
            .safeAreaInset(edge: .bottom, spacing: 0) { submitBar }
            .navigationTitle("选段分析")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .onChange(of: useBookmarks) { _, _ in stopPreview() }
            .alert(editingStart ? "调整开始时间" : "调整结束时间", isPresented: $editingTime) {
                TextField("时:分:秒", text: $typedTime).keyboardType(.numbersAndPunctuation)
                Button("取消", role: .cancel) {}
                Button("确定") { applyTime() }
            } message: {
                Text("输入时:分:秒，或分:秒。")
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.fraction(0.66), .large])
    }

    private var rangeControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { timeButton(start: true); Spacer(); timeButton(start: false) }
                VStack(alignment: .leading, spacing: 6) { timeButton(start: true); timeButton(start: false) }
            }
            RecordingRangeSlider(value: manualRange, durationMs: durationMs, adjust: adjust)
            Text(invalidTime ? "请填写选段范围内的有效时间。" : "拖动两端选段，点时间可精调。")
                .font(.footnote).foregroundStyle(invalidTime ? Theme.signal : Theme.muted)
        }
    }

    private func timeButton(start: Bool) -> some View {
        let time = RecordingScope.time(start ? manualRange.lowerBound : manualRange.upperBound)
        let label = start ? "开始" : "结束"
        return Button {
            editingStart = start
            typedTime = time
            editingTime = true
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.caption.weight(.medium)).foregroundStyle(Theme.muted)
                Label(time, systemImage: "pencil").font(.headline.monospacedDigit()).foregroundStyle(Theme.ink)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).accessibilityLabel("\(label)时间 \(time)")
            .accessibilityIdentifier(start ? "scope-start-time" : "scope-end-time")
    }

    private var submitBar: some View {
        let selected = self.selected
        return Button {
            guard let selected else { return }
            stopPreview()
            submit(selected)
            dismiss()
        } label: {
            VStack(spacing: 4) {
                Text(selected?.durationMs == durationMs ? "分析整段录音" : "分析所选时段")
                if let selected {
                    Text(selected.label).font(.footnote.monospacedDigit())
                }
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity)
            .padding(.vertical, 3)
        }
        .buttonStyle(.borderedProminent).controlSize(.large).disabled(selected == nil)
        .accessibilityIdentifier("scope-submit")
        .padding(12).background(Theme.paper)
    }

    private func adjust(_ milliseconds: Int, start: Bool) {
        let minimum = min(1_000, durationMs)
        let current = manualRange
        selection = start
            ? max(0, min(milliseconds, current.upperBound - minimum))..<current.upperBound
            : current.lowerBound..<min(durationMs, max(milliseconds, current.lowerBound + minimum))
        invalidTime = false
        stopPreview()
    }

    private func applyTime() {
        let minimum = min(1_000, durationMs)
        guard let time = RecordingScope.milliseconds(typedTime), (0...durationMs).contains(time),
              editingStart ? time <= manualRange.upperBound - minimum : time >= manualRange.lowerBound + minimum else {
            invalidTime = true
            return
        }
        adjust(time, start: editingStart)
    }
}

private struct RecordingRangeSlider: View {
    let value: Range<Int>
    let durationMs: Int
    let adjust: (Int, Bool) -> Void
    @State private var dragging: (start: Bool, offset: CGFloat)?

    var body: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 26
            let halfHandle: CGFloat = 13
            let width = max(1, geometry.size.width - 2 * inset)
            let lower = width * Double(value.lowerBound) / Double(durationMs)
            let upper = width * Double(value.upperBound) / Double(durationMs)
            let leftHandle = inset + lower - halfHandle
            let rightHandle = inset + upper + halfHandle
            let center = geometry.size.height / 2
            ZStack(alignment: .topLeading) {
                Capsule().fill(Theme.line).frame(width: width, height: 8)
                    .position(x: inset + width / 2, y: center).accessibilityHidden(true)
                Capsule().fill(Theme.green).frame(width: max(1, upper - lower), height: 8)
                    .position(x: inset + (lower + upper) / 2, y: center).accessibilityHidden(true)
                handle(start: true).position(x: leftHandle, y: center)
                handle(start: false).position(x: rightHandle, y: center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let touch = drag.startLocation.x
                let start = dragging?.start ?? (abs(touch - leftHandle) <= abs(touch - rightHandle))
                let handle = start ? leftHandle : rightHandle
                let edge = inset + (start ? lower : upper)
                let offset = dragging?.offset ?? (abs(touch - handle) <= 22 ? touch - edge : 0)
                dragging = (start, offset)
                let fraction = min(max(drag.location.x - inset - offset, 0), width) / width
                let milliseconds = fraction >= 1 ? durationMs : Int((fraction * Double(durationMs) / 1000).rounded()) * 1000
                adjust(milliseconds, start)
            }.onEnded { _ in dragging = nil })
        }.frame(height: 50)
    }

    private func handle(start: Bool) -> some View {
        let position = start ? value.lowerBound : value.upperBound
        return Image(systemName: "line.3.horizontal").rotationEffect(.degrees(90))
            .font(.caption.weight(.bold)).foregroundStyle(.white)
            .frame(width: 26, height: 36).background(Theme.green, in: RoundedRectangle(cornerRadius: 8))
            .frame(width: 44, height: 44).accessibilityLabel(start ? "选区起点" : "选区终点")
            .accessibilityValue(RecordingScope.time(position))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: adjust(position + 1_000, start)
                case .decrement: adjust(position - 1_000, start)
                @unknown default: break
                }
            }
    }
}
