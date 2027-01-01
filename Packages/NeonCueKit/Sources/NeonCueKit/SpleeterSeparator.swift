import Accelerate
import AVFoundation
import CoreML
import Foundation

/// Shape of the Spleeter network: a magnitude spectrogram block in, one mask per source out.
public struct SpleeterConfiguration: Sendable, Equatable {
    public var sources: [String]
    public var sampleRate: Double = 44_100
    public var nfft: Int = 4096
    public var hop: Int = 1024
    /// STFT frames per prediction (512 = 11.9 s).
    public var frames: Int
    /// Frequency bins the network sees (1024 = up to 11 kHz).
    public var bins: Int

    public init(sources: [String], sampleRate: Double = 44_100, nfft: Int = 4096, hop: Int = 1024,
                frames: Int = 512, bins: Int = 1024) {
        self.sources = sources
        self.sampleRate = sampleRate
        self.nfft = nfft
        self.hop = hop
        self.frames = frames
        self.bins = bins
    }
}

/// The neural part of Spleeter (see tools/coreml/convert_spleeter.py).
public protocol SpleeterNetwork: Sendable {
    func configuration() throws -> SpleeterConfiguration
    /// `magnitude`: [2, frames, bins]. Returns sigmoid masks: [sources, 2, frames, bins].
    func predict(magnitude: [Float]) throws -> [Float]
}

/// Spleeter 4-stem separation (Deezer, MIT): soft ratio masks with exponent 2 on a 4096/1024 Hann
/// STFT, as in `spleeter.model`. Two deliberate differences from the reference:
/// - blocks overlap by `margin` frames on each side and only their centres are used, so there is
///   no seam every 11.9 s;
/// - above 11 kHz, which the network doesn't see, each source keeps its average share of the top
///   octave instead of nothing, so vocals keep their air and a muted vocal doesn't leave it behind.
///
/// The masks sum to 1 in every bin, so all stems on = the original, with no residual to fold.
public struct SpleeterSeparator: StemSeparating {
    public let network: SpleeterNetwork
    /// Context frames on each side of a block. 0 matches the reference.
    public var margin = 64
    /// Bins averaged for the range above the network. 0 silences it, like the reference default.
    public var extensionBins = 256

    public init(network: SpleeterNetwork) {
        self.network = network
    }

