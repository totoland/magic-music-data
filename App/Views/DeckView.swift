import NeonCueKit
import SwiftUI

/// The performance surface shared by Mac (control desk) and iPad (performance pads).
struct DeckView: View {
    let isPad: Bool
    @Environment(ShowController.self) private var show
    @State private var width: CGFloat = 1000
    /// Height of the area above the transport, and of what is laid out in it.
    @State private var availableHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var squeeze: CGFloat = 0

    var body: some View {
        let metrics = DeckMetrics(isPad: isPad, width: width, squeeze: squeeze)
        // Transport, status and footer are pinned: PLAY never scrolls away. Above them the
        // waveform shrinks first (down to 40 pt) so stems and cue pads stay visible; only when
        // that is not enough (small window, two-line title, many cues) does the area scroll.
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    TopRow(isPad: isPad)
                        .padding(.bottom, isPad ? 16 : 12)
                    if let song = show.currentSong {
                        SongHeader(song: song, metrics: metrics)
                            .padding(.bottom, isPad ? 18 : 16)
                        WaveformTimeline(song: song, metrics: metrics)
                        if song.hasStems {
                            StemStrip(song: song, metrics: metrics)
                                .padding(.top, isPad ? 20 : 16)
                        }
                        CueSection(song: song, metrics: metrics)
                            .padding(.top, isPad ? 22 : 18)
                            .padding(.bottom, 10)
                    } else {
                        EmptyLibrary()
                    }
                }
                .padding(.horizontal, metrics.horizontalPadding)
                .padding(.top, isPad ? 20 : 16)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    contentHeight = $0
                    fit(maxSqueeze: metrics.maxSqueeze)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                availableHeight = $0
                fit(maxSqueeze: metrics.maxSqueeze)
            }
            if show.currentSong != nil {
                VStack(alignment: .leading, spacing: 0) {
                    StatusLine()
                    TransportBar(metrics: metrics)
                        .padding(.top, isPad ? 12 : 14)
                    DeckFooter()
                }
                .padding(.horizontal, metrics.horizontalPadding)
            }
        }
        .background(
            ZStack {
                Neon.background
                RadialGradient(colors: [Color(hex: 0x271339, opacity: 0.33), .clear],
                               center: UnitPoint(x: 0.95, y: 0), startRadius: 0, endRadius: 620)
            }
            .ignoresSafeArea()
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// `contentHeight` already includes the current squeeze, so add it back to get the natural
    /// height; the result is stable (shrinking the waveform doesn't change the natural height).
    private func fit(maxSqueeze: CGFloat) {
        guard availableHeight > 0, contentHeight > 0 else { return }
        let overflow = (contentHeight + squeeze - availableHeight).rounded(.up)
        let wanted = min(max(0, overflow), maxSqueeze)
        if abs(wanted - squeeze) >= 1 { squeeze = wanted }
    }
}

// MARK: - Top row

struct TopRow: View {
    let isPad: Bool
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    var body: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 8)
            if isPad {
                ImportMenu {
                    ToolButtonLabel(title: "IMPORT", systemImage: "plus")
                }
                .foregroundStyle(Neon.muted)
                if !show.isLocked {
                    ToolButton(title: "SETLIST", systemImage: "list.number") { ui.isSetlistPresented = true }
                }
            }
            LockButton()
        }
    }
}

/// The single way to add songs: audio files or a link (YouTube, Dropbox, Drive, direct URL).
/// Presentation flags live in `UIState`; `RootView` owns the file importer and the link sheet.
struct ImportMenu<MenuLabel: View>: View {
    @Environment(UIState.self) private var ui
    @Environment(ShowController.self) private var show
    @ViewBuilder var label: () -> MenuLabel

    var body: some View {
        Menu {
            Button("Audio Files…", systemImage: "folder") { ui.isImporterPresented = true }
                .disabled(show.isImporting)
            Button("From Link…", systemImage: "link") { ui.isLinkSheetPresented = true }
        } label: {
            label()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        #if os(macOS)
        .help("Import audio files (⌘O) or from a link (⇧⌘O): "
              + (show.supportsYouTubeImport ? "YouTube, " : "") + "Dropbox, Google Drive or a direct audio link")
        #endif
    }
}

struct ToolButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ToolButtonLabel(title: title, systemImage: systemImage)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Neon.muted)
    }
}

struct ToolButtonLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.8)
            .padding(.horizontal, 11)
            .frame(minHeight: 36)
            .background(Neon.control, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Neon.padBorder))
            .contentShape(Rectangle())
    }
}

