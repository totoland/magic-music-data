import AVFoundation
import Foundation

/// Result of tempo + downbeat detection.
public struct TempoEstimate: Sendable, Equatable {
    public var bpm: Double
    /// Time of the first downbeat (bar 1, beat 1) inside the first bar of the file.
    public var downbeatOffset: TimeInterval
    public var beatsPerBar: Int
    /// 0…1 — how sharply the onsets line up with the detected beat grid.
    public var confidence: Double
}

/// Offline BPM + downbeat detection for a single backing-track file.
///
/// Pipeline (transparent on purpose, so results can be reasoned about on stage):
/// 1. Mono → two bands (high = pre-emphasis, low ≈ <150 Hz kick/bass), energy per 5 ms hop.
/// 2. Onset strength = positive log-energy flux, minus a 0.4 s moving average.
/// 3. Coarse tempo = autocorrelation peak × a tempo prior centred on 120 BPM (+ 2× harmonic support).
/// 4. Fine tempo = fold the whole envelope at candidate periods (±1.5 %, 0.02 BPM steps);
///    the sharpest fold wins — long files therefore give very precise tempos.
/// 5. Downbeat = the beat phase with the most linear low-band (kick) energy at bar period.
/// Double-time guard: if alternate beats carry no low end, the tempo is halved.
public enum TempoAnalyzer {
    public static let envelopeRate = 200.0
    public static let foldedRange: ClosedRange<Double> = 70...180
    public static let minimumConfidence = 0.25

    public static func analyze(url: URL, beatsPerBar: Int = 4) throws -> TempoEstimate? {
        let env = try envelopes(url: url)
        return estimate(full: env.full, low: env.low, lowEnergy: env.lowEnergy, rate: env.rate, beatsPerBar: beatsPerBar)
    }

    // MARK: - 1–2. Onset envelopes

    struct Envelopes { var full: [Float]; var low: [Float]; var lowEnergy: [Float]; var rate: Double }

