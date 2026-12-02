import Foundation

/// Pure cue logic, kept free of UI/audio so it is trivially testable.
public enum CueRules {
    /// Keys 1–9 map to cue slots.
    public static let maxCues = 9
    /// Two cues closer than this are considered the same point.
    public static let minimumSpacing: TimeInterval = 0.25

    public enum AddError: Error, Equatable, Sendable {
        case limitReached
        case tooClose(existing: String)
        case outOfRange
    }

    public static func sorted(_ cues: [Cue]) -> [Cue] {
        cues.sorted { $0.time < $1.time }
    }

    /// Index of the cue whose section contains `time`, or nil before the first cue.
    public static func activeIndex(in cues: [Cue], at time: TimeInterval) -> Int? {
        // Small tolerance so a jump to exactly cue.time highlights that cue.
        cues.lastIndex { $0.time <= time + 0.005 }
    }

    /// Returns the new cue list with a cue inserted at `time`.
    public static func adding(
        to cues: [Cue],
        at time: TimeInterval,
        duration: TimeInterval,
        name: String? = nil
    ) throws(AddError) -> (cues: [Cue], added: Cue) {
        guard cues.count < maxCues else { throw .limitReached }
        guard time >= 0, time <= duration else { throw .outOfRange }
        if let clash = cues.first(where: { abs($0.time - time) < minimumSpacing }) {
            throw .tooClose(existing: clash.name)
        }
        let cue = Cue(name: name ?? defaultName(for: cues), time: time)
        return (sorted(cues + [cue]), cue)
    }

    static func defaultName(for cues: [Cue]) -> String {
        var n = cues.count + 1
        while cues.contains(where: { $0.name == "CUE \(n)" }) { n += 1 }
        return "CUE \(n)"
    }
}

public enum TimeFormat {
    /// 03:44
    public static func minutesSeconds(_ t: TimeInterval) -> String {
        let s = max(0, Int(t.isFinite ? t : 0))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// 03:44.7
    public static func withTenths(_ t: TimeInterval) -> String {
        let clamped = max(0, t.isFinite ? t : 0)
        let tenths = Int((clamped * 10).rounded(.down)) % 10
        return "\(minutesSeconds(clamped)).\(tenths)"
    }
}
