import Foundation

/// Key change (transpose) rules: range, labels, and key-name spelling. Pure, so it's tested
/// without audio. The pitch shift itself is one `AVAudioUnitTimePitch` after the song bus
/// (see `AudioEnginePlayer`), so the full mix and every stem move together.
public enum KeyRules {
    /// ±6 semitones covers "a tone down for the singer" up to a tritone either way. Beyond
    /// that, time-stretch artifacts (smeared drums, chipmunk/growl vocals) are audible on a PA.
    public static let range: ClosedRange<Int> = -6...6

    public static func clamped(_ semitones: Int) -> Int {
        min(max(semitones, range.lowerBound), range.upperBound)
    }

    /// "+2", "−3" (U+2212 minus, like the dB labels), "0".
    public static func label(_ semitones: Int) -> String {
        semitones > 0 ? "+\(semitones)" : semitones < 0 ? "\u{2212}\(-semitones)" : "0"
    }

    private static let sharpNames = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
    private static let flatNames = ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"]
    private static let naturals: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]

    /// Moves a key name by `semitones`, keeping its suffix ("m", "maj", " minor"…).
    /// Spelled with flats when the original used a flat, else sharps. Accepts #/b as well as ♯/♭.
    /// nil when the text doesn't start with a note name (free text such as "?" stays as is).
    public static func transposed(_ key: String, by semitones: Int) -> String? {
        let trimmed = key.trimmingCharacters(in: .whitespaces)
        // Upper-case note letter only: "drop D" or "dorian" are free text, not a key.
        guard let first = trimmed.first, let natural = naturals[first] else { return nil }
        var rest = trimmed.dropFirst()
        var pitch = natural
        var usesFlats = false
        if let accidental = rest.first {
            switch accidental {
            case "♯", "#": pitch += 1; rest = rest.dropFirst()
            case "♭", "b": pitch -= 1; usesFlats = true; rest = rest.dropFirst()
            default: break
            }
        }
        // What follows must be a quality ("m", "maj", " minor"…), not more letters ("Dorian").
        if let next = rest.first, next.isLetter, next != "m" { return nil }
        let index = ((pitch + semitones) % 12 + 12) % 12
        return (usesFlats ? flatNames : sharpNames)[index] + rest
    }
}