    static func envelopes(url: URL) throws -> Envelopes {
        let file = try AVAudioFile(forReading: url)
        let sampleRate = file.processingFormat.sampleRate
        let hop = max(1, Int((sampleRate / envelopeRate).rounded()))
        let rate = sampleRate / Double(hop)
        let channels = Int(file.processingFormat.channelCount)
        let chunk: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else {
            return Envelopes(full: [], low: [], lowEnergy: [], rate: rate)
        }

        let lowCoeff = Float(1 - exp(-2 * Double.pi * 150 / sampleRate))
        var lowState: Float = 0, previous: Float = 0
        var eHigh: Float = 0, eLow: Float = 0, count = 0
        var highEnergy: [Float] = [], lowEnergy: [Float] = []
        highEnergy.reserveCapacity(Int(Double(file.length) / Double(hop)) + 1)
        lowEnergy.reserveCapacity(highEnergy.capacity)

        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: chunk)
            let n = Int(buffer.frameLength)
            guard n > 0, let data = buffer.floatChannelData else { break }
            for i in 0..<n {
                var x: Float = 0
                for c in 0..<channels { x += data[c][i] }
                x /= Float(channels)
                let high = x - previous
                previous = x
                lowState += lowCoeff * (x - lowState)
                eHigh += high * high
                eLow += lowState * lowState
                count += 1
                if count == hop {
                    highEnergy.append(eHigh); lowEnergy.append(eLow)
                    eHigh = 0; eLow = 0; count = 0
                }
            }
        }
        let low = onsetStrength(lowEnergy, rate: rate)
        let high = onsetStrength(highEnergy, rate: rate)
        let full = zip(low, high).map { $0 + $1 }
        return Envelopes(full: full, low: low, lowEnergy: lowEnergy, rate: rate)
    }

    static func onsetStrength(_ energy: [Float], rate: Double) -> [Float] {
        guard energy.count > 2, let maxE = energy.max(), maxE > 0 else { return [] }
        let floor = maxE * 1e-5   // gate so silence/noise doesn't create fake onsets
        let logE = energy.map { log(max($0, floor)) }
        var flux = [Float](repeating: 0, count: logE.count)
        for i in 1..<logE.count { flux[i] = max(0, logE[i] - logE[i - 1]) }

        // Subtract a moving average (adaptive threshold), keep the positive part.
        let half = max(1, Int(0.2 * rate))
        var prefix = [Float](repeating: 0, count: flux.count + 1)
        for i in 0..<flux.count { prefix[i + 1] = prefix[i] + flux[i] }
        return (0..<flux.count).map { i in
            let lo = max(0, i - half), hi = min(flux.count, i + half + 1)
            let mean = (prefix[hi] - prefix[lo]) / Float(hi - lo)
            return max(0, flux[i] - mean)
        }
    }

    // MARK: - 3–5. Tempo, phase, downbeat

    static func estimate(full: [Float], low: [Float], lowEnergy: [Float], rate: Double, beatsPerBar: Int) -> TempoEstimate? {
        // Need a few seconds and real transients. Drum-driven tracks score ~40–80 onset units/s;
        // a held tone or pad scores ~10 from hop-alignment ripple alone.
        let seconds = Double(full.count) / rate
        guard seconds > 4, Double(full.reduce(0, +)) / seconds >= 20 else { return nil }

        // 3. Coarse: autocorrelation over 50–240 BPM with a log-normal prior at 120 BPM.
        let minLag = Int(rate * 60 / 240), maxLag = Int(rate * 60 / 50)
        guard maxLag * 2 < full.count else { return nil }
        let acf = autocorrelation(full, lags: minLag...(maxLag * 2))
        func acfAt(_ lag: Int) -> Float { acf[lag - minLag] }

        var bestLag = minLag, bestScore = -Float.infinity
        for lag in minLag...maxLag {
            let bpm = 60 * rate / Double(lag)
            let prior = Float(exp(-0.5 * pow(log2(bpm / 120) / 0.9, 2)))
            let score = (acfAt(lag) + 0.5 * acfAt(lag * 2)) * prior
            if score > bestScore { bestScore = score; bestLag = lag }
        }
        var lag = Double(bestLag)
        if bestLag > minLag, bestLag < maxLag {
            let a = acfAt(bestLag - 1), b = acfAt(bestLag), c = acfAt(bestLag + 1)
            let denominator = a - 2 * b + c
            if denominator != 0 { lag += Double(0.5 * (a - c) / denominator) }
        }
        var coarse = 60 * rate / lag
        while coarse < foldedRange.lowerBound { coarse *= 2 }
        while coarse > foldedRange.upperBound { coarse /= 2 }

        // 4. Fine: sharpest beat-synchronous fold.
        var best = (bpm: coarse, score: -Float.infinity, phase: 0.0, contrast: 0.0)
        let span = coarse * 0.015
        var candidate = coarse - span
        while candidate <= coarse + span {
            let period = 60 * rate / candidate
            let fold = foldPeak(full, period: period)
            if fold.score > best.score {
                best = (candidate, fold.score, fold.phase, fold.contrast)
            }
            candidate += 0.02
        }

        // Producers use integer tempos; snap if we're within measurement noise.
        var bpm = best.bpm
        let rounded = bpm.rounded()
        if abs(bpm - rounded) < 0.12 {
            let snapped = foldPeak(full, period: 60 * rate / rounded)
            if snapped.score >= best.score * 0.97 { bpm = rounded; best.phase = snapped.phase }
        }
        var period = 60 * rate / bpm
        let lowSignal = low.isEmpty ? full : low

        // Beats sit on the kick, not the hats: of the two half-beat phases, keep the one
        // with more low-band energy.
        let lowBeatFold = foldHistogram(lowSignal, period: period)
        let halfPhase = (best.phase + period / 2).truncatingRemainder(dividingBy: period)
        if smoothedValue(lowBeatFold, at: halfPhase) > smoothedValue(lowBeatFold, at: best.phase) {
            best.phase = halfPhase
        }

        // Double-time guard: if every other "beat" has (almost) no low end, those are
        // off-beat hats — the real tempo is half.
        if bpm / 2 >= foldedRange.lowerBound {
            let pairFold = foldHistogram(lowSignal, period: period * 2)
            let a = smoothedValue(pairFold, at: best.phase)
            let b = smoothedValue(pairFold, at: best.phase + period)
            let (strong, weak, strongPhase) = a >= b ? (a, b, best.phase) : (b, a, best.phase + period)
            if strong > 0, weak / strong < 0.15 {
                bpm /= 2
                period *= 2
                best.phase = strongPhase.truncatingRemainder(dividingBy: period)
            }
        }

        // 5. Downbeat: the beat whose first ~80 ms carries the most *linear* low-band energy
        //    at bar period (log flux is scale-invariant, so it can't tell an accented kick apart).
        let barPeriod = period * Double(beatsPerBar)
        let energySource = lowEnergy.isEmpty ? lowSignal : lowEnergy
        let energyFold = foldHistogram(energySource, period: barPeriod)
        let window = max(1, Int(0.08 * rate))
        var downbeatPhase = best.phase, strongest = -Float.infinity
        for k in 0..<beatsPerBar {
            let phase = (best.phase + Double(k) * period).truncatingRemainder(dividingBy: barPeriod)
            let start = Int(phase)
            var value: Float = 0
            for j in 0..<window { value += energyFold[(start + j) % energyFold.count] }
            if value > strongest { strongest = value; downbeatPhase = phase }
        }

        return TempoEstimate(
            bpm: (bpm * 100).rounded() / 100,
            downbeatOffset: downbeatPhase / rate,
            beatsPerBar: beatsPerBar,
            confidence: best.contrast
        )
    }

    static func autocorrelation(_ x: [Float], lags: ClosedRange<Int>) -> [Float] {
        let mean = x.reduce(0, +) / Float(x.count)
        let centered = x.map { $0 - mean }
        return lags.map { lag in
            var sum: Float = 0
            let n = centered.count - lag
            centered.withUnsafeBufferPointer { p in
                for i in 0..<n { sum += p[i] * p[i + lag] }
            }
            return sum / Float(max(1, n))
        }
    }

    static func foldHistogram(_ x: [Float], period: Double) -> [Float] {
        let bins = max(1, Int(period.rounded(.up)))
        var hist = [Float](repeating: 0, count: bins)
        for i in 0..<x.count {
            let bin = Int(Double(i).truncatingRemainder(dividingBy: period))
            hist[min(bin, bins - 1)] += x[i]
        }
        return hist
    }

    static func smoothedValue(_ hist: [Float], at position: Double) -> Float {
        let n = hist.count
        let i = Int(position) % n
        return hist[(i - 1 + n) % n] * 0.5 + hist[i] + hist[(i + 1) % n] * 0.5
    }

    /// Peak sharpness of the envelope folded at `period` frames.
    static func foldPeak(_ x: [Float], period: Double) -> (score: Float, phase: Double, contrast: Double) {
        let hist = foldHistogram(x, period: period)
        let n = hist.count
        var bestIndex = 0, bestValue = -Float.infinity
        for i in 0..<n {
            let v = smoothedValue(hist, at: Double(i))
            if v > bestValue { bestValue = v; bestIndex = i }
        }
        let mean = hist.reduce(0, +) / Float(n) * 2   // smoothing sums 2 bins' worth
        let contrast = bestValue > 0 ? Double((bestValue - mean) / bestValue) : 0
        // Sub-bin phase via parabola through the neighbours.
        let a = hist[(bestIndex - 1 + n) % n], b = hist[bestIndex], c = hist[(bestIndex + 1) % n]
        let d = a - 2 * b + c
        let offset = d != 0 ? Double(0.5 * (a - c) / d) : 0
        let phase = (Double(bestIndex) + max(-0.5, min(0.5, offset)) + period).truncatingRemainder(dividingBy: period)
        return (bestValue, phase, max(0, min(1, contrast)))
    }
}

