import NeonCueKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Stem mixer (live)

/// One toggle per stem: mute/unmute while playing (allowed under Stage Lock).
/// Mac keys Q W E R T Y U I sit under the cue keys 1–9 (⇧ / ⌥ + key = ±1 dB); iPad pads fire on
/// touch-down when locked.
/// LEVELS opens a level row under each pad (cut to −24 dB, boost to +6 dB), also live.
struct StemStrip: View {
    let song: Song
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    private var stems: [Stem] { song.stems ?? [] }
    /// Song switched to FULL MIX: the stems are kept but don't play.
    private var bypassed: Bool { !song.usesStems }
    private var showsLevels: Bool { ui.showsStemLevels && !bypassed }

    private var columns: Int {
        let perRow = metrics.isPad ? (metrics.width < 620 ? 2 : 4) : 6
        return max(1, min(stems.count, perRow))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns),
                      alignment: .leading, spacing: 8) {
                ForEach(Array(stems.enumerated()), id: \.element.id) { index, stem in
                    VStack(spacing: metrics.isPad ? 6 : 4) {
                        StemPad(index: index, stem: stem, metrics: metrics)
                        if showsLevels {
                            StemLevel(index: index, stem: stem, metrics: metrics)
                        }
                    }
                }
            }
            .disabled(bypassed)
            .opacity(bypassed ? 0.4 : 1)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Kicker(text: "Stems")
            if bypassed {
                Text("OFF / PLAYING FULL MIX")
                    .font(.mono(11))
                    .foregroundStyle(Neon.magenta)
            } else {
                Text("\(stems.filter { !$0.isMuted }.count)/\(stems.count) ON")
                    .font(.mono(11))
                    .foregroundStyle(Neon.dim)
            }
            Spacer()
            if !bypassed {
                if metrics.width >= 760 {
                    Text(metrics.isPad
                         ? "TAP TO MUTE / UNMUTE"
                         : "KEYS \(StemRules.keyLabel(at: 0))–\(StemRules.keyLabel(at: stems.count - 1)) / MUTE · ⇧ ⌥ = ±1 dB")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(hex: 0x89899E))
                }
                if showsLevels, stems.contains(where: { $0.gain != 0 }) {
                    Button { show.resetStemGains() } label: {
                        Label("0 dB ALL", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(StripToggleStyle(isOn: false, isPad: metrics.isPad))
                    .help("Every stem back to 0 dB (mutes stay)")
                }
                Button { ui.showsStemLevels.toggle() } label: {
                    Label("LEVELS", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(StripToggleStyle(isOn: ui.showsStemLevels, isPad: metrics.isPad))
                .accessibilityValue(ui.showsStemLevels ? "Shown" : "Hidden")
                .help("Show or hide a level control under each stem: cut to −24 dB or boost up to +6 dB, live")
                ExportMixButton(isPad: metrics.isPad)
            }
        }
    }
}

struct StemPad: View {
    let index: Int
    let stem: Stem
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show

    private var isOn: Bool { !stem.isMuted }
    private var key: String { StemRules.keyLabel(at: index) }

    var body: some View {
        Button { show.toggleStem(at: index) } label: { label }
            .buttonStyle(InstantButtonStyle(instant: show.isLocked))
            .modifier(StemShortcut(index: index))
            #if os(macOS)
            .background { StemLevelKeys(index: index) }
            #endif
            .accessibilityLabel("\(stem.name) stem")
            .accessibilityValue((isOn ? "On" : "Muted") + (stem.gain == 0 ? "" : ", \(StemRules.gainLabel(stem.gain))"))
            .accessibilityHint(hint)
            .help(help)
    }

    #if os(macOS)
    private var hint: String { "Toggles mute. Shortcut \(key). Shift-\(key) raises 1 dB, Option-\(key) lowers 1 dB" }
    private var help: String { "\(isOn ? "Mute" : "Unmute") \(stem.name) (\(key)) · ⇧\(key) +1 dB · ⌥\(key) −1 dB" }
    #else
    private var hint: String { "Toggles mute" }
    private var help: String { "\(isOn ? "Mute" : "Unmute") \(stem.name)" }
    #endif

