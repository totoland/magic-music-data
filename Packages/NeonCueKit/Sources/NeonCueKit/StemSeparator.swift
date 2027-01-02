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

/// Shape of a separation network: one fixed-length stereo segment in, one mask per source out.
public struct RoFormerConfiguration: Sendable, Equatable {
    public var sources: [String]
    public var sampleRate: Double
    /// Segment length in samples: even, because segments overlap by half.
    public var segmentLength: Int
    public var nfft: Int
    public var hop: Int
    public var framing: SpectrogramFraming
    /// Mega 53 never outputs DC (`zero_dc`).
    public var dropsDC: Bool
    public var frames: Int { framing.frames(length: segmentLength, nfft: nfft, hop: hop) }
    public var bins: Int { framing.bins(nfft: nfft) }

    public init(sources: [String], sampleRate: Double = 44_100, segmentLength: Int, nfft: Int = 2048, hop: Int = 512,
                framing: SpectrogramFraming = .centered) {
        self.sources = sources
        self.sampleRate = sampleRate
        self.segmentLength = segmentLength
        self.nfft = nfft
        self.hop = hop
        self.framing = framing
        dropsDC = framing == .centered
    }
}

/// The neural part of the separator (see tools/coreml).
public protocol RoFormerNetwork: Sendable {
    func configuration() throws -> RoFormerConfiguration
    /// `spec`: `[frames, bins, 2 channels, re/im]`. Returns complex masks in the same layout, one
    /// per source: `[sources, frames, bins, 2, 2]`.
    func predict(spec: [Float]) throws -> [Float]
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

/// Separation with one or more networks that share a segment length. The app uses two: MVSep Mega 53
/// for vocals, bass, guitar and piano, and SC-Former for drums, which Mega 53 loses in dense mixes.
/// - segments overlap by half and are blended with a Hann window;
/// - the song is reflect-padded by half a segment, so its first and last samples are also
///   covered by two segments;
/// - source = iSTFT(mask × STFT(mix)).
///
/// No network makes OTHER. It is mix − Σ sources, so all stems on = the original
/// (see ADR 0002).
///
/// Finished regions are written as soon as no later segment overlaps them, so memory stays
/// at about the decoded song plus one segment.
public struct RoFormerSeparator: StemSeparating {
    public let networks: [any RoFormerNetwork]
    /// Order of the files, and so of the stem pads. Anything else follows in network order.
    static let order = ["vocals", "drums", "bass", "guitar", "piano"]

    public init(networks: [any RoFormerNetwork]) {
        self.networks = networks
    }

    private struct Part {
        let network: any RoFormerNetwork
        let config: RoFormerConfiguration
        let spectrogram: RoFormerSpectrogram
        /// Index of this network's first source among all sources.
        let offset: Int
        var spec: [Float]
    }

    private func makeParts() throws -> [Part] {
        var parts: [Part] = [], offset = 0
        for network in networks {
            let config = try network.configuration(), first = parts.first?.config ?? config
            guard config.segmentLength % 2 == 0, config.segmentLength == first.segmentLength, config.sampleRate == first.sampleRate,
                  let spectrogram = RoFormerSpectrogram(nfft: config.nfft, hop: config.hop, length: config.segmentLength,
                                                        framing: config.framing) else {
                throw StemSeparationError.modelMismatch("segment \(config.segmentLength) / nfft \(config.nfft) / hop \(config.hop)")
            }
            parts.append(Part(network: network, config: config, spectrogram: spectrogram, offset: offset,
                              spec: [Float](repeating: 0, count: spectrogram.count)))
            offset += config.sources.count
        }
        return parts
    }