struct LockButton: View {
    @Environment(ShowController.self) private var show

    var body: some View {
        Button { show.toggleLock() } label: {
            HStack(spacing: 7) {
                Image(systemName: show.isLocked ? "lock.fill" : "lock.open.fill")
                    .font(.system(size: 11, weight: .semibold))
                Text(show.isLocked ? "STAGE LOCK" : "EDIT MODE")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.6)
            }
            .foregroundStyle(show.isLocked ? Neon.accent : Neon.magenta)
            .padding(.horizontal, 11)
            .frame(minHeight: 36)
            .background(show.isLocked ? Color(hex: 0x181D16) : Neon.magentaSurface, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(show.isLocked ? Color(hex: 0x414737) : Neon.magentaBorder))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(show.isLocked ? "Stage lock on" : "Edit mode")
        .accessibilityHint("Toggles stage lock. Cue pads always work.")
        .help("Stage Lock blocks seeking and editing; cue pads and transport stay live (⌘L)")
    }
}

// MARK: - Song header

struct SongHeader: View {
    let song: Song
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    var body: some View {
        HStack(alignment: .bottom, spacing: 18) {
            VStack(alignment: .leading, spacing: 0) {
                if !song.artist.isEmpty { Kicker(text: song.artist) }
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(song.title.uppercased())
                        .font(.system(size: metrics.titleSize, weight: .heavy))
                        .tracking(-1.8)
                        .lineLimit(2)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(Neon.textStrong)
                    if !show.isLocked {
                        Button { ui.editingSongID = song.id } label: {
                            Image(systemName: "pencil").font(.system(size: 14, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Neon.magenta)
                        .accessibilityLabel("Edit song details")
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 12)
                HStack(spacing: 9) {
                    if let bpm = song.bpm { Chip(text: "\(BPMFormat.short(bpm)) BPM") }
                    if song.bpm != nil { Chip(text: song.timeSignature) }
                    KeyControl(song: song, metrics: metrics)
                    Text(TimeFormat.minutesSeconds(song.duration)).font(.mono(11))
                    Text(song.formatDescription).font(.system(size: 11))
                }
                .foregroundStyle(Color(hex: 0xA4A4B8))
                if !show.isLocked {
                    // One row when it fits, else tempo tools above stem tools.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            TempoTools(song: song)
                            StemTools(song: song)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            TempoTools(song: song)
                            StemTools(song: song)
                        }
                    }
                    .padding(.top, 10)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// Key − / + for the whole song (full mix or every stem together): one semitone per tap, ±6.
/// Shows the key it plays in ("G♯m +2"); a changed key is magenta, like a mute, so it is never a
/// surprise. Double-tap the readout for the original key. Under Stage Lock it works only while
/// stopped or paused (the controller refuses mid-song); in edit mode also while playing.
struct KeyControl: View {
    let song: Song
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show

    private var locked: Bool { show.isLocked && show.isPlaying }
    private var changed: Bool { song.transpose != 0 }
    private var size: CGFloat { metrics.isPad ? 34 : 22 }

    var body: some View {
        HStack(spacing: metrics.isPad ? 6 : 4) {
            step(-1, systemImage: "minus", label: "Key down")
            HStack(spacing: 5) {
                Text("KEY").foregroundStyle(Neon.dim)
                Group {
                    // "G♯m +2"; a free-text key already carries the shift ("drop D +2"); no key: "+2".
                    if let key = song.playingKey { Text(key) }
                    if song.key == nil || (changed && KeyRules.transposed(song.key ?? "", by: 0) != nil) {
                        Text(KeyRules.label(song.transpose))
                    }
                }
                .foregroundStyle(changed ? Neon.magenta : Color(hex: 0xDADBE7))
            }
            .font(.mono(metrics.isPad ? 12 : 11, .medium))
            .monospacedDigit()
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { if changed { show.setTranspose(0) } }
            step(1, systemImage: "plus", label: "Key up")
        }
        .padding(.horizontal, 3)
        .frame(minHeight: size + 4)
        .background(changed ? Neon.magentaSurface : Neon.chip, in: RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(changed ? Neon.magentaBorder : .clear))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Key")
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: show.nudgeTranspose(by: 1)
            case .decrement: show.nudgeTranspose(by: -1)
            @unknown default: break
            }
        }
        .help(locked ? "Key change is locked while playing under Stage Lock: pause or unlock"
                     : "Key − / + one semitone (±6), stems included; tempo unchanged. Double-click the key for the original (⌥⌘↑ / ⌥⌘↓, ⌥⌘0)")
    }

    private var accessibilityValue: String {
        let key = song.playingKey ?? ""
        return changed ? "\(key), \(KeyRules.label(song.transpose)) semitones" : (key.isEmpty ? "Original" : "\(key), original")
    }

    private func step(_ semitones: Int, systemImage: String, label: String) -> some View {
        let atLimit = semitones < 0 ? song.transpose <= KeyRules.range.lowerBound : song.transpose >= KeyRules.range.upperBound
        return Button { show.nudgeTranspose(by: semitones) } label: {
            Image(systemName: systemImage)
                .font(.system(size: metrics.isPad ? 12 : 9, weight: .bold))
                .frame(width: size, height: size)
                .background(Neon.control, in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Neon.text)
        .disabled(atLimit || locked)
        .opacity(atLimit || locked ? 0.35 : 1)
        .accessibilityLabel(label)
    }
}

enum BPMFormat {
    static func short(_ bpm: Double) -> String {
        bpm.rounded() == bpm ? "\(Int(bpm))" : String(format: "%.1f", bpm)
    }
}

/// Edit-mode tempo actions: AUTO BPM, re-anchor bar 1, fix half/double-time.
struct TempoTools: View {
    let song: Song
    @Environment(ShowController.self) private var show

    var body: some View {
        HStack(spacing: 8) {
            Button {
                Task { await show.detectTempo(songID: song.id) }
            } label: {
                Label(show.isAnalyzingTempo ? "ANALYZING…" : "AUTO BPM",
                      systemImage: show.isAnalyzingTempo ? "hourglass" : "wand.and.stars")
            }
            .disabled(show.isAnalyzingTempo)
            .help("Detect tempo and bar 1 from the audio, then build the bar grid")

            if song.bpm != nil {
                Button { show.setDownbeatAtPlayhead() } label: {
                    Label("BAR 1 HERE", systemImage: "metronome")
                }
                .help("Move the bar grid so a bar starts at the playhead")

                Button { scaleTempo(0.5) } label: { Text("÷2") }
                    .help("Half-time (detected tempo is double)")
                Button { scaleTempo(2) } label: { Text("×2") }
                    .help("Double-time (detected tempo is half)")
            }
        }
        .buttonStyle(EditChipStyle())
    }

    private func scaleTempo(_ factor: Double) {
        guard let bpm = song.bpm else { return }
        show.updateSong(id: song.id, title: song.title, artist: song.artist,
                        bpm: (bpm * factor * 100).rounded() / 100, key: song.key)
    }
}

struct EditChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.mono(11, .semibold))
            .foregroundStyle(Neon.magenta)
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(Neon.magentaSurface.opacity(configuration.isPressed ? 0.6 : 1), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Neon.magentaBorder))
            .contentShape(Rectangle())
    }
}