    /// ON is the quiet state; MUTED is the loud one (magenta), so the exception is what you see
    /// from across the stage. The second line carries only what differs from normal: MUTED, or a
    /// level other than 0 dB (shown even with LEVELS hidden, so a boost is never a surprise).
    private var label: some View {
        VStack(alignment: .leading, spacing: metrics.isPad ? 5 : 4) {
            HStack(spacing: metrics.isPad ? 8 : 6) {
                Text(key)
                    .font(.mono(metrics.isPad ? 12 : 10, .semibold))
                    .foregroundStyle(isOn ? Neon.dim : Neon.magenta)
                    .frame(minWidth: metrics.isPad ? 26 : 19, minHeight: metrics.isPad ? 24 : 18)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(isOn ? Neon.controlBorder : Neon.magenta))
                Text(stem.name)
                    .font(.system(size: metrics.isPad ? 14 : 12, weight: .semibold))
                    .foregroundStyle(isOn ? Neon.text : Neon.magenta)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            Text(detail)
                .font(.mono(metrics.isPad ? 11 : 10, .semibold))
                .foregroundStyle(isOn ? (stem.gain > 0 ? Neon.accent : Neon.muted) : Neon.magenta)
                .lineLimit(1)
                .frame(minHeight: metrics.isPad ? 15 : 13, alignment: .leading)
        }
        .padding(.horizontal, metrics.isPad ? 12 : 9)
        .padding(.vertical, metrics.isPad ? 9 : 7)
        .frame(maxWidth: .infinity, minHeight: metrics.isPad ? 60 : 46, alignment: .leading)
        .background(isOn ? Neon.pad : Neon.magentaSurface, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(isOn ? Neon.padBorder : Neon.magenta))
        .contentShape(RoundedRectangle(cornerRadius: 6))
    }

    private var detail: String {
        if !isOn { return stem.gain == 0 ? "MUTED" : "MUTED · \(StemRules.gainLabel(stem.gain))" }
        return stem.gain == 0 ? " " : StemRules.gainLabel(stem.gain)
    }
}

/// The level slider under a pad, as wide as the pad. The value is on the pad itself, so the row
/// is only the control: a slider and a small reset button that shows once the level isn't 0 dB.
/// Mac steps 1 dB with ⇧ / ⌥ + the stem key; iPad adds − / + buttons for exact steps without
/// fine dragging.
/// A stem still at 0 dB is dimmed, so the ones you changed stand out.
struct StemLevel: View {
    let index: Int
    let stem: Stem
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show
    /// While dragging: the slider's own value, so it doesn't jump with the 0.5 dB rounding.
    @State private var dragValue: Double?

    private var value: Double { dragValue ?? stem.gain }
    private var size: CGFloat { 36 }

    var body: some View {
        HStack(spacing: 6) {
            if metrics.isPad { step(-1, systemImage: "minus", label: "Lower") }
            Slider(value: Binding(get: { value }, set: { newValue in
                dragValue = newValue
                show.setStemGain(at: index, to: newValue, save: false)
            }), in: StemRules.gainRange) { editing in
                guard !editing, let final = dragValue else { return }
                show.setStemGain(at: index, to: final)
                dragValue = nil
            }
            .tint(value > 0 ? Neon.accent : Neon.muted)
            .controlSize(metrics.isPad ? .regular : .mini)
            .opacity(value == 0 ? 0.45 : 1)
            .accessibilityLabel("\(stem.name) level")
            .accessibilityValue(StemRules.gainLabel(value))
            if metrics.isPad { step(1, systemImage: "plus", label: "Raise") }
            reset
        }
        .frame(minHeight: metrics.isPad ? size : 18)
    }

    /// Back to 0 dB. Keeps its space at 0 dB (hidden), so the slider doesn't change width
    /// under the pointer or finger when a drag leaves 0.
    private var reset: some View {
        let side: CGFloat = metrics.isPad ? size : 18
        return Button { show.setStemGain(at: index, to: 0) } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: metrics.isPad ? 12 : 9, weight: .bold))
                .frame(width: metrics.isPad ? 28 : side, height: side)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Neon.muted)
        .opacity(value == 0 ? 0 : 1)
        .disabled(value == 0)
        .help("\(stem.name) back to 0 dB")
        .accessibilityLabel("Reset \(stem.name) to 0 dB")
    }

    private func step(_ steps: Double, systemImage: String, label: String) -> some View {
        let atLimit = steps < 0 ? stem.gain <= StemRules.gainRange.lowerBound : stem.gain >= StemRules.gainRange.upperBound
        return Button { show.nudgeStemGain(at: index, by: steps) } label: {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .bold))
                .frame(width: size, height: size)
                .background(Neon.control, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Neon.controlBorder))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Neon.text)
        .disabled(atLimit)
        .opacity(atLimit ? 0.35 : 1)
        .accessibilityLabel("\(label) \(stem.name) by 1 dB")
    }
}

