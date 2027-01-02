import Accelerate

/// How a separation network cuts its segment into STFT frames.
public enum SpectrogramFraming: String, Sendable {
    /// `torch.stft(center=True)`: reflect padding, periodic Hann, DC to Nyquist (MVSep Mega 53).
    case centered
    /// SC-Former: silence before and after so every sample is in `nfft / hop` frames, a Hann window
    /// without its zero end points, an even number of frames, no Nyquist bin.
    case zeroPadded = "zero-padded"

    func frames(length: Int, nfft: Int, hop: Int) -> Int {
        switch self {
        case .centered: return length / hop + 1
        case .zeroPadded:
            let frames = (length + hop - 1) / hop + nfft / hop - 1
            return frames + frames % 2
        }
    }

    func bins(nfft: Int) -> Int { self == .centered ? nfft / 2 + 1 : nfft / 2 }
}

/// STFT / iSTFT that match the networks' own transforms (not normalized). The Core ML models only
/// contain the networks; these two transforms run here.
///
/// Spectrogram layout (stereo, row-major): `[frames, bins, 2 channels, re/im]`.
final class RoFormerSpectrogram {
    let nfft: Int
    let hop: Int
    /// Samples per segment; a whole number of hops.
    let length: Int
    let framing: SpectrogramFraming
    let frames: Int
    let bins: Int
    /// Floats in one stereo spectrogram.
    var count: Int { frames * bins * 4 }

    private let window: [Float]
    /// Samples added before the segment.
    private let lead: Int
    /// 1 / Σ window² for the segment's samples.
    private let inverseEnvelope: [Float]
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup

    init?(nfft: Int, hop: Int, length: Int, framing: SpectrogramFraming = .centered) {
        guard hop > 0, nfft >= hop * 2, nfft % hop == 0, length > nfft, framing == .zeroPadded || length % hop == 0,
              let f = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nfft), .FORWARD),
              let i = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nfft), .INVERSE) else { return nil }
        self.nfft = nfft
        self.hop = hop
        self.length = length
        self.framing = framing
        let frames = framing.frames(length: length, nfft: nfft, hop: hop)
        let lead = framing == .centered ? nfft / 2 : nfft - hop
        self.frames = frames
        self.lead = lead
        bins = framing.bins(nfft: nfft)
        forwardSetup = f
        inverseSetup = i
        let open = framing == .zeroPadded ? 1.0 : 0
        let window = (0..<nfft).map { Float(0.5 - 0.5 * cos(2 * Double.pi * (Double($0) + open) / (Double(nfft) + open))) }
        self.window = window
        var envelope = [Float](repeating: 0, count: (frames - 1) * hop + nfft)
        for t in 0..<frames {
            for n in 0..<nfft { envelope[t * hop + n] += window[n] * window[n] }
        }
        inverseEnvelope = (0..<length).map { 1 / max(envelope[lead + $0], 1e-11) }
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    /// Writes `channel` (0 or 1) of a stereo spectrogram.
    func forward(_ signal: UnsafeBufferPointer<Float>, channel: Int, into spec: UnsafeMutablePointer<Float>) {
        precondition(signal.count == length)
        let total = (frames - 1) * hop + nfft
        let padded = framing == .centered
            ? Self.reflectPadded(Array(signal), by: lead)
            : [Float](repeating: 0, count: lead) + Array(signal) + [Float](repeating: 0, count: total - lead - length)
        let half = nfft / 2
        var scale: Float = 0.5 // vDSP's packed real DFT returns 2× the true DFT
        var frame = [Float](repeating: 0, count: nfft)
        var evens = [Float](repeating: 0, count: half), odds = evens
        var re = evens, im = evens
        padded.withUnsafeBufferPointer { p in
            for t in 0..<frames {
                vDSP_vmul(p.baseAddress! + t * hop, 1, window, 1, &frame, 1, vDSP_Length(nfft))
                Self.deinterleave(frame, evens: &evens, odds: &odds)
                vDSP_DFT_Execute(forwardSetup, evens, odds, &re, &im)
                let out = spec + t * bins * 4 + channel * 2
                vDSP_vsmul(re, 1, &scale, out, 4, vDSP_Length(half))
                vDSP_vsmul(im, 1, &scale, out + 1, 4, vDSP_Length(half))
                // Packed format: im[0] holds the (real) Nyquist bin.
                out[1] = 0
                if bins > half {
                    out[half * 4] = im[0] * scale
                    out[half * 4 + 1] = 0
                }
            }
        }
    }

    /// Inverse of one channel → `length` samples. `dropDC` zeroes bin 0, as the model does.
    func inverse(_ spec: UnsafePointer<Float>, channel: Int, dropDC: Bool, into output: UnsafeMutablePointer<Float>) {
        let half = nfft / 2
        var scale = 1 / Float(nfft) // vDSP's inverse returns nfft · irfft
        var re = [Float](repeating: 0, count: half), im = re
        var evens = re, odds = re
        var frame = [Float](repeating: 0, count: nfft)
        var ola = [Float](repeating: 0, count: (frames - 1) * hop + nfft)
        for t in 0..<frames {
            let source = spec + t * bins * 4 + channel * 2
            vDSP_vsmul(source, 4, &scale, &re, 1, vDSP_Length(half))
            vDSP_vsmul(source + 1, 4, &scale, &im, 1, vDSP_Length(half))
            if dropDC { re[0] = 0 }
            im[0] = bins > half ? source[half * 4] * scale : 0
            vDSP_DFT_Execute(inverseSetup, re, im, &evens, &odds)
            Self.interleave(evens: evens, odds: odds, into: &frame)
            ola.withUnsafeMutableBufferPointer { o in
                let start = o.baseAddress! + t * hop
                vDSP_vma(frame, 1, window, 1, start, 1, start, 1, vDSP_Length(nfft))
            }
        }
        ola.withUnsafeBufferPointer { o in
            vDSP_vmul(o.baseAddress! + lead, 1, inverseEnvelope, 1, output, 1, vDSP_Length(length))
        }
    }

    // MARK: - Helpers

    /// torch / numpy "reflect" padding (edge sample not repeated), the same amount on both sides.
    static func reflectPadded(_ x: [Float], by pad: Int) -> [Float] {
        let n = x.count
        precondition(pad < n, "reflect padding wider than the signal")
        guard pad > 0 else { return x }
        return x[1...pad].reversed() + x + x[(n - 1 - pad)..<(n - 1)].reversed()
    }

    private static func deinterleave(_ frame: [Float], evens: inout [Float], odds: inout [Float]) {
        let half = frame.count / 2
        frame.withUnsafeBufferPointer { f in
            f.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
                evens.withUnsafeMutableBufferPointer { e in
                    odds.withUnsafeMutableBufferPointer { o in
                        var split = DSPSplitComplex(realp: e.baseAddress!, imagp: o.baseAddress!)
                        vDSP_ctoz(c, 2, &split, 1, vDSP_Length(half))
                    }
                }
            }
        }
    }

    private static func interleave(evens: [Float], odds: [Float], into frame: inout [Float]) {
        let half = evens.count
        var one: Float = 1
        frame.withUnsafeMutableBufferPointer { f in
            vDSP_vsmul(evens, 1, &one, f.baseAddress!, 2, vDSP_Length(half))
            vDSP_vsmul(odds, 1, &one, f.baseAddress! + 1, 2, vDSP_Length(half))
        }
    }
}
