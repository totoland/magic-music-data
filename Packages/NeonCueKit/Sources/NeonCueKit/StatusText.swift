import Foundation

/// How long a status line deserves to stay on screen. The deck already shows transport state
/// (PLAY/PAUSE, the clock, the active cue), so echoing it as text is noise; a confirmation is worth
/// a glance; a problem or a running job stays until it's resolved.
public enum StatusText {
    public enum Kind: Equatable, Sendable {
        /// Repeats what the transport already shows: not displayed.
        case routine
        /// A confirmation ("VOCALS MUTED", "CUE 3 ADDED"): shown briefly, then fades.
        case transient
        /// Progress, or something that needs attention: shown until the status changes.
        case sticky
    }

    public static func kind(of status: String) -> Kind {
        if status.isEmpty || ["READY", "PLAYING / TIMELINE ACTIVE", "PAUSED / POSITION HELD"].contains(status) {
            return .routine
        }
        if status.hasSuffix("%") || status.hasSuffix("…") { return .sticky }
        let attention = ["FAILED", "MISSING", "REJECTED", "UNREADABLE", "NOT INSTALLED", "INTERRUPTED",
                         "PAUSED / ", "PRESS PLAY", "CHOOSE WHERE TO SAVE", "NOT A WEB LINK", "ONLY IN THE MAC APP"]
        if attention.contains(where: status.contains) { return .sticky }
        if status.hasSuffix(" READY") || status.hasSuffix("/ JUMP + PLAY")
            || status.hasPrefix("COUNT-IN") {
            return .routine
        }
        return .transient
    }
}
