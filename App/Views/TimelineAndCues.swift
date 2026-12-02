import NeonCueKit
import SwiftUI

// MARK: - Waveform timeline

struct WaveformTimeline: View {
    let song: Song
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show
    /// Local scrub position while dragging; committed to the engine on release.
    @State private var scrubTime: TimeInterval?

    private var displayTime: TimeInterval { scrubTime ?? show.currentTime }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("TIMELINE / \(String(format: "%02d", songNumber))")
                    .tracking(1)
                Spacer()
                Text(show.isLocked ? "SINGLE FILE · \(song.formatDescription)" : "DRAG TO SEEK · EDIT MODE")
                    .font(.mono(11))
                    .foregroundStyle(show.isLocked ? Color(hex: 0xB2B2C4) : Neon.magenta)
            }
            .font(.system(size: 11))
            .foregroundStyle(Color(hex: 0x9D9DB2))
            .padding(.bottom, 14)

            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    if let grid = song.grid {
                        BarLinesCanvas(grid: grid, duration: song.duration)
                            .frame(height: metrics.waveAreaHeight)
                    }
                    WaveformCanvas(peaks: show.peaks,
                                   progress: song.duration > 0 ? displayTime / song.duration : 0)
                        .frame(height: metrics.waveHeight)
                        .offset(y: metrics.isPad ? 25 : 34)

                    ForEach(Array(song.cues.enumerated()), id: \.element.id) { index, cue in
                        CueMarker(index: index, cue: cue,
                                  height: metrics.waveAreaHeight - 19,
                                  hideLabel: metrics.width < 620 && index % 2 == 1)
                            .offset(x: x(for: cue.time, width: geo.size.width))
                    }

                    PlayLine(height: metrics.waveAreaHeight - 25)
                        .offset(x: x(for: displayTime, width: geo.size.width), y: 20)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(scrubGesture(width: geo.size.width))
            }
            .frame(height: metrics.waveAreaHeight)

            HStack {
                ForEach(Array(stride(from: 0.0, through: 1.0, by: 0.2).enumerated()), id: \.offset) { i, fraction in
                    if metrics.width >= 620 || i % 2 == 0 {
                        Text(TimeFormat.minutesSeconds(song.duration * fraction))
                        if fraction < 1 { Spacer(minLength: 0) }
                    }
                }
            }
            .font(.mono(11))
            .foregroundStyle(Color(hex: 0x9693AD))
        }
        .padding(.horizontal, 15)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .background(Neon.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Neon.border))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Timeline")
        .accessibilityValue("\(TimeFormat.minutesSeconds(show.currentTime)) of \(TimeFormat.minutesSeconds(song.duration))")
        .accessibilityAdjustableAction { direction in
            let step: TimeInterval = direction == .increment ? 5 : -5
            show.seek(to: show.currentTime + step)
        }
    }

    private var songNumber: Int {
        (show.library.songs.firstIndex { $0.id == song.id } ?? 0) + 1
    }

    private func x(for time: TimeInterval, width: CGFloat) -> CGFloat {
        guard song.duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, time / song.duration))) * width
    }

    private func scrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !show.isLocked else { return }
                scrubTime = time(at: value.location.x, width: width)
            }
            .onEnded { value in
                // When locked, seek() just reports "STAGE LOCK / USE CUE PADS TO JUMP".
                show.seek(to: time(at: value.location.x, width: width))
                scrubTime = nil
            }
    }

    private func time(at x: CGFloat, width: CGFloat) -> TimeInterval {
        guard width > 0 else { return 0 }
        return Double(min(max(0, x / width), 1)) * song.duration
    }
}

/// Bars like the prototype: 4pt pitch, cyan ahead of the playhead, lime behind it.
struct WaveformCanvas: View {
    let peaks: [Float]
    let progress: Double

    var body: some View {
        Canvas { ctx, size in
            let pitch: CGFloat = 4
            let barWidth: CGFloat = 2.8
            let count = max(1, Int(size.width / pitch))
            let bars = WaveformAnalyzer.bars(from: peaks, count: count)
            let mid = size.height / 2
            let playedX = CGFloat(progress) * size.width

            for i in 0..<count {
                let x = CGFloat(i) * (size.width / CGFloat(count))
                let peak = bars.isEmpty ? 0.04 : CGFloat(bars[i])
                let h = max(2, 4 + peak * (size.height - 4))
                let rect = CGRect(x: x, y: mid - h / 2, width: barWidth, height: h)
                let played = x <= playedX
                ctx.fill(Path(roundedRect: rect, cornerRadius: 0.5),
                         with: .color(played ? Neon.played.opacity(0.92) : Neon.cyan.opacity(0.75)))
            }
        }
        .drawingGroup()
        .accessibilityHidden(true)
    }
}

