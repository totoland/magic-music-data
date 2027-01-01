import Accelerate
import AVFoundation
import CoreML
import Foundation

/// Splits a song into stem files. Blocking and CPU/GPU heavy: run it off the main actor.
/// Implementations check `Task.isCancelled` between segments and throw `CancellationError`.
public protocol StemSeparating: Sendable {
    /// Writes one audio file per stem into `directory` and returns them.
    /// `progress` is called with 0…1 from the separating thread.
    func separate(input: URL, into directory: URL, progress: @escaping @Sendable (Double) -> Void) throws -> [URL]
}

/// Shape of a Demucs (HTDemucs) network: one fixed-length stereo segment in, `sources` out.
public struct DemucsConfiguration: Sendable, Equatable {
    public var sources: [String]
    public var sampleRate: Double = 44_100
    /// Training segment length in samples (7.8 s for htdemucs_6s).
    public var segmentLength: Int
    public var nfft: Int = 4096
    public var hop: Int = 1024
    public var frames: Int { (segmentLength + hop - 1) / hop }
    public var bins: Int { nfft / 2 }

    public init(sources: [String], sampleRate: Double = 44_100, segmentLength: Int, nfft: Int = 4096, hop: Int = 1024) {
        self.sources = sources
        self.sampleRate = sampleRate
        self.segmentLength = segmentLength
        self.nfft = nfft
        self.hop = hop
    }
}

/// The neural part of HTDemucs (see tools/coreml/convert_htdemucs.py).
public protocol DemucsNetwork: Sendable {
    func configuration() throws -> DemucsConfiguration
    /// `mix`: [2, segmentLength]; `spec`: [4, bins, frames] = [L.re, L.im, R.re, R.im].
    /// Returns `spec`: [sources, 4, bins, frames] and `wave`: [sources, 2, segmentLength].
    func predict(mix: [Float], spec: [Float]) throws -> (spec: [Float], wave: [Float])
}

public enum StemSeparationError: LocalizedError {
    case modelMissing
    case modelMismatch(String)
    case unreadableAudio
    case emptyAudio

    public var errorDescription: String? {
        switch self {
        case .modelMissing: "AI stem model not installed"
        case .modelMismatch(let detail): "AI stem model mismatch: \(detail)"
        case .unreadableAudio: "Audio file could not be decoded"
        case .emptyAudio: "Audio file is empty"
        }
    }
}

/// HTDemucs separation, matching `demucs.apply.apply_model(model, mix, shifts=0, split=True,
/// overlap=0.25)` with the CLI's track normalization:
/// - the track is normalized by the mean/std of its mono sum, and de-normalized after;
/// - 7.8 s segments at 75 % stride, each padded with real context (zeros past the ends);
/// - outputs are blended with triangular weights.
///
/// Finished regions are written as soon as no later segment overlaps them, so memory stays
/// at about the decoded song plus a few segments.
///
/// `foldResidual`: Demucs stems don't sum back to the mix exactly. With this on (the default)
/// mix − Σ stems is added to OTHER, so all stems on = the original (see ADR 0002).
public struct DemucsSeparator: StemSeparating {
    public let network: DemucsNetwork
    public var overlap: Double = 0.25
    public var foldResidual = true

    public init(network: DemucsNetwork, foldResidual: Bool = true) {
        self.network = network
        self.foldResidual = foldResidual
    }

