import AVFoundation
import Foundation

/// What the click track should do on the next start.
public struct ClickPlan: Sendable, Equatable {
    /// Click on every beat of the song's bar grid while playing.
    public var metronome: Bool
    /// One bar of clicks (1-2-3-4) before the music starts from a stopped/paused state.
    public var countIn: Bool
    /// The song's grid; count-in falls back to `fallbackBPM` in 4/4 without one.
    public var grid: BarGrid?
    public var volume: Float
    public var fallbackBPM: Double

    public init(metronome: Bool = false, countIn: Bool = false, grid: BarGrid? = nil,
                volume: Float = 0.8, fallbackBPM: Double = 120) {
        self.metronome = metronome
        self.countIn = countIn
        self.grid = grid
        self.volume = volume
        self.fallbackBPM = fallbackBPM
    }

    public var countInBeats: Int { grid?.beatsPerBar ?? 4 }
    public var countInBeatLength: TimeInterval { 60 / (grid?.bpm ?? fallbackBPM) }
    public var countInDuration: TimeInterval { Double(countInBeats) * countInBeatLength }
}

public struct ClickEvent: Sendable, Equatable {
    /// Seconds from the start of the click timeline (= the moment the count-in starts).
    public var time: TimeInterval
    /// Beat 1 of a bar (higher, louder click).
    public var accent: Bool
}

/// Pure scheduling math: where clicks go relative to the music. Kept separate from
/// AVAudioEngine so timing is unit-testable without an audio device.
public enum ClickScheduler {
    public static let maxEvents = 5_000

    /// - Parameters:
    ///   - musicStart: song position (s) where the music begins.
    ///   - withCountIn: prepend a count-in (only when starting from silence).
    /// - Returns: click events and how long the music must wait before starting.
    public static func events(plan: ClickPlan, musicStart: TimeInterval, duration: TimeInterval,
                              withCountIn: Bool) -> (events: [ClickEvent], countInDuration: TimeInterval) {
        var events: [ClickEvent] = []
        let lead = withCountIn ? plan.countInDuration : 0

        if withCountIn {
            for k in 0..<plan.countInBeats {
                events.append(ClickEvent(time: Double(k) * plan.countInBeatLength, accent: k == 0))
            }
        }

        if plan.metronome, let grid = plan.grid {
            let beat = grid.beatLength
            var n = Int(((musicStart - grid.downbeatOffset) / beat - 1e-6).rounded(.up))
            while events.count < maxEvents {
                let t = grid.downbeatOffset + Double(n) * beat
                if t > duration { break }
                let barBeat = ((n % grid.beatsPerBar) + grid.beatsPerBar) % grid.beatsPerBar
                events.append(ClickEvent(time: lead + (t - musicStart), accent: barBeat == 0))
                n += 1
            }
        }
        return (events, lead)
    }
}

/// Synthesised click samples (no bundled audio assets).
enum ClickSound {
    static func buffer(format: AVAudioFormat, frequency: Double, gain: Float, length: Double = 0.04) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(length * format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let sr = format.sampleRate
        for c in 0..<Int(format.channelCount) {
            let out = buffer.floatChannelData![c]
            for i in 0..<Int(frames) {
                let t = Double(i) / sr
                let attack = min(1, t / 0.001)               // 1 ms attack: no click-of-the-click
                let envelope = attack * exp(-t * 95)
                out[i] = gain * Float(sin(2 * .pi * frequency * t) * envelope)
            }
        }
        return buffer
    }
}
