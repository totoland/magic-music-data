#if DEBUG
import Foundation
import NeonCueKit

/// DEBUG-only launch arguments for headless checks (simctl / CI screenshots), e.g.
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugEditMode YES
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugCountInPlay YES -debugMetronome YES
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugOutputSheet YES
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugZoom 8 -debugZoomAt 52
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugToggleStem 2
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugEditMode YES -debugSplitStems YES
///   MIXZA.app/Contents/MacOS/MIXZA -debugFetchLink <url>   (download only, prints, then quits)
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugLinkSheet YES
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugStemLevels YES -debugStemGain 3
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugEditMode YES -debugFullMix YES
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugTranspose 2
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugDemoSong YES   (empty library only)
///   xcrun simctl launch <udid> com.totoland.magicmusic -debugAbout YES
/// Never compiled into release builds.
@MainActor
enum DebugLaunchHooks {
    static func run(_ show: ShowController, ui: UIState) async {
        let defaults = UserDefaults.standard
        try? await Task.sleep(for: .milliseconds(600))
        if defaults.bool(forKey: "debugDemoSong"), show.library.songs.isEmpty { await show.importDemoSong() }
        if defaults.bool(forKey: "debugAbout") { ui.isAboutPresented = true }
        if defaults.bool(forKey: "debugLinkSheet") { ui.isLinkSheetPresented = true }
        #if os(macOS)
        // -debugRunYTDLP "--version" → runs the bundled helper inside the sandbox, prints its output.
        if let args = defaults.string(forKey: "debugRunYTDLP"), let fetcher = YTDLPAudioFetcher.bundled() {
            let process = Process()
            process.executableURL = fetcher.executable
            process.arguments = args.split(separator: " ").map(String.init)
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try? process.run()
            process.waitUntilExit()
            print("YTDLP status \(process.terminationStatus)\n" + String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            exit(0)
        }
        #endif
        // Exercises the real downloader inside the app sandbox without touching the library.
        if let link = defaults.string(forKey: "debugFetchLink") {
            let folder = FileManager.default.temporaryDirectory.appending(path: "debug-fetch-\(UUID().uuidString)")
            do {
                let parsed = try AudioLink.parse(link)
                let started = Date()
                let file = try await show.linkDownloader.download(parsed, into: folder) { _ in }
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
                print("DEBUG FETCH OK \(parsed.sourceLabel) \"\(file.lastPathComponent)\" \(size / 1024) KB "
                      + String(format: "in %.1fs", Date().timeIntervalSince(started)))
            } catch {
                print("DEBUG FETCH FAILED \(error.localizedDescription)")
            }
            try? FileManager.default.removeItem(at: folder)
            exit(0)
        }
        if defaults.bool(forKey: "debugEditMode"), show.isLocked { show.toggleLock() }
        if defaults.bool(forKey: "debugMetronome"), !show.settings.metronome { show.toggleMetronome() }
        if defaults.bool(forKey: "debugOutputSheet") { ui.isOutputSheetPresented = true }
        // -debugToggleStem 2 → toggles the 2nd stem's mute (W).
        let stem = defaults.integer(forKey: "debugToggleStem")
        if stem > 0 { show.toggleStem(at: stem - 1) }
        // -debugStemLevels YES opens the level row; -debugStemGain 3 → first stem +3 dB.
        if defaults.object(forKey: "debugStemLevels") != nil { ui.showsStemLevels = defaults.bool(forKey: "debugStemLevels") }
        if defaults.object(forKey: "debugStemGain") != nil { show.setStemGain(at: 0, to: defaults.double(forKey: "debugStemGain")) }
        // -debugFullMix YES (with -debugEditMode) → STEMS | FULL MIX switched to FULL MIX.
        if defaults.object(forKey: "debugFullMix") != nil { show.setPlaysFullMix(defaults.bool(forKey: "debugFullMix")) }
        // -debugTranspose 2 → current song two semitones up (works under Stage Lock while stopped).
        if defaults.object(forKey: "debugTranspose") != nil { show.setTranspose(defaults.integer(forKey: "debugTranspose")) }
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