    public func separate(input: URL, into directory: URL, progress: @escaping @Sendable (Double) -> Void) throws -> [URL] {
        let config = try network.configuration()
        guard let spectrogram = DemucsSpectrogram(nfft: config.nfft, hop: config.hop, length: config.segmentLength) else {
            throw StemSeparationError.modelMismatch("nfft \(config.nfft) / hop \(config.hop)")
        }
        let mix = try StemAudioIO.readStereo(input, sampleRate: config.sampleRate)
        let count = mix[0].count
        guard count > 0 else { throw StemSeparationError.emptyAudio }
        try Task.checkCancellation()

        let (mean, std) = Self.monoStatistics(mix)
        // Hot loops use vDSP so Debug builds (run from Xcode) stay close to Release speed.
        let normalized = mix.map { vDSP.divide(vDSP.add(-mean, $0), std) }

        let segment = config.segmentLength
        let stride = Int((1 - overlap) * Double(segment))
        let offsets = Array(Swift.stride(from: 0, to: count, by: stride))
        let weight = Self.transitionWeights(segment)
        let sourceCount = config.sources.count
        let otherIndex = config.sources.firstIndex(of: "other")

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = config.sources.map { directory.appending(path: "\($0).wav") }
        let writers = try urls.map { try StemAudioIO.makeWriter($0, sampleRate: config.sampleRate) }

        let frames = config.frames, bins = config.bins
        let planeSize = bins * frames
        // Rolling accumulators covering [offset, offset + segment).
        var accumulated = [[Float]](repeating: [Float](repeating: 0, count: segment), count: sourceCount * 2)
        var weightSum = [Float](repeating: 0, count: segment)
        var segmentMix = [Float](repeating: 0, count: 2 * segment)
        var spec = [Float](repeating: 0, count: 4 * planeSize)
        var branch = [Float](repeating: 0, count: segment)

        progress(0)
        for (k, offset) in offsets.enumerated() {
            try Task.checkCancellation()
            let chunk = min(count - offset, segment)
            // TensorChunk.padded: centre the chunk, take real context around it, zeros past the ends.
            let delta = segment - chunk
            let start = offset - delta / 2
            let from = max(0, start), to = min(count, start + segment)
            for ch in 0..<2 {
                let base = ch * segment
                segmentMix.replaceSubrange(base..<(base + segment), with: repeatElement(0, count: segment))
                segmentMix.replaceSubrange((base + from - start)..<(base + to - start), with: normalized[ch][from..<to])
            }
            for ch in 0..<2 {
                segmentMix.withUnsafeBufferPointer { m in
                    spec.withUnsafeMutableBufferPointer { s in
                        spectrogram.forward(UnsafeBufferPointer(rebasing: m[(ch * segment)..<((ch + 1) * segment)]),
                                            re: s.baseAddress! + (2 * ch) * planeSize,
                                            im: s.baseAddress! + (2 * ch + 1) * planeSize)
                    }
                }
            }

            let out = try network.predict(mix: segmentMix, spec: spec)
            guard out.spec.count == sourceCount * 4 * planeSize, out.wave.count == sourceCount * 2 * segment else {
                throw StemSeparationError.modelMismatch("output size")
            }

            // source = time branch + iSTFT(spectral branch), centre-trimmed to the chunk,
            // accumulated with the blend weight.
            let trim = delta / 2
            for s in 0..<sourceCount {
                for ch in 0..<2 {
                    out.spec.withUnsafeBufferPointer { sp in
                        branch.withUnsafeMutableBufferPointer { b in
                            let base = sp.baseAddress! + (s * 4 + 2 * ch) * planeSize
                            spectrogram.inverse(re: base, im: base + planeSize, into: b.baseAddress!)
                        }
                    }
                    out.wave.withUnsafeBufferPointer { w in
                        branch.withUnsafeMutableBufferPointer { b in
                            accumulated[s * 2 + ch].withUnsafeMutableBufferPointer { acc in
                                let n = vDSP_Length(chunk)
                                let source = b.baseAddress! + trim
                                vDSP_vadd(source, 1, w.baseAddress! + (s * 2 + ch) * segment + trim, 1, source, 1, n)
                                vDSP_vma(source, 1, weight, 1, acc.baseAddress!, 1, acc.baseAddress!, 1, n)
                            }
                        }
                    }
                }
            }
            weightSum.withUnsafeMutableBufferPointer { ws in
                vDSP_vadd(ws.baseAddress!, 1, weight, 1, ws.baseAddress!, 1, vDSP_Length(chunk))
            }

            // Everything before the next segment's start is final: divide by the blend weights and
            // undo the track normalization.
            let flush = (k + 1 < offsets.count ? offsets[k + 1] : count) - offset
            let weights = weightSum[0..<flush]
            var finished = accumulated.map { channel in
                vDSP.add(mean, vDSP.multiply(std, vDSP.divide(channel[0..<flush], weights)))
            }
            if foldResidual, let other = otherIndex {
                for ch in 0..<2 {
                    var residual = Array(mix[ch][offset..<(offset + flush)])
                    for s in 0..<sourceCount { residual = vDSP.subtract(residual, finished[s * 2 + ch]) }
                    finished[other * 2 + ch] = vDSP.add(finished[other * 2 + ch], residual)
                }
            }
            for s in 0..<sourceCount {
                try StemAudioIO.write(left: finished[s * 2], right: finished[s * 2 + 1], to: writers[s])
            }

            // Slide the accumulators forward by `flush`.
            for index in accumulated.indices {
                accumulated[index].removeFirst(flush)
                accumulated[index].append(contentsOf: repeatElement(0, count: flush))
            }
            weightSum.removeFirst(flush)
            weightSum.append(contentsOf: repeatElement(0, count: flush))
            progress(Double(k + 1) / Double(offsets.count))
        }
        return urls
    }

