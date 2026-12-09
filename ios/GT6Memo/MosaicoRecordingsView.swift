import SwiftUI
import VisionKit

struct MosaicoRecordingsView: View {
    @State private var pairing = MosaicoPairing.load()
    @State private var pending: MosaicoPairing?
    @State private var recordings: [MosaicoAudio] = []
    @State private var scanning = false
    @State private var manual = false
    @State private var manualCode = ""
    @State private var busy = false
    @State private var message: String?
    @State private var deletion: MosaicoAudio?
    @State private var opened: Recording?
    @State private var analyzeOnOpen = false
    @State private var showRecording = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 9) {
                    Label("Mosaico 声笺", systemImage: "waveform").font(.title2.bold()).foregroundStyle(Theme.ink)
                    if pairing == nil {
                        Text("在声笺打开「连接」，扫描设备屏幕上的二维码。").foregroundStyle(Theme.muted)
                    } else {
                        Text("\(recordings.count) 条设备录音").foregroundStyle(Theme.muted)
                    }
                    if let message { Text(message).font(.footnote).foregroundStyle(Theme.muted) }
                    if busy { ProgressView().accessibilityLabel("正在处理设备录音") }
                    if pending != nil {
                        Button("连接声笺") { Task { await refresh(pair: pending) } }.buttonStyle(.borderedProminent)
                    } else if pairing == nil {
                        Button("扫描二维码", systemImage: "qrcode.viewfinder") { startScanner() }.buttonStyle(.borderedProminent)
                    }
                }.padding(.vertical, 6)
            }.listRowBackground(Theme.paper)

            if pairing != nil, recordings.isEmpty, !busy, message == nil {
                Section { Text("设备还没有录音").foregroundStyle(Theme.muted) }.listRowBackground(Theme.paper)
            }
            if let pairing, !recordings.isEmpty {
                Section("设备上的录音") {
                    ForEach(recordings) { item in row(item, library: MosaicoLibrary(pairing: pairing)) }
                }
            }
        }
        .scrollContentBackground(.hidden).background(Theme.paper)
        .navigationTitle("Mosaico 录音").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu("设备操作", systemImage: "ellipsis.circle") {
                Button("重新扫码", systemImage: "qrcode.viewfinder") { startScanner() }
                Button("粘贴连接内容", systemImage: "doc.on.clipboard") { manual = true }
                if pairing != nil {
                    Button("刷新录音", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    Button("解除关联", systemImage: "link.badge.minus") { unpair() }
                }
            }.disabled(busy)
        }
        .refreshable { await refresh() }
        .task { await refresh() }
        .sheet(isPresented: $scanning) {
            NavigationStack {
                MosaicoQRScanner { content in
                    scanning = false
                    receive(content)
                } onFailure: {
                    scanning = false
                    manual = true
                }
                .navigationTitle("对准设备上的二维码").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("关闭") { scanning = false } }
                .ignoresSafeArea(edges: .bottom)
            }
        }
        .alert("连接声笺", isPresented: $manual) {
            TextField("二维码内容", text: $manualCode).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("连接") { let code = manualCode; manualCode = ""; receive(code) }
            Button("取消", role: .cancel) { manualCode = "" }
        }
        .confirmationDialog("删除设备原件", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { item in
            Button("删除「\(item.title)」", role: .destructive) { Task { await delete(item) } }
        } message: { _ in
            Text("已导入 iPhone 的录音副本会保留。")
        }
        .navigationDestination(isPresented: $showRecording) {
            if let opened { RecordingDetail(recording: opened, folder: RecordingStore.mosaicoFolder, analyzeOnOpen: analyzeOnOpen) }
        }
    }

    private func row(_ item: MosaicoAudio, library: MosaicoLibrary) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform").foregroundStyle(Theme.green).frame(width: 35, height: 35)
                .background(Theme.mint, in: Circle()).accessibilityHidden(true)
            Button {
                Task { await open(item, in: library, analyze: false) }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).font(.headline).foregroundStyle(Theme.ink)
                    let size = ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file)
                    Text(library.imported(item) == nil ? size : "\(size) · 已导入").font(.caption).foregroundStyle(Theme.muted)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Menu {
                Button("导入并分析", systemImage: "sparkles") { Task { await open(item, in: library, analyze: true) } }
                Button("删除设备原件", systemImage: "trash", role: .destructive) { deletion = item }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }.accessibilityLabel("录音操作")
        }.disabled(busy).listRowBackground(Theme.paper)
    }

    private func startScanner() {
        if DataScannerViewController.isSupported && DataScannerViewController.isAvailable { scanning = true }
        else { manual = true }
    }

    private func receive(_ code: String) {
        do {
            let parsed = try MosaicoPairing(code: code)
            pending = parsed
            Task { await refresh(pair: parsed) }
        } catch { message = error.localizedDescription }
    }

    @MainActor private func refresh(pair: MosaicoPairing? = nil) async {
        guard !busy, let candidate = pair ?? pairing else { return }
        busy = true
        message = "正在连接声笺…"
        defer { busy = false }
        do {
            let files = try await MosaicoLibrary(pairing: candidate).recordings()
            if pair != nil { try candidate.save(); pairing = candidate; pending = nil }
            recordings = files
            message = nil
        } catch { message = connectionMessage(error) }
    }

    @MainActor private func open(_ item: MosaicoAudio, in library: MosaicoLibrary, analyze: Bool) async {
        guard !busy else { return }
        busy = true
        message = "正在导入录音…"
        defer { busy = false }
        do {
            opened = try await library.download(item)
            analyzeOnOpen = analyze
            showRecording = true
            message = nil
        } catch { message = connectionMessage(error) }
    }

    @MainActor private func delete(_ item: MosaicoAudio) async {
        guard !busy, let pairing else { return }
        busy = true
        defer { busy = false }
        do {
            try await MosaicoLibrary(pairing: pairing).delete(item)
            recordings.removeAll { $0.id == item.id }
            message = nil
        } catch { message = connectionMessage(error) }
    }

    private func unpair() {
        do {
            try MosaicoPairing.remove()
            pairing = nil
            pending = nil
            recordings = []
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func connectionMessage(_ error: Error) -> String {
        if let network = error as? URLError {
            if [.serverCertificateUntrusted, .secureConnectionFailed, .serverCertificateHasUnknownRoot].contains(network.code) {
                return "设备身份校验失败，请重新扫描声笺上的二维码。"
            }
            return "无法连接声笺。请确认两台设备在同一 Wi-Fi，并允许 App 访问本地网络。"
        }
        return error.localizedDescription
    }
}

private struct MosaicoQRScanner: UIViewControllerRepresentable {
    let onRead: (String) -> Void
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onRead: onRead) }

    func makeUIViewController(context: Context) -> ScannerHost {
        let host = ScannerHost(onFailure: onFailure)
        host.scanner.delegate = context.coordinator
        return host
    }

    func updateUIViewController(_ controller: ScannerHost, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onRead: (String) -> Void
        private var finished = false
        init(onRead: @escaping (String) -> Void) { self.onRead = onRead }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems where !finished {
                guard let value = code.payloadStringValue, value.hasPrefix("mosaico-rec://pair?") else { continue }
                finished = true
                scanner.stopScanning()
                onRead(value)
            }
        }
    }

    final class ScannerHost: UIViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                qualityLevel: .balanced, recognizesMultipleItems: false,
                                                isHighFrameRateTrackingEnabled: true, isHighlightingEnabled: true)
        let onFailure: () -> Void

        init(onFailure: @escaping () -> Void) { self.onFailure = onFailure; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(scanner)
            scanner.view.frame = view.bounds
            scanner.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(scanner.view)
            scanner.didMove(toParent: self)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            do { try scanner.startScanning() } catch { onFailure() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            scanner.stopScanning()
            super.viewWillDisappear(animated)
        }
    }
}