    public func separate(input: URL, into directory: URL, progress: @escaping @Sendable (Double) -> Void) throws -> [URL] {
        let config = try network.configuration()
        let nfft = config.nfft, hop = config.hop, blockFrames = config.frames, bins = config.bins
        let half = nfft / 2
        guard nfft == hop * 4, bins <= half, extensionBins <= bins, blockFrames > 2 * margin,
              let fft = HannSTFT(nfft: nfft) else {
            throw StemSeparationError.modelMismatch("nfft \(nfft) / hop \(hop) / frames \(blockFrames)")
        }
        let mix = try StemAudioIO.readStereo(input, sampleRate: config.sampleRate)
        let count = mix[0].count
        guard count > 0 else { throw StemSeparationError.emptyAudio }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = config.sources.map { directory.appending(path: "\($0).wav") }
        let writers = try urls.map { try StemAudioIO.makeWriter($0, sampleRate: config.sampleRate) }

        // The signal sits after `nfft` zeros and the last frame starts past its end, so every kept
        // sample has four overlapping frames and is final by the last block.
        let totalFrames = (nfft + count + hop - 1) / hop
        let sourceCount = config.sources.count
        let step = blockFrames - 2 * margin
        let plane = blockFrames * bins
        // Spectra of one block, packed: re[0] is DC, im[0] is Nyquist.
        var re = [Float](repeating: 0, count: 2 * blockFrames * half), im = re
        var magnitude = [Float](repeating: 0, count: 2 * plane)
        var frame = [Float](repeating: 0, count: nfft)
        // Overlap-add tails, one per source and channel; the first `hop` samples are final.
        var tails = [[Float]](repeating: [Float](repeating: 0, count: nfft), count: sourceCount * 2)
        var maskedRe = [Float](repeating: 0, count: half), maskedIm = maskedRe

        progress(0)
        var first = 0
        while first < totalFrames {
            try Task.checkCancellation()
            let last = min(totalFrames, first + step)
            let base = first - margin

            for ch in 0..<2 {
                for t in 0..<blockFrames {
                    let index = base + t
                    let at = (ch * blockFrames + t) * half
                    let row = (ch * blockFrames + t) * bins
                    guard index >= 0, index < totalFrames else {
                        for k in 0..<bins { magnitude[row + k] = 0 }
                        continue
                    }
                    Self.copyFrame(mix[ch], start: index * hop - nfft, into: &frame)
                    re.withUnsafeMutableBufferPointer { r in
                        im.withUnsafeMutableBufferPointer { i in
                            let real = r.baseAddress! + at, imag = i.baseAddress! + at
                            fft.forward(frame, re: real, im: imag)
                            magnitude.withUnsafeMutableBufferPointer { m in
                                vDSP_vdist(real, 1, imag, 1, m.baseAddress! + row, 1, vDSP_Length(bins))
                                m[row] = abs(real[0]) // im[0] holds Nyquist
                            }
                        }
                    }
                }
            }

            var masks = try network.predict(magnitude: magnitude)
            guard masks.count == sourceCount * 2 * plane else { throw StemSeparationError.modelMismatch("output size") }
            Self.normalizeToRatios(&masks, sources: sourceCount)

            var finished = [[Float]](repeating: [], count: sourceCount * 2)
            for channel in finished.indices { finished[channel].reserveCapacity((last - first) * hop) }
            for index in first..<last {
                let t = index - base
                for ch in 0..<2 {
                    let at = (ch * blockFrames + t) * half
                    for s in 0..<sourceCount {
                        masks.withUnsafeBufferPointer { m in
                            let mask = m.baseAddress! + (s * 2 + ch) * plane + t * bins
                            var high: Float = 0
                            if extensionBins > 0 {
                                vDSP_meanv(mask + bins - extensionBins, 1, &high, vDSP_Length(extensionBins))
                            }
                            re.withUnsafeBufferPointer { r in
                                maskedRe.withUnsafeMutableBufferPointer { out in
                                    vDSP_vmul(r.baseAddress! + at, 1, mask, 1, out.baseAddress!, 1, vDSP_Length(bins))
                                    vDSP_vsmul(r.baseAddress! + at + bins, 1, &high, out.baseAddress! + bins, 1, vDSP_Length(half - bins))
                                }
                            }
                            im.withUnsafeBufferPointer { i in
                                maskedIm.withUnsafeMutableBufferPointer { out in
                                    vDSP_vmul(i.baseAddress! + at, 1, mask, 1, out.baseAddress!, 1, vDSP_Length(bins))
                                    out[0] = i[at] * high // Nyquist
                                    vDSP_vsmul(i.baseAddress! + at + bins, 1, &high, out.baseAddress! + bins, 1, vDSP_Length(half - bins))
                                }
                            }
                        }
                        let tail = s * 2 + ch
                        fft.inverseAdd(re: maskedRe, im: maskedIm, into: &tails[tail])
                        finished[tail].append(contentsOf: tails[tail][0..<hop])
                        tails[tail].removeFirst(hop)
                        tails[tail].append(contentsOf: repeatElement(0, count: hop))
                    }
                }
            }

            // Frame `index` finalizes samples index·hop − nfft ..< (index + 1)·hop − nfft of the song.
            let start = first * hop - nfft
            let from = max(0, -start), to = min(finished[0].count, count - start)
            if from < to {
                for s in 0..<sourceCount {
                    try StemAudioIO.write(left: Array(finished[s * 2][from..<to]),
                                          right: Array(finished[s * 2 + 1][from..<to]), to: writers[s])
                }
            }
            first = last
            progress(Double(last) / Double(totalFrames))
        }
        return urls
    }

    /// Spleeter's ratio masks: m² / Σ m² over the sources, in place. Silent bins are shared equally.
    static func normalizeToRatios(_ masks: inout [Float], sources: Int) {
        let size = masks.count / sources
        let n = vDSP_Length(size)
        var total = [Float](repeating: 0, count: size)
        var share: Float = 1e-10
        masks.withUnsafeMutableBufferPointer { m in
            for s in 0..<sources {
                let source = m.baseAddress! + s * size
                vDSP_vsq(source, 1, source, 1, n)
                vDSP_vsadd(source, 1, &share, source, 1, n)
                total.withUnsafeMutableBufferPointer { t in
                    vDSP_vadd(t.baseAddress!, 1, source, 1, t.baseAddress!, 1, n)
                }
            }
            for s in 0..<sources {
                let source = m.baseAddress! + s * size
                vDSP_vdiv(total, 1, source, 1, source, 1, n)
            }
        }
    }

    /// `frame.count` samples from `start`, zeros outside the signal.
    private static func copyFrame(_ signal: [Float], start: Int, into frame: inout [Float]) {
        let from = max(0, start), to = min(signal.count, start + frame.count)
        vDSP.fill(&frame, with: 0)
        guard from < to else { return }
        frame.withUnsafeMutableBufferPointer { f in
            signal.withUnsafeBufferPointer { s in
                (f.baseAddress! + (from - start)).update(from: s.baseAddress! + from, count: to - from)
            }
        }
    }
}

/// Real FFT with a periodic Hann window on both sides, scaled so that four overlapping frames
/// (hop = nfft / 4) add back to the input. Spectra are in vDSP's packed form.
final class HannSTFT {
    private let nfft: Int
    private let window: [Float]
    private let synthesis: [Float]
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup
    private var evens: [Float], odds: [Float], windowed: [Float]