    /// Mean and (unbiased) standard deviation of the mono sum, as Demucs normalizes a track.
    static func monoStatistics(_ stereo: [[Float]]) -> (mean: Float, std: Float) {
        let n = stereo[0].count
        var sum = 0.0
        for i in 0..<n { sum += Double(stereo[0][i] + stereo[1][i]) / 2 }
        let mean = sum / Double(n)
        var squares = 0.0
        for i in 0..<n {
            let d = Double(stereo[0][i] + stereo[1][i]) / 2 - mean
            squares += d * d
        }
        let std = n > 1 ? (squares / Double(n - 1)).squareRoot() : 0
        // A silent file would divide by zero; any scale works there.
        return (Float(mean), std > 1e-8 ? Float(std) : 1)
    }

    /// apply_model's blend: 1…n/2 then down to 1, divided by the peak (transition_power 1).
    static func transitionWeights(_ length: Int) -> [Float] {
        let half = length / 2
        let peak = Float(max(half, length - half))
        return (0..<length).map { i in Float(i < half ? i + 1 : length - i) / peak }
    }
}

// MARK: - Core ML network

/// The converted HTDemucs network (`HTDemucs6s.mlmodelc`, built by tools/coreml/convert_htdemucs.py).
/// Loaded on first use. Runs on the **CPU**, deliberately: on the GPU (macOS 26, M-series) about one
/// prediction in ten returned a different time-branch output for the same input (20–45 dB SNR
/// against the other runs), so a song would split slightly differently each time. CPU is
/// deterministic and matches PyTorch to ~100 dB, at roughly half the GPU speed.
/// fp16 variants were rejected too (piano −4 dB SDR vs PyTorch on the Neural Engine).
public final class CoreMLDemucsNetwork: DemucsNetwork, @unchecked Sendable {
    public let modelURL: URL
    public let computeUnits: MLComputeUnits
    private let lock = NSLock()
    private var loaded: (model: MLModel, config: DemucsConfiguration)?

    /// `modelURL`: a compiled `.mlmodelc` directory.
    public init(modelURL: URL, computeUnits: MLComputeUnits = .cpuOnly) {
        self.modelURL = modelURL
        self.computeUnits = computeUnits
    }

    public func configuration() throws -> DemucsConfiguration {
        try load().config
    }

    private func load() throws -> (model: MLModel, config: DemucsConfiguration) {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        guard FileManager.default.fileExists(atPath: modelURL.path) else { throw StemSeparationError.modelMissing }
        let options = MLModelConfiguration()
        options.computeUnits = computeUnits
        let model = try MLModel(contentsOf: modelURL, configuration: options)
        let meta = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        guard let sources = meta["sources"]?.split(separator: ",").map(String.init), !sources.isEmpty,
              let segment = meta["segment_samples"].flatMap(Int.init) else {
            throw StemSeparationError.modelMismatch("missing metadata")
        }
        var config = DemucsConfiguration(sources: sources, segmentLength: segment)
        if let rate = meta["samplerate"].flatMap(Double.init) { config.sampleRate = rate }
        if let nfft = meta["nfft"].flatMap(Int.init) { config.nfft = nfft }
        if let hop = meta["hop"].flatMap(Int.init) { config.hop = hop }
        loaded = (model, config)
        return (model, config)
    }

    public func predict(mix: [Float], spec: [Float]) throws -> (spec: [Float], wave: [Float]) {
        let (model, config) = try load()
        // Core ML hands back autoreleased output buffers (tens of MB per segment). The split runs
        // on a background task with no run loop draining a pool, so without this every segment's
        // outputs live until the whole song is done: memory grew with song length (0.9 → 1.8 GB
        // on a 5:18 song).
        return try autoreleasepool {
            let mixArray = try Self.multiArray(mix, shape: [1, 2, config.segmentLength])
            let specArray = try Self.multiArray(spec, shape: [1, 4, config.bins, config.frames])
            let input = try MLDictionaryFeatureProvider(dictionary: ["mix": mixArray, "spec": specArray])
            let output = try model.prediction(from: input)
            guard let specOut = output.featureValue(for: "spec_out")?.multiArrayValue,
                  let waveOut = output.featureValue(for: "wave_out")?.multiArrayValue else {
                throw StemSeparationError.modelMismatch("outputs")
            }
            return (Self.floats(specOut), Self.floats(waveOut))
        }
    }