struct Chip: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.mono(11, .medium))
            .foregroundStyle(Color(hex: 0xDADBE7))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Neon.chip, in: RoundedRectangle(cornerRadius: 3))
    }
}

/// Generated cyberpunk cover tile (no artwork import yet).
// MARK: - Transport

struct TransportBar: View {
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            HStack(spacing: 8) {
                Button { show.stop() } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13))
                        .frame(width: metrics.isPad ? 56 : 40, height: metrics.transportHeight)
                        .background(Neon.control, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Neon.controlBorder))
                        .contentShape(Rectangle())
                }
                .buttonStyle(InstantButtonStyle())
                .accessibilityLabel("Stop and return to start")

                Button { show.togglePlay() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: show.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 15))
                        Text(show.isPlaying ? "PAUSE" : "PLAY")
                            .font(.system(size: 12, weight: .bold))
                        if !metrics.isPad {
                            Text("SPACE")
                                .font(.mono(10))
                                .foregroundStyle(Neon.accentInk.opacity(0.6))
                        }
                    }
                    .foregroundStyle(Color(hex: 0x12170B))
                    .frame(minWidth: metrics.isPad ? 150 : 114)
                    .frame(height: metrics.transportHeight)
                    .padding(.horizontal, 22)
                    .background(Neon.accent, in: RoundedRectangle(cornerRadius: 5))
                    .shadow(color: Neon.accent.opacity(show.isPlaying ? 0.35 : 0.12), radius: 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(InstantButtonStyle())
                .keyboardShortcut(.space, modifiers: [])
                    .accessibilityLabel(show.isPlaying ? "Pause" : "Play")
            }
            ClickToggles(metrics: metrics)
            Spacer(minLength: 0)
            if let beat = show.countInBeat {
                CountInDisplay(beat: beat, total: show.currentSong?.beatsPerBar ?? 4, metrics: metrics)
            } else {
                TimeReadout(metrics: metrics)
            }
        }
        .padding(.vertical, metrics.isPad ? 16 : 19)
        .overlay(alignment: .top) { Rectangle().fill(Color(hex: 0x2B2937)).frame(height: 1) }
    }
}

