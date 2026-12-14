import AVFoundation
import Accelerate

/// Renders what a song plays — its stems with their mutes and levels, or its full mix — to an
/// M4A (AAC) file. Offline: an `AVAudioEngine` in manual rendering mode with the same graph as
/// live playback (player → 1-band EQ `globalGain` → song bus → TimePitch → main mixer), so the
/// file sounds like the deck, key change included.
///
/// Two passes: render to a float temp file while measuring the peak, then encode. Boosted stems
/// can sum past full scale; the whole file is turned down just enough instead of clipping.
public enum MixExport {
    public struct Track: Sendable, Equatable {
        public var url: URL
        public var gainDB: Double
        public var isMuted: Bool

        public init(url: URL, gainDB: Double = 0, isMuted: Bool = false) {
            self.url = url
            self.gainDB = gainDB
            self.isMuted = isMuted
        }
    }

    public struct Result: Sendable, Equatable {
        public var duration: TimeInterval
        /// dB the mix was turned down to stay under full scale (0 = untouched).
        public var reductionDB: Double
    }

    public enum Failure: Error, Equatable, LocalizedError {
        case nothingAudible
        case unreadable(String)
        case renderFailed

        public var errorDescription: String? {
            switch self {
            case .nothingAudible: "every stem is muted"
            case .unreadable(let name): "\(name) is missing or unreadable"
            case .renderFailed: "the mix could not be rendered"
            }
        }
    }

    /// AAC at 256 kbit/s: transparent for rehearsal and band mixes, ~2 MB per minute.
    public static let bitRate = 256_000
    static let minSampleRate: Double = 44_100
    static let maxSampleRate: Double = 48_000
    static let headroom: Float = 0.999
    static let chunk: AVAudioFrameCount = 4096

    /// The tracks a song exports: what it would play right now.
    public static func tracks(for song: Song, store: LibraryStore) -> [Track] {
        if song.usesStems, let stems = song.stems {
            return stems.map { Track(url: store.audioURL(for: $0), gainDB: $0.gain, isMuted: $0.isMuted) }
        }
        return [Track(url: store.audioURL(for: song))]
    }

    /// "Night Runner (no VOCALS)", "Night Runner (stem mix)" when only levels changed,
    /// "Night Runner" for the full mix or untouched stems; a key change adds "(key +2)".
    public static func suggestedName(for song: Song) -> String {
        let title = sanitized(song.title.isEmpty ? "Mix" : song.title)
        let key = song.transpose == 0 ? "" : " (key \(KeyRules.label(song.transpose)))"
        guard song.usesStems, let stems = song.stems else { return title + key }
        let muted = stems.filter(\.isMuted).map(\.name)
        if !muted.isEmpty { return "\(title) (no \(muted.joined(separator: ", ")))" + key }
        if stems.contains(where: { $0.gain != 0 }) { return "\(title) (stem mix)" + key }
        return title + key
    }

