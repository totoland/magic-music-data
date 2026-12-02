import AVFoundation
import Foundation

/// Decodes an audio file once and reduces it to normalized peak buckets for drawing.
public enum WaveformAnalyzer {
    public static let defaultBucketCount = 1_200

    public static func peaks(for url: URL, buckets: Int = defaultBucketCount) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let totalFrames = file.length
        guard totalFrames > 0, buckets > 0 else { return [] }

        let format = file.processingFormat // float32, deinterleaved
        let chunk: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return [] }

        var result = [Float](repeating: 0, count: buckets)
        var framePosition: AVAudioFramePosition = 0
        let channels = Int(format.channelCount)

        while framePosition < totalFrames {
            try file.read(into: buffer, frameCount: chunk)
            let count = Int(buffer.frameLength)
            guard count > 0, let data = buffer.floatChannelData else { break }

            for frame in 0..<count {
                var peak: Float = 0
                for channel in 0..<channels {
                    let v = abs(data[channel][frame])
                    if v > peak { peak = v }
                }
                let bucket = Int((framePosition + AVAudioFramePosition(frame)) * AVAudioFramePosition(buckets) / totalFrames)
                let index = min(bucket, buckets - 1)
                if peak > result[index] { result[index] = peak }
            }
            framePosition += AVAudioFramePosition(count)
        }
        return normalized(result)
    }

    public static func normalized(_ values: [Float]) -> [Float] {
        guard let maxValue = values.max(), maxValue > 0 else { return values }
        return values.map { $0 / maxValue }
    }

    /// Down-samples peaks to `count` bars, keeping the loudest value per bar.
    public static func bars(from peaks: [Float], count: Int) -> [Float] {
        guard !peaks.isEmpty, count > 0 else { return [] }
        return (0..<count).map { i in
            let start = i * peaks.count / count
            let end = max(start + 1, (i + 1) * peaks.count / count)
            return peaks[start..<min(end, peaks.count)].max() ?? 0
        }
    }

    // MARK: - Cache encoding (raw little-endian Float32)

    public static func encode(_ peaks: [Float]) -> Data {
        peaks.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func decode(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.size
        return data.withUnsafeBytes { raw in
            (0..<count).map { raw.load(fromByteOffset: $0 * MemoryLayout<Float>.size, as: Float.self) }
        }
    }
}
