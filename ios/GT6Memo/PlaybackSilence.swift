import Accelerate
import AVFoundation

enum PlaybackSilence {
    private static let minimumGap: TimeInterval = 20
    private static let padding: TimeInterval = 5
    // Require every channel to be close to silence, even for a brief peak.
    private static let peakLimit: Float = 0.001
    private static let rmsLimit: Float = 0.0005

    static func scan(_ url: URL) throws -> [Range<TimeInterval>] {
        let audio = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let rate = audio.processingFormat.sampleRate
        guard rate > 0, rate.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        let window = max(1, Int(rate / 10))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(window * 20)),
              let channels = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
        let channelCount = Int(audio.processingFormat.channelCount)
        let length = audio.length
        var gaps: [Range<TimeInterval>] = []
        var quietStart: AVAudioFramePosition?

        func closeGap(at end: AVAudioFramePosition) {
            guard let start = quietStart else { return }
            quietStart = nil
            if Double(end - start) / rate >= minimumGap {
                gaps.append((Double(start) / rate + padding)..<(Double(end) / rate - padding))
            }
        }

        while audio.framePosition < length {
            try Task.checkCancellation()
            let blockStart = audio.framePosition
            try autoreleasepool {
                try audio.read(into: buffer)
                let frames = Int(buffer.frameLength)
                guard frames > 0 else { throw CocoaError(.fileReadCorruptFile) }
                for offset in stride(from: 0, to: frames, by: window) {
                    let start = blockStart + AVAudioFramePosition(offset)
                    let count = vDSP_Length(min(window, frames - offset))
                    let quiet = (0..<channelCount).allSatisfy { channel in
                        let samples = channels[channel].advanced(by: offset)
                        var peak: Float = 0
                        vDSP_maxmgv(samples, 1, &peak, count)
                        guard peak < peakLimit else { return false }
                        var rms: Float = 0
                        vDSP_rmsqv(samples, 1, &rms, count)
                        return rms < rmsLimit
                    }
                    if quiet {
                        if quietStart == nil { quietStart = start }
                    } else {
                        closeGap(at: start)
                    }
                }
            }
        }
        closeGap(at: length)
        return gaps
    }

    static func jump(from time: TimeInterval, to end: TimeInterval, keeping protected: [Range<Int>]) -> TimeInterval? {
        // The bookmark ranges use the original timeline and are already sorted.
        let next = protected.first { Double($0.upperBound) / 1000 > time }
        let target = next.map { min(end, Double($0.lowerBound) / 1000) } ?? end
        return target - time > 0.2 ? target : nil
    }
}
