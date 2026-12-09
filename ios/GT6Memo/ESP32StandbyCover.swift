import ImageIO
import PhotosUI
import SwiftUI

struct EpaperCover {
    static let width = 200
    static let height = 152
    static let byteCount = width * height / 8

    let bitmap: Data
    let image: CGImage

    init(bitmap: Data) throws {
        guard bitmap.count == Self.byteCount, let provider = CGDataProvider(data: bitmap as CFData),
              let image = CGImage(width: Self.width, height: Self.height, bitsPerComponent: 1, bitsPerPixel: 1,
                                  bytesPerRow: Self.width / 8, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { throw AppIssue("无法读取这张待机封面。") }
        self.bitmap = bitmap
        self.image = image
    }

    init(photo: Data) throws {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1200
        ]
        guard let source = CGImageSourceCreateWithData(photo as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw AppIssue("无法打开这张照片，请换一张。") }

        let width = Self.width, height = Self.height
        var gray = [UInt8](repeating: 255, count: width * height)
        try gray.withUnsafeMutableBytes { bytes in
            let space = CGColorSpaceCreateDeviceGray()
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { throw AppIssue("无法转换待机封面。") }
            let scale = max(Double(width) / Double(thumbnail.width), Double(height) / Double(thumbnail.height))
            let scaledWidth = Double(thumbnail.width) * scale
            let scaledHeight = Double(thumbnail.height) * scale
            context.interpolationQuality = .high
            context.draw(thumbnail, in: CGRect(x: (Double(width) - scaledWidth) / 2,
                                              y: (Double(height) - scaledHeight) / 2,
                                              width: scaledWidth, height: scaledHeight))
        }

        try self.init(bitmap: Self.monochrome(gray))
    }

    private static func monochrome(_ gray: [UInt8]) -> Data {
        var histogram = [Int](repeating: 0, count: 256)
        for value in gray { histogram[Int(value)] += 1 }
        let tail = gray.count / 50
        var black = 0, white = 255
        var darkCount = histogram[0], brightCount = histogram[255]
        // Limit the stretch so a mostly flat photo keeps its original brightness.
        while black < 40, darkCount < tail {
            black += 1
            darkCount += histogram[black]
        }
        while white > 215, brightCount < tail {
            white -= 1
            brightCount += histogram[white]
        }
        let tones = gray.map { min(255, max(0, (Int($0) - black) * 255 / (white - black))) }
        let stride = width + 4
        // Padding absorbs diffusion that would otherwise cross the image edges.
        var pixels = [Int](repeating: 0, count: stride * (height + 2))
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                let tone = tones[index]
                var sharpened = tone
                if x > 0, x < width - 1, y > 0, y < height - 1 {
                    let neighbors = tones[index - 1] + tones[index + 1] + tones[index - width] + tones[index + width]
                    let edge = (4 * tone - neighbors) * 3 / 16
                    sharpened += max(-26, min(26, edge))
                }
                pixels[y * stride + x + 2] = min(255, max(0, sharpened))
            }
        }

        // Serpentine Atkinson diffusion avoids a repeating grid over small details.
        var bitmap = [UInt8](repeating: 0, count: byteCount)
        for y in 0..<height {
            let step = y.isMultiple(of: 2) ? 1 : -1
            for column in 0..<width {
                let x = step == 1 ? column : width - 1 - column
                let index = y * stride + x + 2
                let value = min(255, max(0, pixels[index]))
                let level = value >= 128 ? 255 : 0
                if level == 255 {
                    bitmap[(y * width + x) / 8] |= 0x80 >> (x % 8)
                }
                let error = (value - level) / 8
                pixels[index + step] += error
                pixels[index + 2 * step] += error
                let nextRow = index + stride
                pixels[nextRow - 1] += error
                pixels[nextRow] += error
                pixels[nextRow + 1] += error
                pixels[nextRow + stride] += error
            }
        }
        return Data(bitmap)
    }
}

struct ESP32StandbyCoverView: View {
    let library: ESP32Library
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @State private var deviceStatus: ESP32DeviceStatus?
    @State private var photo: PhotosPickerItem?
    @State private var current: EpaperCover?
    @State private var draft: EpaperCover?
    @State private var loading = true
    @State private var preparing = false
    @State private var issue: String?
    @State private var saved = false
    @State private var operation: Task<Void, Never>?