    static func sanitized(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Renders `tracks` to `output` (.m4a), shifted by `transpose` semitones. Muted tracks are left
    /// out. Checks `Task.isCancelled` between chunks and throws `CancellationError`. `progress` gets 0…1.
    @discardableResult
    public static func render(_ tracks: [Track], transpose: Int = 0, to output: URL,
                              progress: @Sendable (Double) -> Void = { _ in }) throws -> Result {
        let audible = tracks.filter { !$0.isMuted }
        guard !audible.isEmpty else { throw Failure.nothingAudible }
        let files = try audible.map { track in
            do { return try AVAudioFile(forReading: track.url) } catch {
                throw Failure.unreadable(track.url.lastPathComponent)
            }
        }

        // 44.1–48 kHz: the AAC encoder refuses 256 kbit/s at lower rates (22.05 kHz files exist),
        // and doesn't take higher ones. The mixer resamples.
        let rate = min(max(files.map(\.processingFormat.sampleRate).max() ?? 44_100, minSampleRate), maxSampleRate)
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let totalFrames = AVAudioFramePosition(files.map { Double($0.length) / $0.processingFormat.sampleRate }.max()! * rate)

        // Pass 1: render the mix to a float temp file, measuring the peak.
        let temp = FileManager.default.temporaryDirectory.appending(path: "NeonCue-Export-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: temp) }
        var peak: Float = 0
        do {
            let engine = AVAudioEngine()
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: chunk)
            var players: [AVAudioPlayerNode] = []
            let bus = AVAudioMixerNode()
            let pitch = AVAudioUnitTimePitch()
            pitch.pitch = Float(KeyRules.clamped(transpose) * 100)
            pitch.bypass = transpose == 0
            engine.attach(bus)
            engine.attach(pitch)
            engine.connect(bus, to: pitch, format: format)
            engine.connect(pitch, to: engine.mainMixerNode, format: format)
            for (file, track) in zip(files, audible) {
                let player = AVAudioPlayerNode()
                let stage = AVAudioUnitEQ(numberOfBands: 1)
                stage.bands[0].bypass = true
                stage.globalGain = Float(StemRules.clampedGain(track.gainDB))
                engine.attach(player)
                engine.attach(stage)
                engine.connect(player, to: stage, format: file.processingFormat)
                engine.connect(stage, to: bus, fromBus: 0, toBus: bus.nextAvailableInputBus, format: file.processingFormat)
                player.scheduleFile(file, at: nil)
                players.append(player)
            }
            try engine.start()
            defer { engine.stop() }
            players.forEach { $0.play() }

            let mixFile = try AVAudioFile(forWriting: temp, settings: format.settings,
                                          commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: chunk)!
            while engine.manualRenderingSampleTime < totalFrames {
                try Task.checkCancellation()
                let frames = AVAudioFrameCount(min(AVAudioFramePosition(chunk), totalFrames - engine.manualRenderingSampleTime))
                switch try engine.renderOffline(frames, to: buffer) {
                case .success:
                    peak = max(peak, Self.peak(of: buffer))
                    try mixFile.write(from: buffer)
                default:
                    // Offline rendering from files never waits on input; anything else is a failure
                    // (and retrying could spin forever).
                    throw Failure.renderFailed
                }
                progress(0.8 * Double(engine.manualRenderingSampleTime) / Double(max(totalFrames, 1)))
            }
        }

        // Pass 2: scale under full scale if needed, encode AAC.
        let scale: Float = peak > headroom ? headroom / peak : 1
        try? FileManager.default.removeItem(at: output)
        let mix = try AVAudioFile(forReading: temp, commonFormat: .pcmFormatFloat32, interleaved: false)
        let encoder = try AVAudioFile(forWriting: output, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: bitRate
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: mix.processingFormat, frameCapacity: chunk)!
        while mix.framePosition < mix.length {
            try Task.checkCancellation()
            try mix.read(into: buffer, frameCount: chunk)
            if buffer.frameLength == 0 { break }
            if scale != 1, let channels = buffer.floatChannelData {
                for ch in 0..<Int(buffer.format.channelCount) {
                    var s = scale
                    vDSP_vsmul(channels[ch], 1, &s, channels[ch], 1, vDSP_Length(buffer.frameLength))
                }
            }
            try encoder.write(from: buffer)
            progress(0.8 + 0.2 * Double(mix.framePosition) / Double(max(mix.length, 1)))
        }
        progress(1)
        return Result(duration: Double(totalFrames) / rate,
                      reductionDB: scale < 1 ? Double(-20 * log10(scale)) : 0)
    }

    private static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else { return 0 }
        var result: Float = 0
        for ch in 0..<Int(buffer.format.channelCount) {
            var value: Float = 0
            vDSP_maxmgv(channels[ch], 1, &value, vDSP_Length(buffer.frameLength))
            result = max(result, value)
        }
        return result
    }
}
