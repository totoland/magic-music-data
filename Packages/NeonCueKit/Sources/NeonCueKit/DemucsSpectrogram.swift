import Accelerate

/// STFT / iSTFT that match HTDemucs `_spec` / `_ispec` bit-for-bit in layout and scale
/// (torch.stft / torch.istft with `normalized=True`, periodic Hann, `center=True` reflect padding).
/// The Core ML model only contains the network; these two transforms run here.
///
/// Spectrogram layout (one channel): `bins × frames`, row-major (`f * frames + t`).
/// `bins = nfft / 2` (the Nyquist bin is dropped, as in HTDemucs).
final class DemucsSpectrogram {
    let nfft: Int
    let hop: Int
    /// Samples per segment (the model's training length).
    let length: Int
    /// STFT frames per segment: ceil(length / hop).
    let frames: Int
    var bins: Int { nfft / 2 }

    private let window: [Float]
    /// Synthesis window: vDSP's inverse gives nfft·irfft(Z), and torch `normalized` multiplies Z
    /// by sqrt(nfft) first, so frames are scaled by 1/sqrt(nfft).
    private let synthesisWindow: [Float]
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup
    /// 1 / Σ window² for the samples `_ispec` keeps.
    private let inverseEnvelope: [Float]
    /// HTDemucs extra padding on each side: hop / 2 * 3.
    private var demucsPad: Int { hop / 2 * 3 }

    init?(nfft: Int, hop: Int, length: Int) {
        guard nfft == hop * 4, length > nfft,
              let f = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nfft), .FORWARD),
              let i = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(nfft), .INVERSE) else { return nil }
        self.nfft = nfft
        self.hop = hop
        self.length = length
        self.frames = (length + hop - 1) / hop
        forwardSetup = f
        inverseSetup = i
        window = (0..<nfft).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(nfft))) }
        synthesisWindow = window.map { $0 / Float(Double(nfft).squareRoot()) }

        // torch.istft divides by the summed squared window of every frame it was given,
        // including the 2 + 2 zero frames `_ispec` pads around the segment.
        let paddedFrames = frames + 4
        var envelope = [Float](repeating: 0, count: nfft + hop * (paddedFrames - 1))
        for t in 0..<paddedFrames {
            for n in 0..<nfft { envelope[t * hop + n] += window[n] * window[n] }
        }
        let first = nfft / 2 + hop / 2 * 3
        inverseEnvelope = (0..<length).map { 1 / max(envelope[first + $0], 1e-11) }
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    /// `_spec` for one channel: writes `bins × frames` real and imaginary parts.
    func forward(_ signal: UnsafeBufferPointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        precondition(signal.count == length)
        // HTDemucs reflect-pads to a whole number of hops (+1.5 hop each side), then torch.stft
        // reflect-pads nfft/2 more (center=True). Frames 2..<2+frames are kept.
        let inner = Self.reflectPadded(Array(signal), left: demucsPad, right: demucsPad + frames * hop - length)
        let padded = Self.reflectPadded(inner, left: nfft / 2, right: nfft / 2)

        let half = nfft / 2
        // vDSP's packed real DFT returns 2× the true DFT; torch `normalized` scales by nfft^-0.5.
        var scale = Float(0.5 / Double(nfft).squareRoot())
        var frame = [Float](repeating: 0, count: nfft)
        var evens = [Float](repeating: 0, count: half), odds = evens
        var outRe = evens, outIm = evens
        padded.withUnsafeBufferPointer { p in
            for t in 0..<frames {
                vDSP_vmul(p.baseAddress! + (t + 2) * hop, 1, window, 1, &frame, 1, vDSP_Length(nfft))
                Self.deinterleave(frame, evens: &evens, odds: &odds)
                vDSP_DFT_Execute(forwardSetup, evens, odds, &outRe, &outIm)
                // Bin 0: DC in outRe[0] (outIm[0] holds Nyquist, which HTDemucs drops).
                re[t] = outRe[0] * scale
                im[t] = 0
                outRe.withUnsafeBufferPointer { r in
                    vDSP_vsmul(r.baseAddress! + 1, 1, &scale, re + frames + t, vDSP_Stride(frames), vDSP_Length(half - 1))
                }
                outIm.withUnsafeBufferPointer { i in
                    vDSP_vsmul(i.baseAddress! + 1, 1, &scale, im + frames + t, vDSP_Stride(frames), vDSP_Length(half - 1))
                }
            }
        }
    }

    /// `_ispec` for one channel: `bins × frames` complex → `length` samples.
    func inverse(re: UnsafePointer<Float>, im: UnsafePointer<Float>, into output: UnsafeMutablePointer<Float>) {
        let half = nfft / 2
        let paddedFrames = frames + 4
        var ola = [Float](repeating: 0, count: nfft + hop * (paddedFrames - 1))
        var inRe = [Float](repeating: 0, count: half), inIm = inRe
        var evens = inRe, odds = inRe
        var frame = [Float](repeating: 0, count: nfft)
        var one: Float = 1
        for t in 0..<frames {
            inRe[0] = re[t]
            inIm[0] = 0 // packed Nyquist (the zero bin `_ispec` pads back in)
            inRe.withUnsafeMutableBufferPointer { r in
                vDSP_vsmul(re + frames + t, vDSP_Stride(frames), &one, r.baseAddress! + 1, 1, vDSP_Length(half - 1))
            }
            inIm.withUnsafeMutableBufferPointer { i in
                vDSP_vsmul(im + frames + t, vDSP_Stride(frames), &one, i.baseAddress! + 1, 1, vDSP_Length(half - 1))
            }
            vDSP_DFT_Execute(inverseSetup, inRe, inIm, &evens, &odds)
            Self.interleave(evens: evens, odds: odds, into: &frame)
            let start = (t + 2) * hop
            ola.withUnsafeMutableBufferPointer { o in
                vDSP_vma(frame, 1, synthesisWindow, 1, o.baseAddress! + start, 1, o.baseAddress! + start, 1, vDSP_Length(nfft))
            }
        }
        let first = nfft / 2 + demucsPad
        ola.withUnsafeBufferPointer { o in
            vDSP_vmul(o.baseAddress! + first, 1, inverseEnvelope, 1, output, 1, vDSP_Length(length))
        }
    }

    // MARK: - Helpers

    /// torch / numpy "reflect" padding (edge sample not repeated).
    static func reflectPadded(_ x: [Float], left: Int, right: Int) -> [Float] {
        let n = x.count
        precondition(left < n && right < n, "reflect padding wider than the signal")
        var out = [Float](repeating: 0, count: n + left + right)
        out.replaceSubrange(left..<(left + n), with: x)
        out.replaceSubrange(0..<left, with: x[1...left].reversed())
        out.replaceSubrange((left + n)..<(left + n + right), with: x[(n - 1 - right)..<(n - 1)].reversed())
        return out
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
        evens.withUnsafeBufferPointer { e in
            odds.withUnsafeBufferPointer { o in
                frame.withUnsafeMutableBufferPointer { f in
                    f.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { c in
                        var split = DSPSplitComplex(realp: UnsafeMutablePointer(mutating: e.baseAddress!),
                                                    imagp: UnsafeMutablePointer(mutating: o.baseAddress!))
                        vDSP_ztoc(&split, 1, c, 2, vDSP_Length(half))
                    }
                }
            }
        }
    }
}
