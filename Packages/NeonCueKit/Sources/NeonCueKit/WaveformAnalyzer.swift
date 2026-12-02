import AVFoundation
import Foundation

/// Decodes an audio file once and reduces it to normalized peak buckets for drawing.
public enum WaveformAnalyzer {
    /// Minimum bucket count (short files still draw a full-width waveform).
    public static let defaultBucketCount = 1_200
    /// Resolution for zoomed views: 100 buckets/s = 10 ms per bucket, enough for a ~4 s window.
    public static let peaksPerSecond = 100.0
    /// Upper bound (one hour at full resolution, ~1.4 MB on disk).
    public static let maximumBucketCount = 360_000

    /// Bucket count for a file of `duration` seconds: time-based, clamped to sane bounds.
    public static func bucketCount(forDuration duration: TimeInterval) -> Int {
        guard duration.isFinite, duration > 0 else { return defaultBucketCount }
        return min(maximumBucketCount, max(defaultBucketCount, Int((duration * peaksPerSecond).rounded(.up))))
    }

    /// Normalized max-abs peaks. `buckets` defaults to `bucketCount(forDuration:)` of the file.
    public static func peaks(for url: URL, buckets requested: Int? = nil) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let totalFrames = file.length
        let buckets = requested
            ?? bucketCount(forDuration: Double(totalFrames) / file.processingFormat.sampleRate)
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
        bars(from: peaks, count: count, start: 0, end: 1)
    }

    /// Bars for the visible part of the song, `start`…`end` as fractions (0…1) of its duration.
    /// When zoomed past the peak resolution, neighbouring bars repeat the same bucket.
    public static func bars(from peaks: [Float], count: Int, start: Double, end: Double) -> [Float] {
        guard !peaks.isEmpty, count > 0, end > start else { return [] }
        let n = Double(peaks.count)
        let span = (min(1, end) - max(0, start)) * n
        let first = max(0, start) * n
        return (0..<count).map { i in
            let lo = min(peaks.count - 1, Int(first + Double(i) * span / Double(count)))
            let hi = min(peaks.count, max(lo + 1, Int(first + Double(i + 1) * span / Double(count))))
            var peak: Float = 0
            for j in lo..<hi where peaks[j] > peak { peak = peaks[j] }
            return peak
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
