import Accelerate
import AVFoundation

nonisolated enum SilenceTrim {
    static let lead: TimeInterval = 5
    static let tail: TimeInterval = 2
    private static let windowDuration: TimeInterval = 0.05
    private static let minimumCut: TimeInterval = 0.25

    @concurrent static func keepRange(in audio: URL, lead: TimeInterval = Self.lead, tail: TimeInterval = Self.tail)
        async throws -> (range: ClosedRange<TimeInterval>, duration: TimeInterval)? {
        let file = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let framesPerWindow = AVAudioFrameCount((format.sampleRate * windowDuration).rounded())
        guard framesPerWindow > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: framesPerWindow * 64),
              let channels = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }

        var levels: [Float] = []
        var framesRead: AVAudioFramePosition = 0
        let length = file.length
        while framesRead < length {
            try file.read(into: buffer)
            let count = Int(buffer.frameLength)
            guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
            for start in stride(from: 0, to: count, by: Int(framesPerWindow)) {
                let frames = min(Int(framesPerWindow), count - start)
                let power = (0..<Int(format.channelCount)).reduce(Float(0)) { sum, channel in
                    sum + vDSP.sumOfSquares(UnsafeBufferPointer(start: channels[channel] + start, count: frames))
                } / Float(frames * Int(format.channelCount))
                levels.append(10 * log10(power)) // mean square in dBFS
            }
            framesRead += AVAudioFramePosition(count)
        }
        let duration = Double(framesRead) / format.sampleRate
        let window = Double(framesPerWindow) / format.sampleRate
        return keepRange(levels, window: window, duration: duration, lead: lead, tail: tail).map { ($0, duration) }
    }

    static func keepRange(_ levels: [Float], window: TimeInterval = windowDuration, duration: TimeInterval,
                          lead: TimeInterval = Self.lead, tail: TimeInterval = Self.tail) -> ClosedRange<TimeInterval>? {
        guard levels.count >= 3 else { return nil }
        let floor = levels.sorted()[levels.count / 5]
        let threshold = max(floor + 12, -60)
        let active = levels.indices.filter { levels[$0] >= threshold }
        // Three active windows within about 300 ms count as speech.
        let burstWindows = Int((0.3 / window).rounded())
        var first: Int?, last: Int?
        for index in active.indices.dropFirst(2) {
            let start = active[index - 2]
            let end = active[index]
            guard end - start < burstWindows else { continue }
            first = first ?? start
            last = end
        }
        guard let first, let last else { return nil }
        let start = max(0, Double(first) * window - lead)
        let end = min(duration, Double(last + 1) * window + tail)
        guard start >= minimumCut || duration - end >= minimumCut else { return nil }
        return start...end
    }
}
