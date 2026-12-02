import NeonCueKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Stem mixer (live)

/// One toggle per stem: mute/unmute while playing (allowed under Stage Lock).
/// Mac keys Q W E R T Y U I sit under the cue keys 1–9; iPad pads fire on touch-down when locked.
struct StemStrip: View {
    let song: Song
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show

    private var stems: [Stem] { song.stems ?? [] }

    private var columns: Int {
        let perRow = metrics.isPad ? (metrics.width < 620 ? 2 : 4) : 6
        return max(1, min(stems.count, perRow))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Kicker(text: "Stems")
                Text("\(stems.filter { !$0.isMuted }.count)/\(stems.count) ON")
                    .font(.mono(11))
                    .foregroundStyle(Neon.cyan.opacity(0.85))
                Spacer()
                if metrics.width >= 760 {
                    Text(metrics.isPad
                         ? "TAP TO MUTE / UNMUTE"
                         : "KEYS \(StemRules.keyLabel(at: 0))–\(StemRules.keyLabel(at: stems.count - 1)) / MUTE")
                        .font(.system(size: 11))
                        .foregroundStyle(Color(hex: 0x89899E))
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns),
                      spacing: 8) {
                ForEach(Array(stems.enumerated()), id: \.element.id) { index, stem in
                    StemPad(index: index, stem: stem, metrics: metrics)
                }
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
            .accessibilityLabel("\(stem.name) stem")
            .accessibilityValue(isOn ? "On" : "Muted")
            .accessibilityHint("Toggles mute. Shortcut \(key)")
            .help("\(isOn ? "Mute" : "Unmute") \(stem.name) (\(key))")
    }

    private var label: some View {
        HStack(spacing: 8) {
            Text(key)
                .font(.mono(metrics.isPad ? 12 : 10, .semibold))
                .foregroundStyle(isOn ? Neon.accentInk : Color(hex: 0xC5C4D3))
                .frame(minWidth: metrics.isPad ? 26 : 19, minHeight: metrics.isPad ? 24 : 18)
                .background(isOn ? Neon.cyan : Color(hex: 0x20202E), in: RoundedRectangle(cornerRadius: 3))
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(isOn ? Neon.cyan : Color(hex: 0x474354)))
            VStack(alignment: .leading, spacing: 2) {
                Text(stem.name)
                    .font(.system(size: metrics.isPad ? 14 : 11, weight: .semibold))
                    .foregroundStyle(isOn ? Neon.text : Neon.dim)
                    .strikethrough(!isOn, color: Neon.dim)
                    .lineLimit(1)
                Text(isOn ? "ON" : "MUTED")
                    .font(.mono(10))
                    .foregroundStyle(isOn ? Neon.cyan : Neon.magenta)
            }
            Spacer(minLength: 0)
            Image(systemName: isOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .font(.system(size: metrics.isPad ? 14 : 11))
                .foregroundStyle(isOn ? Neon.cyan : Neon.dim)
        }
        .padding(.horizontal, metrics.isPad ? 12 : 9)
        .frame(maxWidth: .infinity, minHeight: metrics.isPad ? 56 : 40, alignment: .leading)
        .background(isOn ? Color(hex: 0x10232A) : Neon.pad, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(isOn ? Neon.cyan.opacity(0.55) : Neon.padBorder))
        .contentShape(RoundedRectangle(cornerRadius: 6))
    }
}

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

/// STEMS… attaches separated files (Demucs, Logic Stem Splitter, a producer's multitrack export);
/// FULL MIX goes back to the single file. Both need playback stopped.
struct StemTools: View {
    let song: Song
    @Environment(ShowController.self) private var show
    @State private var isImporterPresented = false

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
            } else {
                Button { Task { await show.splitStemsWithAI() } } label: {
                    Label("AI SPLIT", systemImage: "wand.and.stars")
                }
                .disabled(!show.canSplitStems || show.isImporting || show.isPlaying)
                .help(show.canSplitStems
                      ? "Split this song into 6 stems on this device (Demucs AI): vocals, drums, bass, guitar, piano, other. "
                        + "Takes about 1/8 of the song's length on an M-series chip; playback is blocked meanwhile."
                      : "AI model not bundled in this build: run tools/coreml/convert_htdemucs.py, then xcodegen generate")

                Button { isImporterPresented = true } label: {
                    Label(song.hasStems ? "REPLACE STEMS" : "STEMS…", systemImage: "square.3.layers.3d")
                }
                .disabled(show.isImporting || show.isPlaying)
                .help("Attach up to \(StemRules.maxStems) stems the same length as the song (select them all at once), "
                      + "e.g. from Logic's Stem Splitter or a producer's multitrack bounce.")

                if song.hasStems {
                    Button { show.removeStems() } label: {
                        Label("FULL MIX", systemImage: "waveform")
                    }
                    .disabled(show.isPlaying)
                    .help("Remove the stems and play the original single file again")
                }
            }
        }
        .buttonStyle(EditChipStyle())
        .fileImporter(isPresented: $isImporterPresented, allowedContentTypes: [.audio],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                Task { await show.attachStems(urls) }
            }
        }
    }
}
