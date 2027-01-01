import AVFoundation
import NeonCueKit
import SwiftUI

@main
struct NeonCueApp: App {
    @State private var show: ShowController
    @State private var ui = UIState()

    init() {
        #if os(iOS)
        // .playback ignores the silent switch and keeps running with the screen locked.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        // Small IO buffer = low cue latency and tight click/music alignment.
        try? session.setPreferredIOBufferDuration(0.005)
        try? session.setActive(true)
        #endif
        let root = (try? LibraryStore.defaultRoot())
            ?? FileManager.default.temporaryDirectory.appending(path: "NeonCue")
        let show = ShowController(engine: AudioEnginePlayer(), store: LibraryStore(root: root))
        // On-device AI stem split, when the build bundles a model from Models/ (see tools/coreml).
        // Launch with -useDemucs YES to compare, in a Debug build that has both.
        show.stemSeparator = StemModel.bundledSeparator(preferDemucs: UserDefaults.standard.bool(forKey: "useDemucs"))
        #if os(macOS)
        // Import from link; YouTube only when the build bundles yt-dlp (scripts/fetch-yt-dlp.sh).
        show.linkDownloader = AudioLinkDownloader(youtube: YTDLPAudioFetcher.bundled())
        #endif
        _show = State(initialValue: show)
    }

    var body: some Scene {
        #if os(macOS)
        // Single window: one audio engine, one show.
        Window("MIXZA", id: "main") {
            content
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 840)
        .commands { ShowCommands(show: show, ui: ui) }
        #else
        WindowGroup {
            content
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
                    let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                        .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                    if type == .began { show.systemInterrupted() }
                }
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
                    // Interface plugged/unplugged: re-read channels, mute an unavailable click route.
                    show.outputsChanged()
                }
        }
        #endif
    }

    private var content: some View {
        RootView()
            .environment(show)
            .environment(ui)
            .preferredColorScheme(.dark)
            .tint(Neon.accent)
    }
}

/// Transient UI-only state (sheets, alerts) kept out of the show model.
@MainActor
@Observable
final class UIState {
    var isImporterPresented = false
    var isLinkSheetPresented = false
    var isSetlistPresented = false
    var isOutputSheetPresented = false
    var isAboutPresented = false
    /// Level row under each stem pad (view state; the levels themselves are saved per song).
    var showsStemLevels = UserDefaults.standard.bool(forKey: "showsStemLevels") {
        didSet { UserDefaults.standard.set(showsStemLevels, forKey: "showsStemLevels") }
    }
    var editingSongID: UUID?
    var renamingCue: Cue?
    var renameText = ""

    /// A rendered mix waiting for the save panel (Mac) / Files picker (iPad).
    var exportedMix: ExportedMix?
    var isMixExporterPresented = false

    /// EXPORT: renders the current song as it plays now, then asks where to save it.
    func exportMix(_ show: ShowController) {
        Task {
            guard let file = await show.renderMixForExport() else { return }
            exportedMix = ExportedMix(file: file)
            isMixExporterPresented = true
        }
    }

    /// Waveform zoom/pan (view-only, allowed under Stage Lock). Resets to "fit" per song.
    var timeline = TimelineViewport()
    var timelineSongID: UUID?
    /// Last laid-out timeline width in points (for zoom-aware cue snapping).
    var timelineWidth: Double = 0

    /// Snap tolerance for "Add Cue" at the current zoom (`nil` = always snap to the bar).
    var cueSnapTolerance: TimeInterval? { timeline.snapTolerance(width: timelineWidth) }

    func showTimeline(for song: Song) {
        guard timelineSongID != song.id || timeline.duration != song.duration else { return }
        timelineSongID = song.id
        timeline = TimelineViewport(duration: song.duration)
    }

    /// Zoom buttons / shortcuts anchor on the playhead when it is visible, else the window center.
    func zoomTimeline(by factor: Double, playhead: TimeInterval) {
        timeline.zoom(by: factor, anchor: playhead)
    }
}

#if os(macOS)
struct ShowCommands: Commands {
    let show: ShowController
    let ui: UIState

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Privacy & Support…") { ui.isAboutPresented = true }
        }
        CommandGroup(replacing: .newItem) {
            Button("Import Audio…") { ui.isImporterPresented = true }
                .keyboardShortcut("o")
            Button("Import from Link…") { ui.isLinkSheetPresented = true }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Divider()
            Button("Export Mix as M4A…") { ui.exportMix(show) }
                .keyboardShortcut("e")
                .disabled(show.currentSong == nil || show.isPlaying || show.exportProgress != nil)
        }
        CommandMenu("Show") {
            Button(show.isLocked ? "Unlock (Edit Mode)" : "Stage Lock") { show.toggleLock() }
                .keyboardShortcut("l")
            Button("Stop") { show.stop() }
                .keyboardShortcut(".")
            Divider()
            Toggle("Metronome (M)", isOn: Binding(get: { show.settings.metronome }, set: { _ in show.toggleMetronome() }))
            Toggle("Count-in Before Play (C)", isOn: Binding(get: { show.settings.countIn }, set: { _ in show.toggleCountIn() }))
            Button("Audio Output & Click Routing…") { ui.isOutputSheetPresented = true }
                .keyboardShortcut(",", modifiers: [.command, .shift])
            Divider()
            Button("Auto-Detect BPM & Bars") { Task { await show.detectTempo() } }
                .keyboardShortcut("b")
                .disabled(show.isLocked || show.currentSong == nil)
            Button("Set Bar 1 at Playhead") { show.setDownbeatAtPlayhead() }
                .disabled(show.isLocked || show.currentGrid == nil)
            Divider()
            Button("Key Up (Semitone)") { show.nudgeTranspose(by: 1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(show.currentSong == nil || (show.isLocked && show.isPlaying))
            Button("Key Down (Semitone)") { show.nudgeTranspose(by: -1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(show.currentSong == nil || (show.isLocked && show.isPlaying))
            Button("Original Key") { show.setTranspose(0) }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .disabled(show.currentSong?.transpose ?? 0 == 0 || (show.isLocked && show.isPlaying))
            Divider()
            Button("Add Cue at Playhead") { show.addCueAtPlayhead(snapWithin: ui.cueSnapTolerance) }
                .keyboardShortcut("k")
                .disabled(show.isLocked)
        }
        CommandGroup(after: .toolbar) {
            Button("Zoom In Waveform") { ui.zoomTimeline(by: TimelineViewport.zoomStep, playhead: show.currentTime) }
                .keyboardShortcut("=")
                .disabled(!ui.timeline.canZoomIn)
            Button("Zoom Out Waveform") { ui.zoomTimeline(by: 1 / TimelineViewport.zoomStep, playhead: show.currentTime) }
                .keyboardShortcut("-")
                .disabled(!ui.timeline.isZoomed)
            Button("Fit Whole Song") { ui.timeline.fit() }
                .keyboardShortcut("0")
                .disabled(!ui.timeline.isZoomed)
            Divider()
        }
    }
}
#endif