    private static func multiArray(_ values: [Float], shape: [Int]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
        precondition(array.count == values.count)
        array.withUnsafeMutableBytes { raw, strides in
            values.withUnsafeBytes { src in raw.copyMemory(from: src) }
        }
        return array
    }

    /// Row-major copy of an output, honouring its strides and element type.
    private static func floats(_ array: MLMultiArray) -> [Float] {
        if array.dataType == .float32 && isContiguous(array) {
            return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(array.count)) }
        }
        return MLShapedArray<Float>(converting: array).scalars
    }

    private static func isContiguous(_ array: MLMultiArray) -> Bool {
        var expected = 1
        for (dim, stride) in zip(array.shape.reversed(), array.strides.reversed()) {
            if stride.intValue != expected { return false }
            expected *= dim.intValue
        }
        return true
    }
}

public enum StemModel {
    /// Base name of the bundled model (`HTDemucs6s.mlmodelc` in the app's resources).
    public static let name = "HTDemucs6s"
    /// Deezer's Spleeter, MIT licensed, weights included (`Spleeter4.mlmodelc`).
    public static let spleeterName = "Spleeter4"

    public static func bundledURL(in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: name, withExtension: "mlmodelc")
    }

    /// The separator this build can use: Spleeter when bundled, else Demucs (personal Debug builds
    /// only). `preferDemucs` picks Demucs when both are there, to compare them by ear.
    public static func bundledSeparator(in bundle: Bundle = .main, preferDemucs: Bool = false) -> (any StemSeparating)? {
        let demucs = bundledURL(in: bundle).map { DemucsSeparator(network: CoreMLDemucsNetwork(modelURL: $0)) }
        if preferDemucs, let demucs { return demucs }
        if let url = bundle.url(forResource: spleeterName, withExtension: "mlmodelc") {
            return SpleeterSeparator(network: CoreMLSpleeterNetwork(modelURL: url))
        }
        return demucs
    }
}

// MARK: - Audio I/O

enum StemAudioIO {
    /// Decodes any AVAudioFile-readable file to two float channels at `sampleRate`
    /// (mono is duplicated; channels past 2 are dropped, like Demucs).
    static func readStereo(_ url: URL, sampleRate: Double) throws -> [[Float]] {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw StemSeparationError.unreadableAudio }
        let source = file.processingFormat
        guard source.channelCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw StemSeparationError.unreadableAudio
        }
        try file.read(into: buffer)
        var pcm = buffer
        if source.sampleRate != sampleRate {
            pcm = try resample(buffer, to: sampleRate)
        }
        guard let data = pcm.floatChannelData else { throw StemSeparationError.unreadableAudio }
        let frames = Int(pcm.frameLength)
        let left = Array(UnsafeBufferPointer(start: data[0], count: frames))
        let right = pcm.format.channelCount > 1 ? Array(UnsafeBufferPointer(start: data[1], count: frames)) : left
        return [left, right]
    }

    private static func resample(_ buffer: AVAudioPCMBuffer, to sampleRate: Double) throws -> AVAudioPCMBuffer {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: buffer.format.channelCount, interleaved: false),
              let converter = AVAudioConverter(from: buffer.format, to: target) else {
            throw StemSeparationError.unreadableAudio
        }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * sampleRate / buffer.format.sampleRate) + 4096
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw StemSeparationError.unreadableAudio
        }
        // The input block runs synchronously inside convert(); nothing escapes this call.
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let input = buffer
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error || error != nil { throw error ?? StemSeparationError.unreadableAudio }
        return out
    }

    /// 32-bit float stereo WAV (float so the residual-folded OTHER can't clip).
    static func makeWriter(_ url: URL, sampleRate: Double) throws -> AVAudioFile {
        try? FileManager.default.removeItem(at: url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    static func write(left: [Float], right: [Float], to file: AVAudioFile) throws {
        guard !left.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(left.count)),
              let data = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(left.count)
        left.withUnsafeBufferPointer { data[0].update(from: $0.baseAddress!, count: left.count) }
        right.withUnsafeBufferPointer { data[1].update(from: $0.baseAddress!, count: right.count) }
        try file.write(from: buffer)
    }
}