    public func separate(input: URL, into directory: URL, progress: @escaping @Sendable (Double) -> Void) throws -> [URL] {
        var parts = try makeParts()
        guard let config = parts.first?.config else { throw StemSeparationError.modelMissing }
        let segment = config.segmentLength, half = segment / 2
        let mix = try StemAudioIO.readStereo(input, sampleRate: config.sampleRate)
        let count = mix[0].count
        guard count > 0 else { throw StemSeparationError.emptyAudio }
        try Task.checkCancellation()

        let sources = parts.flatMap(\.config.sources)
        let sourceCount = sources.count
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = (sources + ["other"]).map { directory.appending(path: "\($0).wav") }
        let writers = try urls.map { try StemAudioIO.makeWriter($0, sampleRate: config.sampleRate) }

        let window = Self.blendWindow(segment)
        // Every sample is covered by the second half of one segment and the first half of the next.
        let blendSum = vDSP.add(window[0..<half], window[half..<segment])
        // Segment k covers song samples [(k − 1) · half, (k + 1) · half).
        let segmentCount = (count + half - 1) / half + 1

        var segmentMix = [[Float]](repeating: [Float](repeating: 0, count: segment), count: 2)
        var output = segmentMix[0]
        /// Second half of the previous segment, already windowed: [source × channel][half].
        var tail = [[Float]](repeating: [Float](repeating: 0, count: half), count: sourceCount * 2)

        progress(0)
        for k in 0..<segmentCount {
            try Task.checkCancellation()
            let start = (k - 1) * half
            for channel in 0..<2 {
                Self.copySegment(of: mix[channel], from: start, padding: half, into: &segmentMix[channel])
            }
            // Song samples finished by this segment: [start, start + ready). Nothing for the first one.
            let ready = k == 0 ? 0 : min(half, count - start)
            var other = (0..<2).map { ready == 0 ? [] : Array(mix[$0][start..<(start + ready)]) }

            for p in parts.indices {
                let spectrogram = parts[p].spectrogram
                for channel in 0..<2 {
                    segmentMix[channel].withUnsafeBufferPointer { m in
                        parts[p].spec.withUnsafeMutableBufferPointer { spectrogram.forward(m, channel: channel, into: $0.baseAddress!) }
                    }
                }
                let spec = parts[p].spec
                let masks = try parts[p].network.predict(spec: spec)
                guard masks.count == parts[p].config.sources.count * spec.count else { throw StemSeparationError.modelMismatch("output size") }
                var masked = [Float](repeating: 0, count: spec.count)
                for i in parts[p].config.sources.indices {
                    let s = parts[p].offset + i
                    Self.multiply(spec, by: masks, offset: i * spec.count, into: &masked)
                    var finished: [[Float]] = []
                    for channel in 0..<2 {
                        masked.withUnsafeBufferPointer { z in
                            output.withUnsafeMutableBufferPointer {
                                spectrogram.inverse(z.baseAddress!, channel: channel, dropDC: parts[p].config.dropsDC, into: $0.baseAddress!)
                            }
                        }
                        let blended = vDSP.multiply(output, window)
                        if ready > 0 {
                            let sum = vDSP.add(tail[s * 2 + channel][0..<ready], blended[0..<ready])
                            let samples = vDSP.divide(sum, blendSum[0..<ready])
                            other[channel] = vDSP.subtract(other[channel], samples)
                            finished.append(samples)
                        }
                        tail[s * 2 + channel] = Array(blended[half..<segment])
                    }
                    if ready > 0 { try StemAudioIO.write(left: finished[0], right: finished[1], to: writers[s]) }
                }
                try Task.checkCancellation()
            }
            if ready > 0 { try StemAudioIO.write(left: other[0], right: other[1], to: writers[sourceCount]) }
            progress(Double(k + 1) / Double(segmentCount))
        }
        func rank(_ url: URL) -> Int {
            let name = url.deletingPathExtension().lastPathComponent
            return name == "other" ? .max : Self.order.firstIndex(of: name) ?? Self.order.count
        }
        return urls.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// Hann window without its zero end points, so the blend never divides by zero.
    static func blendWindow(_ length: Int) -> [Float] {
        (0..<length).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0 + 1) / Double(length + 2))) }
    }

    /// Copies `segment.count` samples starting at `start` (may be negative or run past the end).
    /// Up to `padding` samples on each side mirror the song; anything further is silence.
    /// Songs too short to mirror are padded with silence only.
    static func copySegment(of song: [Float], from start: Int, padding: Int, into segment: inout [Float]) {
        let n = song.count, mirrors = n > padding
        for i in segment.indices {
            let p = start + i
            if p >= 0 && p < n {
                segment[i] = song[p]
            } else if mirrors && p < 0 && p >= -padding {
                segment[i] = song[-p]
            } else if mirrors && p >= n && p < n + padding {
                segment[i] = song[2 * (n - 1) - p]
            } else {
                segment[i] = 0
            }
        }
    }

    /// Complex `spec × masks[offset…]`, both interleaved re/im.
    private static func multiply(_ spec: [Float], by masks: [Float], offset: Int, into result: inout [Float]) {
        spec.withUnsafeBufferPointer { a in
            masks.withUnsafeBufferPointer { b in
                result.withUnsafeMutableBufferPointer { c in
                    // vDSP only reads from the two inputs.
                    let ap = UnsafeMutablePointer(mutating: a.baseAddress!)
                    let bp = UnsafeMutablePointer(mutating: b.baseAddress! + offset)
                    var x = DSPSplitComplex(realp: ap, imagp: ap + 1)
                    var y = DSPSplitComplex(realp: bp, imagp: bp + 1)
                    var z = DSPSplitComplex(realp: c.baseAddress!, imagp: c.baseAddress! + 1)
                    vDSP_zvmul(&x, 2, &y, 2, &z, 2, vDSP_Length(spec.count / 2), 1)
                }
            }
        }
    }
}

