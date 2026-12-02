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
        _show = State(initialValue: ShowController(engine: AudioEnginePlayer(), store: LibraryStore(root: root)))
    }

    var body: some Scene {
        #if os(macOS)
        // Single window: one audio engine, one show.
        Window("NEON//CUE", id: "main") {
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
    var isSetlistPresented = false
    var isOutputSheetPresented = false
    var editingSongID: UUID?
    var renamingCue: Cue?
    var renameText = ""
}

#if os(macOS)
struct ShowCommands: Commands {
    let show: ShowController
    let ui: UIState

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Import Audio…") { ui.isImporterPresented = true }
                .keyboardShortcut("o")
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
            Button("Add Cue at Playhead") { show.addCueAtPlayhead() }
                .keyboardShortcut("k")
                .disabled(show.isLocked)
        }
    }
}
#endif