/// Bar (measure) lines under the waveform. Labels thin out to stay readable at any width.
struct BarLinesCanvas: View {
    let grid: BarGrid
    let duration: TimeInterval

    var body: some View {
        Canvas { ctx, size in
            guard duration > 0 else { return }
            let downbeats = grid.downbeats(upTo: duration)
            let pxPerBar = size.width * CGFloat(grid.barLength / duration)
            guard pxPerBar >= 2 else { return }
            // Pick the smallest power-of-two stride that leaves ≥ 34 pt between labels.
            var labelStride = 1
            while CGFloat(labelStride) * pxPerBar < 34 { labelStride *= 2 }
            let phraseStride = 4  // brighter line every 4 bars (a phrase)

            for time in downbeats {
                let bar = grid.position(at: time).bar
                let x = CGFloat(time / duration) * size.width
                let isPhrase = (bar - 1) % phraseStride == 0
                var line = Path()
                line.move(to: CGPoint(x: x, y: 24))
                line.addLine(to: CGPoint(x: x, y: size.height - 14))
                ctx.stroke(line, with: .color(Color(hex: 0x7A6E9C, opacity: isPhrase ? 0.34 : 0.13)), lineWidth: 1)

                if bar >= 1, (bar - 1) % labelStride == 0 {
                    ctx.draw(
                        Text("\(bar)").font(.mono(9)).foregroundStyle(Color(hex: 0x8A84A6)),
                        at: CGPoint(x: x + 3, y: size.height - 7), anchor: .leading)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct CueMarker: View {
    let index: Int
    let cue: Cue
    let height: CGFloat
    let hideLabel: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Path { p in
                p.move(to: .zero)
                p.addLine(to: CGPoint(x: 0, y: height))
            }
            .stroke(Neon.marker, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            .frame(width: 1, height: height)

            if !hideLabel {
                Text("\(index + 1) \(cue.name.uppercased())")
                    .font(.system(size: 11))
                    .tracking(0.4)
                    .foregroundStyle(Color(hex: 0xA7A0B8))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 3)
                    .background(Neon.surface)
                    .offset(x: 4)
            }
        }
        .allowsHitTesting(false)
    }
}

struct PlayLine: View {
    let height: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(Neon.accent)
                .frame(width: 1, height: height)
                .shadow(color: Neon.accent.opacity(0.35), radius: 5)
            Triangle()
                .fill(Neon.accent)
                .frame(width: 8, height: 7)
        }
        .frame(width: 8)
        .offset(x: -4)
        .allowsHitTesting(false)
    }
}

struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}

// MARK: - Hot cues

struct CueSection: View {
    let song: Song
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show

    private var addCueTitle: String {
        if let grid = song.grid {
            let bar = grid.position(at: grid.nearestDownbeat(to: show.currentTime)).bar
            return "ADD CUE @ BAR \(bar)"
        }
        return "ADD CUE @ \(TimeFormat.withTenths(show.currentTime))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Kicker(text: "Hot cues")
                Spacer()
                if show.isLocked {
                    if metrics.width >= 760 {
                        Text(metrics.isPad ? "TAP A PAD TO JUMP + PLAY" : "KEYS 1–\(max(1, song.cues.count)) / JUMP + PLAY")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(hex: 0x89899E))
                    }
                } else {
                    Button { show.addCueAtPlayhead() } label: {
                        Label(addCueTitle, systemImage: "plus")
                            .font(.mono(11, .semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                            .background(Neon.magentaSurface, in: RoundedRectangle(cornerRadius: 5))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Neon.magentaBorder))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Neon.magenta)
                    .disabled(song.cues.count >= CueRules.maxCues)
                    .help("Add a cue at the playhead (⌘K) — snaps to the nearest bar when the song has a tempo. Right-click / long-press a pad to rename, move or delete.")
                }
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: metrics.isPad ? 10 : 8),
                                     count: metrics.cueColumns),
                      spacing: metrics.isPad ? 10 : 8) {
                ForEach(Array(song.cues.enumerated()), id: \.element.id) { index, cue in
                    CuePad(index: index, cue: cue, metrics: metrics, isActive: index == show.activeCueIndex,
                           bar: song.grid?.position(at: cue.time).bar)
                }
            }

            Text(show.status)
                .font(.mono(11))
                .tracking(0.3)
                .foregroundStyle(Neon.accent)
                .lineLimit(1)
                .frame(minHeight: 17, alignment: .leading)
                .padding(.top, -2)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