/// Small header toggle (LEVELS, 0 dB ALL) in the stem strip. Neutral on purpose: it is a view
/// option, so it must not compete with PLAY and the cue pads.
struct StripToggleStyle: ButtonStyle {
    let isOn: Bool
    let isPad: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.mono(isPad ? 11 : 10, .semibold))
            .foregroundStyle(isOn ? Neon.text : Neon.muted)
            .padding(.horizontal, isPad ? 12 : 9)
            .frame(minHeight: isPad ? 34 : 24)
            .background(isOn || configuration.isPressed ? Neon.padHover : Neon.control,
                        in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(isOn ? Neon.muted : Neon.controlBorder))
            .contentShape(Rectangle())
    }
}

#if os(macOS)
/// ⇧ + stem key = +1 dB, ⌥ + stem key = −1 dB. Invisible buttons, so the keys work with LEVELS
/// hidden, under Stage Lock and while playing (same rules as the − / + buttons).
private struct StemLevelKeys: View {
    let index: Int
    @Environment(ShowController.self) private var show

    var body: some View {
        if StemRules.keys.indices.contains(index) {
            let key = KeyEquivalent(StemRules.keys[index])
            ZStack {
                Button("") { show.nudgeStemGain(at: index, by: 1) }
                    .keyboardShortcut(key, modifiers: .shift)
                Button("") { show.nudgeStemGain(at: index, by: -1) }
                    .keyboardShortcut(key, modifiers: .option)
            }
            .buttonStyle(.plain)
            .frame(width: 0, height: 0)
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
#endif

/// Q–I with no modifier, like the cue keys 1–9.
private struct StemShortcut: ViewModifier {
    let index: Int

    func body(content: Content) -> some View {
        if StemRules.keys.indices.contains(index) {
            content.keyboardShortcut(KeyEquivalent(StemRules.keys[index]), modifiers: [])
        } else {
            content
        }
    }
}

// MARK: - Stem setup (edit mode)

/// No stems: AI SPLIT or STEM FILES…. With stems: a STEMS | FULL MIX switch that never deletes
/// anything, and a menu for split again / replace / reset levels / delete (asks first).
/// All of it needs playback stopped.
struct StemTools: View {
    let song: Song
    @Environment(ShowController.self) private var show
    @State private var isImporterPresented = false
    @State private var confirmsDelete = false
    @State private var confirmsResplit = false

    private var busy: Bool { show.isImporting || show.isPlaying }

    var body: some View {
        HStack(spacing: 8) {
            if let progress = show.splitProgress {
                ProgressView(value: progress)
                    .tint(Neon.cyan)
                    .frame(width: 96)
                Text("AI SPLIT \(Int(progress * 100))%")
                    .font(.mono(11, .semibold))
                    .foregroundStyle(Neon.cyan)
                    .monospacedDigit()
                Button { show.cancelStemSplit() } label: {
                    Label("CANCEL", systemImage: "xmark")
                }
                .help("Stop splitting; the song keeps its current audio")
            } else if song.hasStems {
                StemsModeSwitch(song: song)
                stemMenu
            } else {
                Button { Task { await show.splitStemsWithAI() } } label: {
                    Label("AI SPLIT", systemImage: "wand.and.stars")
                }
                .disabled(!show.canSplitStems || busy)
                .help(splitHelp)

                Button { isImporterPresented = true } label: {
                    Label("STEM FILES…", systemImage: "square.3.layers.3d")
                }
                .disabled(busy)
                .help("Already have stems? Attach up to \(StemRules.maxStems) files the same length as the song "
                      + "(select them all at once), e.g. from Logic's Stem Splitter or a producer's multitrack bounce.")
            }
        }
        .buttonStyle(EditChipStyle())
        .fileImporter(isPresented: $isImporterPresented, allowedContentTypes: [.audio],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task { await show.attachStems(urls) }
            }
        }
        .confirmationDialog("Delete the stems of \u{201C}\(song.title)\u{201D}?", isPresented: $confirmsDelete,
                            titleVisibility: .visible) {
            Button("Delete Stems", role: .destructive) { show.deleteStems() }
        } message: {
            Text("The stem files, mutes and levels are removed; getting them back means splitting again. "
                 + "To just hear the original, use FULL MIX instead.")
        }
        .confirmationDialog("Split \u{201C}\(song.title)\u{201D} again?", isPresented: $confirmsResplit,
                            titleVisibility: .visible) {
            Button("Split Again") { Task { await show.splitStemsWithAI() } }
        } message: {
            Text("The current stems, their mutes and levels are replaced.")
        }
    }

    private var stemMenu: some View {
        Menu {
            if show.canSplitStems {
                Button("Split Again with AI…", systemImage: "wand.and.stars") { confirmsResplit = true }
            }
            Button("Replace with Stem Files…", systemImage: "square.3.layers.3d") { isImporterPresented = true }
            Button("Reset Levels to 0 dB", systemImage: "arrow.counterclockwise") { show.resetStemGains() }
                .disabled(!(song.stems ?? []).contains { $0.gain != 0 })
            Divider()
            Button("Delete Stems…", systemImage: "trash", role: .destructive) { confirmsDelete = true }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Neon.magenta)
                .frame(width: 34, height: 30)
                .background(Neon.magentaSurface, in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Neon.magentaBorder))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(busy)
        .accessibilityLabel("More stem options")
        .help("Split again, replace, reset levels, delete")
    }

    private var splitHelp: String {
        show.canSplitStems
            ? "Split this song into 6 stems on this device (Demucs AI): vocals, drums, bass, guitar, piano, other. "
              + "Takes about 1/8 of the song's length on an M-series chip; playback is blocked meanwhile. "
              + "Done once per song: the stems are saved."
            : "AI model not bundled in this build: run tools/coreml/convert_htdemucs.py, then xcodegen generate"
    }
}

/// Segmented STEMS | FULL MIX. Switching reloads the song (stopped only) and keeps every stem file,
/// mute and level, so A/B against the original costs nothing.
struct StemsModeSwitch: View {
    let song: Song
    @Environment(ShowController.self) private var show