// MARK: - Core ML network

/// A converted network (see `StemModel`; built by the scripts in tools/coreml).
/// Loaded on first use. Runs on the **GPU**: 24 repeated predictions were bit-identical (M3,
/// macOS 27) and match PyTorch to 100+ dB, at about 3× the CPU speed. If the GPU fails (iPadOS
/// refuses GPU work from the background) the segment is redone on the CPU, and so is the rest.
/// Weights are stored as fp16 (how they were published) but computed in fp32: fp16 arithmetic
/// broke the drums on the CPU.
public final class CoreMLRoFormerNetwork: RoFormerNetwork, @unchecked Sendable {
    public let modelURL: URL
    private let lock = NSLock()
    private var computeUnits: MLComputeUnits
    private var loaded: (model: MLModel, config: RoFormerConfiguration)?

    /// `modelURL`: a compiled `.mlmodelc` directory.
    public init(modelURL: URL, computeUnits: MLComputeUnits = .cpuAndGPU) {
        self.modelURL = modelURL
        self.computeUnits = computeUnits
    }

    public func configuration() throws -> RoFormerConfiguration {
        try load().config
    }

    private func load() throws -> (model: MLModel, config: RoFormerConfiguration) {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        guard FileManager.default.fileExists(atPath: modelURL.path) else { throw StemSeparationError.modelMissing }
        let options = MLModelConfiguration()
        options.computeUnits = computeUnits
        let model = try MLModel(contentsOf: modelURL, configuration: options)
        let meta = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        func number(_ key: String) -> Int? { meta[key].flatMap(Int.init) }
        guard let sources = meta["sources"]?.split(separator: ",").map(String.init), !sources.isEmpty,
              let rate = number("samplerate"), let segment = number("segment_samples"),
              let nfft = number("nfft"), let hop = number("hop"),
              let framing = meta["framing"].flatMap(SpectrogramFraming.init) else {
            throw StemSeparationError.modelMismatch("missing metadata")
        }
        let config = RoFormerConfiguration(sources: sources, sampleRate: Double(rate), segmentLength: segment, nfft: nfft, hop: hop,
                                          framing: framing)
        loaded = (model, config)
        return (model, config)
    }

    /// Drops the GPU model. False when already on the CPU, so the failure is real.
    private func fallBackToCPU() -> Bool {
        lock.withLock {
            guard computeUnits != .cpuOnly else { return false }
            computeUnits = .cpuOnly
            loaded = nil
            return true
        }
    }

    public func predict(spec: [Float]) throws -> [Float] {
        do {
            let masks = try run(spec)
            if vDSP.sum(masks).isFinite { return masks }
            guard fallBackToCPU() else { throw StemSeparationError.modelMismatch("invalid output") }
        } catch {
            guard fallBackToCPU() else { throw error }
        }
        return try run(spec)
    }

    private func run(_ spec: [Float]) throws -> [Float] {
        let (model, config) = try load()
        // Core ML hands back autoreleased output buffers (tens of MB per segment). The split runs
        // on a background task with no run loop draining a pool, so without this every segment's
        // outputs live until the whole song is done.
        return try autoreleasepool {
            let array = try MLMultiArray(shape: [1, NSNumber(value: config.frames), NSNumber(value: config.bins * 4)], dataType: .float32)
            guard array.count == spec.count else { throw StemSeparationError.modelMismatch("input size") }
            array.withUnsafeMutableBytes { raw, _ in
                spec.withUnsafeBytes { raw.copyMemory(from: $0) }
            }
            let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["spec": array]))
            guard let masks = output.featureValue(for: "mask")?.multiArrayValue else {
                throw StemSeparationError.modelMismatch("outputs")
            }
            return Self.floats(masks)
        }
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
    /// Base names of the bundled models (`.mlmodelc` in the app's resources). AI SPLIT needs them all.
    public static let names = ["Mega53Stems", "SCFormerDrums"]

    public static func bundledSeparator(in bundle: Bundle = .main) -> RoFormerSeparator? {
        let urls = names.compactMap { bundle.url(forResource: $0, withExtension: "mlmodelc") }
        guard urls.count == names.count else { return nil }
        return RoFormerSeparator(networks: urls.map { CoreMLRoFormerNetwork(modelURL: $0) })
    }
}

// MARK: - Audio I/O

enum StemAudioIO {
    /// Decodes any AVAudioFile-readable file to two float channels at `sampleRate`
    /// (mono is duplicated; channels past 2 are dropped).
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

    /// 32-bit float stereo WAV (float so OTHER, a difference signal, can't clip).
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