/// Musical bar/beat grid derived from BPM + downbeat offset.
public struct BarGrid: Sendable, Equatable {
    public var bpm: Double
    public var downbeatOffset: TimeInterval
    public var beatsPerBar: Int

    public init(bpm: Double, downbeatOffset: TimeInterval = 0, beatsPerBar: Int = 4) {
        self.bpm = max(1, bpm)
        self.downbeatOffset = downbeatOffset
        self.beatsPerBar = max(1, beatsPerBar)
    }

    public var beatLength: TimeInterval { 60 / bpm }
    public var barLength: TimeInterval { beatLength * Double(beatsPerBar) }

    /// 1-based bar and beat. Bar 1 starts at `downbeatOffset`; a pickup before it is bar 0.
    public func position(at time: TimeInterval) -> (bar: Int, beat: Int) {
        let relative = time - downbeatOffset + 1e-6
        let barIndex = Int((relative / barLength).rounded(.down))
        let intoBar = relative - Double(barIndex) * barLength
        let beat = min(beatsPerBar, Int(intoBar / beatLength) + 1)
        return (barIndex + 1, beat)
    }

    /// Downbeat times within 0…duration (includes the pickup bar line if it lands ≥ 0).
    public func downbeats(upTo duration: TimeInterval) -> [TimeInterval] {
        guard duration > 0 else { return [] }
        let first = downbeatOffset - (downbeatOffset / barLength).rounded(.down) * barLength
        return Array(stride(from: first, through: duration, by: barLength))
    }

    public func nearestDownbeat(to time: TimeInterval) -> TimeInterval {
        let k = ((time - downbeatOffset) / barLength).rounded()
        return downbeatOffset + k * barLength
    }
}
