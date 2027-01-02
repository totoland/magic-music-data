import Foundation

/// One separated part of a song (vocals, drums, …) played in sync with the other stems.
/// The song's original full-mix file stays the source of truth for the waveform, tempo
/// analysis and as the fallback when stem files are missing.
public struct Stem: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    /// Display name, e.g. "VOCALS".
    public var name: String
    /// File name inside the library's Audio folder.
    public var fileName: String
    /// Persisted per song: a part the band plays live usually stays muted all night.
    public var isMuted: Bool
    /// Level trim in dB (`StemRules.gainRange`). Optional so older libraries decode; nil = 0 dB.
    public var gainDB: Double?

    /// Level in dB, 0 = as separated.
    public var gain: Double { gainDB ?? 0 }

    public init(id: UUID = UUID(), name: String, fileName: String, isMuted: Bool = false, gainDB: Double? = nil) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.isMuted = isMuted
        self.gainDB = gainDB
    }
}

public enum StemRules {
    /// One mute key per stem on the row under the cue keys: Q W E R T Y U I.
    public static let keys: [Character] = ["q", "w", "e", "r", "t", "y", "u", "i"]
    public static var maxStems: Int { keys.count }
    /// Stems must line up with the song: separated stems match to the sample, exported ones
    /// may carry a short tail. Anything further off is the wrong file.
    public static let durationTolerance: TimeInterval = 2

    /// Per-stem level: cut down to −24 dB, boost up to +6 dB (2×). More boost would clip the
    /// summed mix on the PA; turn the other stems down instead.
    public static let gainRange: ClosedRange<Double> = -24...6
    /// Step for the − / + buttons.
    public static let gainStep: Double = 1

    /// Clamped to `gainRange`, rounded to 0.5 dB so saved levels read cleanly.
    public static func clampedGain(_ dB: Double) -> Double {
        guard dB.isFinite else { return 0 }
        return (min(max(dB, gainRange.lowerBound), gainRange.upperBound) * 2).rounded() / 2
    }

    /// "+3 dB", "−4.5 dB", "0 dB".
    public static func gainLabel(_ dB: Double) -> String {
        let value = clampedGain(dB)
        if value == 0 { return "0 dB" }
        let magnitude = abs(value)
        let number = magnitude == magnitude.rounded() ? String(Int(magnitude)) : String(format: "%.1f", magnitude)
        return (value > 0 ? "+" : "\u{2212}") + number + " dB"
    }

    /// Canonical order so the same part always lands on the same key.
    static let order = ["VOCALS", "BACKING VOX", "DRUMS", "PERC", "BASS", "GUITAR", "PIANO", "KEYS",
                        "SYNTH", "STRINGS", "BRASS", "OTHER"]

    private static let keywords: [(match: [String], name: String)] = [
        (["vocals", "vocal", "vox", "voice", "lead"], "VOCALS"),
        (["bgv", "backing", "choir", "harmony", "harmonies"], "BACKING VOX"),
        (["drums", "drum", "kit"], "DRUMS"),
        (["perc", "percussion"], "PERC"),
        (["bass"], "BASS"),
        (["guitar", "guitars", "gtr", "gtrs"], "GUITAR"),
        (["piano"], "PIANO"),
        (["keys", "keyboard", "keyboards", "organ"], "KEYS"),
        (["synth", "synths", "pad", "pads"], "SYNTH"),
        (["strings", "string"], "STRINGS"),
        (["brass", "horns", "horn"], "BRASS"),
        (["other", "rest", "instrumental", "music"], "OTHER")
    ]

    /// Stem name from a file name: AI SPLIT and Demucs ("vocals.wav", "no_vocals.wav"),
    /// Logic Stem Splitter / DAW exports ("Night Runner - Vocals.wav", "song_gtr_L.aif").
    public static func name(fromFileName fileName: String) -> String {
        let base = (fileName as NSString).deletingPathExtension
        let tokens = base.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if let noIndex = tokens.firstIndex(of: "no"), noIndex + 1 < tokens.count,
           let rest = keywordName(tokens[noIndex + 1]) {
            return "NO \(rest)"
        }
        // Prefer the last matching word ("Night Runner - Lead Vocals" → VOCALS, not the title).
        for token in tokens.reversed() {
            if let name = keywordName(token) { return name }
        }
        let tail = base.components(separatedBy: " - ").last ?? base
        let cleaned = tail.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return cleaned.isEmpty ? "STEM" : String(cleaned.prefix(14))
    }

    private static func keywordName(_ token: String) -> String? {
        keywords.first { $0.match.contains(token) }?.name
    }

    public static func sorted(_ stems: [Stem]) -> [Stem] {
        stems.enumerated().sorted { a, b in
            let ia = order.firstIndex(of: a.element.name) ?? order.count
            let ib = order.firstIndex(of: b.element.name) ?? order.count
            return ia != ib ? ia < ib : a.offset < b.offset
        }.map(\.element)
    }

    /// Duplicate names get a number so every key is distinguishable ("GUITAR", "GUITAR 2").
    public static func uniquelyNamed(_ stems: [Stem]) -> [Stem] {
        var seen: [String: Int] = [:]
        return stems.map { stem in
            var stem = stem
            let count = (seen[stem.name] ?? 0) + 1
            seen[stem.name] = count
            if count > 1 { stem.name = "\(stem.name) \(count)" }
            return stem
        }
    }

    public static func keyLabel(at index: Int) -> String {
        keys.indices.contains(index) ? String(keys[index]).uppercased() : ""
    }
}