/// Metronome + count-in switches. Performance controls: they work under Stage Lock.
struct ClickToggles: View {
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show

    var body: some View {
        HStack(spacing: 8) {
            ToggleChip(isOn: show.settings.metronome,
                       title: "CLICK", systemImage: "metronome.fill",
                       height: metrics.transportHeight, shortcut: "m",
                       showShortcut: !metrics.isPad) { show.toggleMetronome() }
                .help("Metronome on every beat of the bar grid (M)")
            ToggleChip(isOn: show.settings.countIn,
                       title: "COUNT \(show.currentSong?.beatsPerBar ?? 4)", systemImage: "hand.raised.fingers.spread.fill",
                       height: metrics.transportHeight, shortcut: "c",
                       showShortcut: !metrics.isPad) { show.toggleCountIn() }
                .help("Count-in: one bar of clicks before the music starts from stop/pause (C)")
        }
        .padding(.leading, 6)
    }
}

struct ToggleChip: View {
    let isOn: Bool
    let title: String
    let systemImage: String
    let height: CGFloat
    let shortcut: Character
    let showShortcut: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: systemImage).font(.system(size: 12))
                Text(title).font(.system(size: 11, weight: .bold)).tracking(0.6)
                if showShortcut {
                    Text(String(shortcut).uppercased())
                        .font(.mono(10))
                        .foregroundStyle(isOn ? Neon.accentInk.opacity(0.6) : Neon.dim)
                }
            }
            .foregroundStyle(isOn ? Neon.accentInk : Neon.muted)
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(isOn ? Neon.accent : Neon.control, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(isOn ? Neon.accent : Neon.controlBorder))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(shortcut), modifiers: [])
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Big 1-2-3-4 while the count-in is sounding — readable from across the stage.
struct CountInDisplay: View {
    let beat: Int
    let total: Int
    let metrics: DeckMetrics

    var body: some View {
        HStack(spacing: metrics.isPad ? 14 : 10) {
            Text("COUNT")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.6)
                .foregroundStyle(Neon.magenta)
            ForEach(1...max(1, total), id: \.self) { n in
                Text("\(n)")
                    .font(.mono(metrics.isPad ? 38 : 32, .bold))
                    .foregroundStyle(n == beat ? Neon.accent : (n < beat ? Neon.accent.opacity(0.35) : Color(hex: 0x3A3948)))
                    .shadow(color: n == beat ? Neon.accent.opacity(0.6) : .clear, radius: 10)
                    .scaleEffect(n == beat ? 1.12 : 1)
                    .animation(.easeOut(duration: 0.08), value: beat)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Count-in, beat \(beat) of \(total)")
    }
}

struct TimeReadout: View {
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show

    var body: some View {
        // One baseline (BAR 33.4 · 01:33.5 · −03:44 LEFT) when it fits; on narrow decks
        // (iPad portrait) the remaining time moves under the clock instead of wrapping it.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                position
                clock
                remaining
            }
            VStack(alignment: .trailing, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    position
                    clock
                }
                remaining
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var position: some View {
        if let position = show.barPosition {
            // BAR.BEAT readout — what a band counts in, not what a clock says.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("BAR")
                    .font(.mono(11))
                    .foregroundStyle(Neon.dim)
                // Before bar 1 (the pickup) there is no bar to count: "—", not "0.3".
                Text(position.bar >= 1 ? "\(position.bar).\(position.beat)" : "—")
                    .font(.mono(metrics.width < 620 ? 20 : 24, .semibold))
                    .foregroundStyle(Neon.accent)
                    .monospacedDigit()
            }
            .fixedSize()
            .accessibilityLabel(position.bar >= 1 ? "Bar \(position.bar), beat \(position.beat)" : "Before bar 1")
        }
    }

    private var clock: some View {
        Text(TimeFormat.withTenths(show.currentTime))
            .font(.mono(metrics.width < 620 ? 26 : (metrics.isPad ? 34 : 29), .medium))
            .tracking(-1.5)
            .foregroundStyle(Neon.textStrong)
            .contentTransition(.identity)
            .fixedSize()
    }