struct CuePad: View {
    let index: Int
    let cue: Cue
    let metrics: DeckMetrics
    let isActive: Bool
    /// Bar number of the cue when the song has a grid.
    var bar: Int?
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    private var keyLabel: String { "\(index + 1)" }
    private var barLabel: String? { bar.map { "BAR \($0)" } }

    var body: some View {
        Button { show.triggerCue(at: index) } label: { label }
            // Under Stage Lock pads fire on press-down; in edit mode on release so long-press menus work.
            .buttonStyle(InstantButtonStyle(instant: show.isLocked))
            .keyboardShortcut(KeyEquivalent(Character(keyLabel)), modifiers: [])
            .accessibilityLabel("Play from \(cue.name), \(TimeFormat.minutesSeconds(cue.time)). Shortcut \(keyLabel)")
            .accessibilityAddTraits(isActive ? .isSelected : [])
            .contextMenu {
                if !show.isLocked {
                    Button("Rename…") {
                        ui.renameText = cue.name
                        ui.renamingCue = cue
                    }
                    Button("Move to Playhead (\(TimeFormat.withTenths(show.currentTime)))") {
                        show.moveCueToPlayhead(id: cue.id)
                    }
                    Divider()
                    Button("Delete Cue", role: .destructive) { show.deleteCue(id: cue.id) }
                }
            }
    }

    @ViewBuilder
    private var label: some View {
        Group {
            if metrics.isPad {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        name.font(.system(size: metrics.width < 620 ? 13 : 16, weight: .semibold))
                        time.font(.mono(12))
                    }
                    Spacer(minLength: 0)
                    keyCap(size: 32, fontSize: 13)
                }
                .padding(.horizontal, metrics.width < 620 ? 12 : 16)
                .padding(.vertical, 12)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        keyCap(size: 19, fontSize: 11)
                        Spacer(minLength: 0)
                        if let barLabel {
                            Text(barLabel)
                                .font(.mono(10))
                                .foregroundStyle(isActive ? Neon.accent.opacity(0.8) : Neon.dim)
                                .lineLimit(1)
                        }
                    }
                    name.font(.system(size: 11, weight: .semibold))
                    Spacer(minLength: 0)
                    time.font(.mono(11))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 11)
            }
        }
        .frame(maxWidth: .infinity, minHeight: metrics.padMinHeight, alignment: .leading)
        .background(background)
        .overlay(alignment: .top) {
            // Inset highlight line at the top of each pad.
            Rectangle()
                .fill(isActive ? Neon.accent : Color(hex: 0x767088))
                .frame(height: 2)
                .padding(.horizontal, 1)
                .padding(.top, 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(isActive ? Neon.accent : Neon.padBorder))
        .shadow(color: Neon.accent.opacity(isActive ? 0.16 : 0), radius: 16)
        .contentShape(RoundedRectangle(cornerRadius: 6))
    }

    private var name: some View {
        Text(cue.name.uppercased())
            .tracking(0.2)
            .lineLimit(1)
            .foregroundStyle(isActive ? Neon.accent : Neon.text)
    }

    private var time: some View {
        // iPad pads show "00:52.0 · BAR 28" on one line; Mac shows the bar in the key row.
        let text = metrics.isPad && barLabel != nil
            ? "\(TimeFormat.withTenths(cue.time)) · \(barLabel!)"
            : TimeFormat.withTenths(cue.time)
        return Text(text)
            .foregroundStyle(Color(hex: 0xA3A2B8))
            .lineLimit(1)
    }

    private func keyCap(size: CGFloat, fontSize: CGFloat) -> some View {
        Text(keyLabel)
            .font(.mono(fontSize, .semibold))
            .foregroundStyle(isActive ? Neon.accentInk : Color(hex: 0xC5C4D3))
            .frame(minWidth: size, minHeight: size * 0.95)
            .background(isActive ? Neon.accent : Color(hex: 0x20202E), in: RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(isActive ? Neon.accent : Color(hex: 0x474354)))
    }

    @ViewBuilder
    private var background: some View {
        if isActive {
            LinearGradient(colors: [Color(hex: 0x2A321B), Color(hex: 0x191E18)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        } else {
            Neon.pad
        }
    }
}
