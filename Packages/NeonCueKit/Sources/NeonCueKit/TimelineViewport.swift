import Foundation

/// The visible window of the waveform timeline (view-only state: zooming or panning never touches
/// playback, so it is allowed under Stage Lock).
///
/// Times are seconds into the song. `x(for:width:)` / `time(at:width:)` map between song time and
/// points across a timeline `width` points wide.
public struct TimelineViewport: Equatable, Sendable {
    /// Narrowest window: ~4 s is about two bars at 120 BPM, and matches the peak resolution.
    public static let minimumLength: TimeInterval = 4
    /// Zoom buttons / shortcuts step by this factor.
    public static let zoomStep = 2.0
    /// While playing, the view pages when the playhead crosses this fraction of the window…
    static let pageEdge = 0.92
    /// …and lands it this far in from the left edge.
    static let pageLead = 0.08
    /// Under this many points of distance, a new cue snaps to the nearest bar while zoomed.
    public static let snapDistance = 12.0

    public private(set) var duration: TimeInterval
    public private(set) var start: TimeInterval
    public private(set) var length: TimeInterval

    public init(duration: TimeInterval = 0) {
        let d = duration.isFinite ? max(0, duration) : 0
        self.duration = d
        start = 0
        length = d
    }

    public var end: TimeInterval { start + length }
    /// 1 = whole song visible.
    public var zoom: Double { length > 0 ? duration / length : 1 }
    public var isZoomed: Bool { duration > 0 && length < duration - 1e-6 }
    public var canZoomIn: Bool { duration > 0 && length > minimumLength + 1e-6 }
    private var minimumLength: TimeInterval { min(duration, Self.minimumLength) }

    // MARK: Zoom & pan

    public mutating func fit() { self = TimelineViewport(duration: duration) }

    /// Zooms by `factor` (> 1 = in), keeping `anchor` at the same place on screen.
    /// An anchor outside the window zooms around the window's center.
    public mutating func zoom(by factor: Double, anchor: TimeInterval) {
        guard duration > 0, factor.isFinite, factor > 0 else { return }
        let newLength = min(duration, max(minimumLength, length / factor))
        let ratio = length > 0 && contains(anchor) ? (anchor - start) / length : 0.5
        let pivot = contains(anchor) ? anchor : start + length / 2
        length = newLength
        setStart(pivot - ratio * newLength)
    }

    public mutating func pan(by seconds: TimeInterval) { setStart(start + seconds) }

    /// Puts `time` in the middle of the window (clamped to the song).
    public mutating func center(on time: TimeInterval) { setStart(time - length / 2) }

    public mutating func setStart(_ newStart: TimeInterval) {
        guard newStart.isFinite else { return }
        start = min(max(0, newStart), max(0, duration - length))
    }

    /// Keeps the playhead in view without fighting the user:
    /// - playing forward across the right edge pages the window (DAW-style "catch"),
    /// - a jump (cue, stop, seek) to a time outside the window brings it into view,
    /// - small steps while the user has panned away leave the window alone.
    /// Returns true when the window moved.
    @discardableResult
    public mutating func follow(from old: TimeInterval, to new: TimeInterval) -> Bool {
        guard isZoomed else { return false }
        let edge = start + length * Self.pageEdge
        let crossedEdge = contains(old) && old < edge && new >= edge && new - old < length / 2
        let jumpedOut = !contains(new) && abs(new - old) > 0.5
        guard crossedEdge || jumpedOut else { return false }
        let before = start
        setStart(new - length * Self.pageLead)
        return start != before
    }

    // MARK: Mapping

    public func contains(_ time: TimeInterval) -> Bool { time >= start && time <= end }

    public func x(for time: TimeInterval, width: Double) -> Double {
        guard length > 0 else { return 0 }
        return (time - start) / length * width
    }

    /// Song time under `x`, clamped to the visible window.
    public func time(at x: Double, width: Double) -> TimeInterval {
        guard width > 0 else { return start }
        return start + min(max(0, x / width), 1) * length
    }

    /// Seconds per point at `width`.
    public func secondsPerPoint(width: Double) -> Double { width > 0 ? length / width : 0 }

    /// How close (in seconds) the playhead must be to a bar line for a new cue to snap to it.
    /// `nil` = always snap (whole-song view, where the eye can't place a cue more precisely than a bar).
    public func snapTolerance(width: Double) -> TimeInterval? {
        guard isZoomed, width > 0 else { return nil }
        return Self.snapDistance * secondsPerPoint(width: width)
    }
}