    init?(nfft: Int) {
        guard let f = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nfft), .FORWARD),
              let i = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nfft), .INVERSE) else { return nil }
        self.nfft = nfft
        forwardSetup = f
        inverseSetup = i
        window = (0..<nfft).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(nfft))) }
        // Hann² sums to 1.5 over four frames; vDSP's inverse returns nfft × the signal.
        synthesis = window.map { $0 * 2 / 3 / Float(nfft) }
        evens = [Float](repeating: 0, count: nfft / 2)
        odds = evens
        windowed = [Float](repeating: 0, count: nfft)
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    /// True DFT scale (vDSP's packed real transform returns twice that).
    func forward(_ frame: [Float], re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        let half = nfft / 2
        vDSP_vmul(frame, 1, window, 1, &windowed, 1, vDSP_Length(nfft))
        windowed.withUnsafeBufferPointer { w in
            w.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
                evens.withUnsafeMutableBufferPointer { e in
                    odds.withUnsafeMutableBufferPointer { o in
                        var split = DSPSplitComplex(realp: e.baseAddress!, imagp: o.baseAddress!)
                        vDSP_ctoz(c, 2, &split, 1, vDSP_Length(half))
                    }
                }
            }
        }
        vDSP_DFT_Execute(forwardSetup, evens, odds, re, im)
        var scale: Float = 0.5
        vDSP_vsmul(re, 1, &scale, re, 1, vDSP_Length(half))
        vDSP_vsmul(im, 1, &scale, im, 1, vDSP_Length(half))
    }

    /// Inverse transform, windowed and added onto `output` (`nfft` samples).
    func inverseAdd(re: [Float], im: [Float], into output: inout [Float]) {
        let half = nfft / 2
        vDSP_DFT_Execute(inverseSetup, re, im, &evens, &odds)
        windowed.withUnsafeMutableBufferPointer { w in
            w.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
                evens.withUnsafeMutableBufferPointer { e in
                    odds.withUnsafeMutableBufferPointer { o in
                        var split = DSPSplitComplex(realp: e.baseAddress!, imagp: o.baseAddress!)
                        vDSP_ztoc(&split, 1, c, 2, vDSP_Length(half))
                    }
                }
            }
        }
        output.withUnsafeMutableBufferPointer { out in
            vDSP_vma(windowed, 1, synthesis, 1, out.baseAddress!, 1, out.baseAddress!, 1, vDSP_Length(nfft))
        }
    }
}

// MARK: - Core ML network

/// The converted Spleeter network (`Spleeter4.mlmodelc`). CPU by default, for the same reason as
/// Demucs: the split has to come out the same every time.
public final class CoreMLSpleeterNetwork: SpleeterNetwork, @unchecked Sendable {
    public let modelURL: URL
    public let computeUnits: MLComputeUnits
    private let lock = NSLock()
    private var loaded: (model: MLModel, config: SpleeterConfiguration)?

    /// `modelURL`: a compiled `.mlmodelc` directory.
    public init(modelURL: URL, computeUnits: MLComputeUnits = .cpuOnly) {
        self.modelURL = modelURL
        self.computeUnits = computeUnits
    }

    public func configuration() throws -> SpleeterConfiguration {
        try load().config
    }

    private func load() throws -> (model: MLModel, config: SpleeterConfiguration) {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        guard FileManager.default.fileExists(atPath: modelURL.path) else { throw StemSeparationError.modelMissing }
        let options = MLModelConfiguration()
        options.computeUnits = computeUnits
        let model = try MLModel(contentsOf: modelURL, configuration: options)
        let meta = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        guard let sources = meta["sources"]?.split(separator: ",").map(String.init), !sources.isEmpty,
              let frames = meta["frames"].flatMap(Int.init), let bins = meta["bins"].flatMap(Int.init) else {
            throw StemSeparationError.modelMismatch("missing metadata")
        }
        let config = SpleeterConfiguration(sources: sources, frames: frames, bins: bins)
        loaded = (model, config)
        return (model, config)
    }

    public func predict(magnitude: [Float]) throws -> [Float] {
        let (model, config) = try load()
        // Output buffers are autoreleased: without a pool they pile up for the whole song.
        return try autoreleasepool {
            let input = try MLMultiArray(shape: [1, 2, NSNumber(value: config.frames), NSNumber(value: config.bins)], dataType: .float32)
            precondition(input.count == magnitude.count)
            input.withUnsafeMutableBytes { raw, _ in magnitude.withUnsafeBytes { raw.copyMemory(from: $0) } }
            let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["magnitude": input]))
            guard let masks = output.featureValue(for: "masks")?.multiArrayValue else {
                throw StemSeparationError.modelMismatch("outputs")
            }
            return MLShapedArray<Float>(converting: masks).scalars
        }
    }
}