    private var previewWidth: CGFloat {
        let width = CGFloat(EpaperCover.width)
        let zoom = max(1, (280 * displayScale / width).rounded(.down))
        return width * zoom / displayScale
    }

    var body: some View {
        List {
            if loading {
                ProgressView("正在读取录音卡封面…")
            } else if let deviceStatus, deviceStatus.coverSupported {
                if deviceStatus.recording {
                    Section {
                        Text("正在录音，保存后可以设置封面。")
                        Button("重新读取") { run { await refresh() } }
                    }
                } else {
                    editor
                }
            } else if deviceStatus != nil {
                Text("待机封面需要录音卡固件 0.9.0 或更新版本。")
            } else {
                Button("重新读取") { run { await refresh() } }
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(Theme.signal)
            }
        }
        .navigationTitle("墨水屏待机封面")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Theme.paper)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
        .task { await refresh() }
        .task(id: photo) { await preparePhoto() }
        .onDisappear { operation?.cancel() }
    }

    @ViewBuilder
    private var editor: some View {
        Section("黑白预览") {
            if let cover = draft ?? current {
                let visibleHeight = 120
                let crop = CGRect(x: 0, y: (EpaperCover.height - visibleHeight) / 2,
                                  width: EpaperCover.width, height: visibleHeight)
                let preview = deviceStatus?.hasResourceDetails == true
                    ? (cover.image.cropping(to: crop) ?? cover.image) : cover.image
                Image(decorative: preview, scale: 1)
                    .resizable().interpolation(.none).scaledToFit()
                    .frame(maxWidth: previewWidth)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("墨水屏封面的黑白预览")
            } else {
                Text("当前使用默认待机页").foregroundStyle(Theme.muted)
            }
        }
        Section {
            PhotosPicker(selection: $photo, matching: .images) {
                Label("从相册选图", systemImage: "photo")
            }.disabled(preparing || operation != nil)
            if preparing { ProgressView("正在生成黑白封面…") }
            if operation != nil {
                ProgressView("正在同步封面…")
            } else if let draft {
                Button("同步到录音卡") { run { await save(draft) } }
                    .disabled(preparing)
            }
            if current != nil {
                Button("恢复默认待机页", role: .destructive) { run { await save(nil) } }
                    .disabled(preparing || operation != nil)
            }
        } footer: {
            if saved {
                Text("已保存。长按录音键退出手机连接后，会显示新的待机页。")
            } else {
                Text(deviceStatus?.hasResourceDetails == true
                     ? "封面位于待机页的存储和电量信息上方。"
                     : "封面会显示在待机页，顶部仍显示电量。")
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

    private func refresh() async {
        loading = true
        issue = nil
        deviceStatus = nil
        defer { loading = false }
        do {
            let status = try await library.deviceStatus()
            if status.coverSupported && status.coverInstalled && !status.recording {
                current = try await library.standbyCover()
            } else { current = nil }
            deviceStatus = status
        } catch is ESP32Bluetooth.UnsupportedDeviceStatus {
            issue = "待机封面需要录音卡固件 0.9.0 或更新版本。"
        } catch {
            if !Task.isCancelled { issue = ESP32Library.connectionMessage(error) }
        }
    }

    private func preparePhoto() async {
        guard let photo else { return }
        preparing = true
        draft = nil
        saved = false
        issue = nil
        defer { preparing = false }
        do {
            guard let data = try await photo.loadTransferable(type: Data.self) else {
                throw AppIssue("无法读取这张照片，请换一张。")
            }
            try Task.checkCancellation()
            draft = try EpaperCover(photo: data)
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    private func save(_ cover: EpaperCover?) async {
        issue = nil
        saved = false
        do {
            try await library.setStandbyCover(cover)
            try Task.checkCancellation()
            current = cover
            draft = nil
            photo = nil
            saved = true
        } catch {
            if !Task.isCancelled { issue = ESP32Library.connectionMessage(error) }
        }
    }
}