    var body: some View {
        HStack(spacing: 2) {
            segment("STEMS", systemImage: "square.3.layers.3d", selected: song.usesStems) { show.setPlaysFullMix(false) }
            segment("FULL MIX", systemImage: "waveform", selected: !song.usesStems) { show.setPlaysFullMix(true) }
        }
        .padding(2)
        .background(Neon.magentaSurface, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Neon.magentaBorder))
        .disabled(show.isPlaying)
        .help(show.isPlaying ? "Stop playback to switch" : "Play the stems or the original file. Nothing is deleted.")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback source")
    }

    private func segment(_ title: String, systemImage: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.mono(11, .semibold))
                .foregroundStyle(selected ? Neon.accentInk : Neon.magenta)
                .padding(.horizontal, 10)
                .frame(minHeight: 26)
                .background(selected ? Neon.magenta : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// EXPORT: saves what the stems play now (mutes + levels) as one M4A. While it renders the
/// button shows progress and cancels. Disabled while playing (the controller refuses too).
struct ExportMixButton: View {
    let isPad: Bool
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    var body: some View {
        if let progress = show.exportProgress {
            Button { show.cancelExport() } label: {
                Label("\(Int(progress * 100))%", systemImage: "xmark")
                    .monospacedDigit()
            }
            .buttonStyle(StripToggleStyle(isOn: true, isPad: isPad))
            .help("Cancel the export")
            .accessibilityLabel("Cancel export, \(Int(progress * 100)) percent")
        } else {
            Button { ui.exportMix(show) } label: {
                Label("EXPORT", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(StripToggleStyle(isOn: false, isPad: isPad))
            .disabled(show.isPlaying || show.splitProgress != nil)
            #if os(macOS)
            .help("Save this mix as M4A (⌘E): the stems that are on, at their levels. Stop playback first")
            #else
            .help("Save this mix as M4A: the stems that are on, at their levels. Stop playback first")
            #endif
        }
    }
}
