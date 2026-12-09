import AVFoundation
import Combine
import SwiftUI

struct PhoneRecordingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @ScaledMetric(relativeTo: .largeTitle) private var timerSize = 70.0
    @State private var recorder: AVAudioRecorder?
    @State private var startTime: TimeInterval = 0
    @State private var elapsed = 0
    @State private var level = 0.0
    @State private var opening = false
    @State private var visible = false
    @State private var status = "准备录音"
    @State private var result: Recording?
    @State private var showResult = false
    private let timer = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Image(systemName: "mic.fill")
                    .font(.title2.weight(.semibold)).frame(width: 56, height: 56)
                    .foregroundStyle(Theme.signal).background(Theme.signalWash, in: Circle())
                    .accessibilityHidden(true)
                Text(status).font(.headline).multilineTextAlignment(.center)
                    .foregroundStyle(recorder == nil ? Theme.ink : Theme.signal)
                Text(String(format: "%02d:%02d", elapsed / 60, elapsed % 60))
                    .font(.system(size: timerSize, weight: .medium)).monospacedDigit()
                    .foregroundStyle(Theme.ink).lineLimit(1).minimumScaleFactor(0.45)
                    .accessibilityLabel("已录制 \(elapsed / 60) 分 \(elapsed % 60) 秒")
                AudioLevel(level: level, active: recorder != nil).frame(height: 28)
            }
            .padding(20).padding(.vertical, 16).frame(maxWidth: .infinity)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24))
            .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(Theme.line).allowsHitTesting(false) }
            .padding(18).padding(.top, 12)
        }
        .background(Theme.paper)
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        .navigationTitle("手机录音").navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showResult) {
            if let result { RecordingDetail(recording: result, folder: RecordingStore.phoneFolder, analyzeOnOpen: true) }
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            save(andAnalyze: false, stay: true)
        }
        .onChange(of: scene) { _, state in
            if state == .background { save(andAnalyze: false, stay: true) }
        }
        .onReceive(timer) { _ in
            guard let recorder else { return }
            elapsed = Int(ProcessInfo.processInfo.systemUptime - startTime)
            recorder.updateMeters()
            level = max(0, min(1, (Double(recorder.averagePower(forChannel: 0)) + 55) / 55))
            if !recorder.isRecording { save(andAnalyze: false, stay: true) }
        }
    }

    private var controls: some View {
        VStack(spacing: 9) {
            if recorder == nil {
                action(opening ? "正在打开麦克风…" : "开始录音", icon: "mic.fill") { Task { await start() } }
                    .buttonStyle(.borderedProminent).tint(Theme.signal)
                    .disabled(opening).accessibilityIdentifier("start-recording")
                Text("录音保存在这部手机上。")
                    .font(.footnote).foregroundStyle(Theme.muted)
            } else {
                action("结束并保存", icon: "stop.fill") { save(andAnalyze: false, stay: false) }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("save-recording")
                action("结束并分析", icon: "text.document") { save(andAnalyze: true, stay: false) }
                    .buttonStyle(.bordered).accessibilityIdentifier("save-and-analyze")
                Text("分析会上传音频至转写服务，并用转写结果生成纪要。")
                    .font(.footnote).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            }
        }
        .controlSize(.large).padding(.horizontal, 18).padding(.vertical, 12)
        .frame(maxWidth: .infinity).background(Theme.paper)
    }

    private func action(_ title: String, icon: String, run: @escaping () -> Void) -> some View {
        Button(action: run) { Label(title, systemImage: icon).frame(maxWidth: .infinity) }
    }

    @MainActor private func start() async {
        guard !opening, recorder == nil else { return }
        opening = true
        defer { opening = false }
        guard await AVAudioApplication.requestRecordPermission() else {
            status = "请在系统设置允许麦克风权限后再录音。"
            return
        }
        guard visible, scene == .active else { return }
        let session = AVAudioSession.sharedInstance()
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        do {
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let input = try AVAudioRecorder(url: staging, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsFloatKey: false
            ])
            input.isMeteringEnabled = true
            guard input.record(forDuration: 7200) else { throw AppIssue("麦克风无法开始录音。") }
            elapsed = 0
            startTime = ProcessInfo.processInfo.systemUptime
            status = "正在录音"
            recorder = input
        } catch {
            try? FileManager.default.removeItem(at: staging)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            status = "无法打开麦克风，请重试。"
        }
    }

    @MainActor private func save(andAnalyze: Bool, stay: Bool) {
        guard let input = recorder else { return }
        recorder = nil
        level = 0
        input.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        do {
            guard try AVAudioFile(forReading: input.url).length > 0 else { throw AppIssue("没有录到音频。") }
            let folder = RecordingStore.phoneFolder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH-mm-ss.SSS"
            let date = formatter.string(from: Date())
            let destination = folder.appendingPathComponent("手机录音 \(date).wav")
            try FileManager.default.moveItem(at: input.url, to: destination)
            guard let saved = RecordingStore.recording(at: destination) else { throw AppIssue("录音目录暂不可读。") }
            status = "录音已保存"
            if andAnalyze {
                result = saved
                showResult = true
            } else if !stay { dismiss() }
        } catch {
            status = "无法保存录音，请重试。"
            try? FileManager.default.removeItem(at: input.url)
        }
    }
}
