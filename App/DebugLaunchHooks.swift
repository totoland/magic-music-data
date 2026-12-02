#if DEBUG
import Foundation
import NeonCueKit

/// DEBUG-only launch arguments for headless checks (simctl / CI screenshots), e.g.
///   xcrun simctl launch <udid> com.magicmusic.neoncue -debugEditMode YES
///   xcrun simctl launch <udid> com.magicmusic.neoncue -debugCountInPlay YES -debugMetronome YES
///   xcrun simctl launch <udid> com.magicmusic.neoncue -debugOutputSheet YES
///   xcrun simctl launch <udid> com.magicmusic.neoncue -debugZoom 8 -debugZoomAt 52
///   xcrun simctl launch <udid> com.magicmusic.neoncue -debugToggleStem 2
///   xcrun simctl launch <udid> com.magicmusic.neoncue -debugEditMode YES -debugSplitStems YES
/// Never compiled into release builds.
@MainActor
enum DebugLaunchHooks {
    static func run(_ show: ShowController, ui: UIState) async {
        let defaults = UserDefaults.standard
        try? await Task.sleep(for: .milliseconds(600))
        if defaults.bool(forKey: "debugEditMode"), show.isLocked { show.toggleLock() }
        if defaults.bool(forKey: "debugMetronome"), !show.settings.metronome { show.toggleMetronome() }
        if defaults.bool(forKey: "debugOutputSheet") { ui.isOutputSheetPresented = true }
        // -debugToggleStem 2 → toggles the 2nd stem's mute (W).
        let stem = defaults.integer(forKey: "debugToggleStem")
        if stem > 0 { show.toggleStem(at: stem - 1) }
        // -debugZoom 8 -debugZoomAt 52 → 8× around 0:52.
        let zoom = defaults.double(forKey: "debugZoom")
        if zoom > 1 { ui.timeline.zoom(by: zoom, anchor: defaults.double(forKey: "debugZoomAt")) }
        // -debugSplitStems YES (with -debugEditMode) → AI-splits the current song.
        if defaults.bool(forKey: "debugSplitStems") { Task { await show.splitStemsWithAI() } }
        if defaults.bool(forKey: "debugCountInPlay") {
            if !show.settings.countIn { show.toggleCountIn() }
            show.togglePlay()
        }
    }
}
#endif
