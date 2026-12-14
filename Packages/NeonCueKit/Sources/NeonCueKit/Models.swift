import Foundation

/// A named jump point inside a song's single audio file.
public struct Cue: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var time: TimeInterval

    public init(id: UUID = UUID(), name: String, time: TimeInterval) {
        self.id = id
        self.name = name
        self.time = time
    }
}

/// One song = one full-mix audio file, optionally with separated stems that play in its place
/// (see `Stem`, docs/adr/0002-stems.md).
public struct Song: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var title: String
    public var artist: String
    /// File name inside the library's Audio folder.
    public var fileName: String
    public var duration: TimeInterval
    public var bpm: Double?
    public var key: String?
    /// Time signature numerator (4 = 4/4). Optional for backward-compatible decoding.
    public var beatsPerBar: Int?
    /// Where bar 1 beat 1 falls in the file (seconds).
    public var downbeatOffset: TimeInterval?
    /// Short human description, e.g. "WAV · STEREO".
    public var formatDescription: String
    /// Always kept sorted by time. Index i is triggered by shortcut key i+1.
    public var cues: [Cue]
    /// Separated parts played instead of the full mix when present. Optional so older
    /// libraries still decode; nil/empty = play `fileName`.
    public var stems: [Stem]?
    /// true = play the full-mix file even though stems exist (STEMS / FULL MIX switch; the stem
    /// files are kept). Optional so older libraries decode; nil = play the stems.
    public var playsFullMix: Bool?
    /// Key change in semitones (−6…+6), applied to the full mix or the stems alike; tempo and the
    /// bar grid are unchanged. Optional so older libraries decode; nil = original key.
    public var transposeSemitones: Int?

    public var hasStems: Bool { !(stems ?? []).isEmpty }
    /// Current key change in semitones (0 = original key).
    public var transpose: Int { transposeSemitones ?? 0 }
    /// The song's key after the key change ("G♯m" for "F♯m" +2); free-text keys get the shift
    /// appended ("drop D +2"); nil when the key is unknown.
    public var playingKey: String? {
        guard let key, !key.isEmpty else { return nil }
        if let moved = KeyRules.transposed(key, by: transpose) { return moved }
        return transpose == 0 ? key : "\(key) \(KeyRules.label(transpose))"
    }
    /// The stems are what plays (they exist and the song isn't switched to its full mix).
    public var usesStems: Bool { hasStems && playsFullMix != true }

    public init(
        id: UUID = UUID(),
        title: String,
        artist: String = "",
        fileName: String,
        duration: TimeInterval,
        bpm: Double? = nil,
        key: String? = nil,
        beatsPerBar: Int? = nil,
        downbeatOffset: TimeInterval? = nil,
        formatDescription: String = "",
        cues: [Cue] = [],
        stems: [Stem]? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.fileName = fileName
        self.duration = duration
        self.bpm = bpm
        self.key = key
        self.beatsPerBar = beatsPerBar
        self.downbeatOffset = downbeatOffset
        self.formatDescription = formatDescription
        self.cues = CueRules.sorted(cues)
        self.stems = stems
    }

    /// Bar/beat grid, available once a BPM is known.
    public var grid: BarGrid? {
        guard let bpm, bpm > 0 else { return nil }
        return BarGrid(bpm: bpm, downbeatOffset: downbeatOffset ?? 0, beatsPerBar: beatsPerBar ?? 4)
    }

    public var timeSignature: String { "\(beatsPerBar ?? 4)/4" }

    public mutating func apply(_ tempo: TempoEstimate) {
        bpm = tempo.bpm
        downbeatOffset = tempo.downbeatOffset
        beatsPerBar = tempo.beatsPerBar
    }

    public var initials: String {
        let letters = title.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" })
            .prefix(2)
            .compactMap(\.first)
        return letters.isEmpty ? "♪" : String(letters).uppercased()
    }
}

/// Performer preferences that persist with the show.
public struct ShowSettings: Codable, Sendable, Equatable {
    public var metronome: Bool
    public var countIn: Bool
    public var clickVolume: Float
    /// nil = `.withMusic`. Optional so older libraries still decode.
    public var clickRoute: ClickRoute?
    /// macOS output device UID; nil = system default.
    public var outputDeviceUID: String?

    public init(metronome: Bool = false, countIn: Bool = false, clickVolume: Float = 0.8,
                clickRoute: ClickRoute? = nil, outputDeviceUID: String? = nil) {
        self.metronome = metronome
        self.countIn = countIn
        self.clickVolume = clickVolume
        self.clickRoute = clickRoute
        self.outputDeviceUID = outputDeviceUID
    }
}

/// The persisted library. Song order is the setlist order.
public struct LibraryDocument: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    public var setlistName: String
    public var songs: [Song]
    /// Optional so libraries saved before settings existed still decode.
    public var settings: ShowSettings?

    public init(version: Int = LibraryDocument.currentVersion, setlistName: String = "Tonight",
                songs: [Song] = [], settings: ShowSettings? = nil) {
        self.version = version
        self.setlistName = setlistName
        self.songs = songs
        self.settings = settings
    }

    public var totalDuration: TimeInterval { songs.reduce(0) { $0 + $1.duration } }
}