    private var remaining: some View {
        Text("−\(TimeFormat.minutesSeconds(show.remaining)) LEFT")
            .font(.mono(11))
            .foregroundStyle(Color(hex: 0xA6A4B9))
            .fixedSize()
    }
}

struct DeckFooter: View {
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    private var clickMutedButWanted: Bool {
        (show.settings.metronome || show.settings.countIn) && !show.outputPlan.clickEnabled
    }

    var body: some View {
        HStack(spacing: 10) {
            Button { ui.isOutputSheetPresented = true } label: {
                HStack(spacing: 7) {
                    LED(color: clickMutedButWanted || show.clickSharesMusicOutputs ? Neon.magenta : Neon.led)
                    Text("OUTPUT · \(show.outputName) · \(show.outputPlan.summary)").lineLimit(1)
                    if show.clickSharesMusicOutputs {
                        Text("⚠ CLICK ON MAIN OUTS").foregroundStyle(Neon.magenta).fontWeight(.semibold)
                    } else if clickMutedButWanted {
                        Text("⚠ CLICK MUTED").foregroundStyle(Neon.magenta).fontWeight(.semibold)
                    }
                    Image(systemName: "slider.horizontal.3").font(.system(size: 10))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Audio output & click routing")
            .accessibilityLabel("Audio output settings")
            Spacer(minLength: 8)
            if let next = show.upNext {
                HStack(spacing: 5) {
                    Text("UP NEXT")
                    Text(next.song.title.uppercased())
                        .foregroundStyle(next.armed ? Neon.magenta : Color(hex: 0xD3D1DF))
                        .fontWeight(.medium)
                    if next.armed { Text("/ ARMED") }
                }
                .lineLimit(1)
            } else {
                Text("LAST SONG IN SET")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Color(hex: 0xA4A1B7))
        .padding(.vertical, 11)
        .overlay(alignment: .top) { Rectangle().fill(Color(hex: 0x2C2939)).frame(height: 1) }
    }
}

// MARK: - Empty state

struct EmptyLibrary: View {
    @Environment(UIState.self) private var ui
    @Environment(ShowController.self) private var show

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "waveform")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Neon.cyan)
            Text("NO BACKING TRACKS YET")
                .font(.system(size: 22, weight: .heavy))
                .tracking(-0.5)
            Text("Import one audio file or link per song (WAV, AIFF, M4A, MP3).\nFiles are copied into the app so the show runs fully offline.")
                .multilineTextAlignment(.center)
                .font(.system(size: 13))
                .foregroundStyle(Neon.muted)
            ImportMenu {
                Label(show.isImporting ? "IMPORTING…" : "IMPORT", systemImage: "plus")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Neon.accentInk)
                    .padding(.horizontal, 22)
                    .frame(minHeight: 48)
                    .background(Neon.accent, in: RoundedRectangle(cornerRadius: 6))
            }
            .fixedSize()
            Button { Task { await show.importDemoSong() } } label: {
                Label("TRY A DEMO SONG", systemImage: "play.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(0.6)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Neon.controlBorder))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Neon.text)
            .disabled(show.isImporting)
            .accessibilityHint("Adds a one-minute song with cues and stems")
            #if os(macOS)
            Text("or drop files onto the window").font(.system(size: 11)).foregroundStyle(Neon.dim)
            #endif
            Text(show.status).font(.mono(11)).foregroundStyle(Neon.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 120)
    }
}

/// Fires on press-down instead of release: shaves the tap delay off live triggers.
/// Keyboard shortcuts and accessibility still go through the normal Button action.
struct InstantButtonStyle: PrimitiveButtonStyle {
    var instant = true

    func makeBody(configuration: Configuration) -> some View {
        InstantButton(configuration: configuration, instant: instant)
    }

    private struct InstantButton: View {
        let configuration: Configuration
        let instant: Bool
        @State private var pressed = false

        var body: some View {
            configuration.label
                .scaleEffect(pressed ? 0.97 : 1)
                .brightness(pressed ? 0.08 : 0)
                .animation(.easeOut(duration: 0.08), value: pressed)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            guard !pressed else { return }
                            pressed = true
                            if instant { configuration.trigger() }
                        }
                        .onEnded { _ in
                            if !instant { configuration.trigger() }
                            pressed = false
                        }
                )
                .accessibilityAction { configuration.trigger() }
        }
    }
}
