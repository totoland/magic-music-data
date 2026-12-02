import NeonCueKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Waveform timeline

/// Waveform + bar grid + cue markers over a zoomable window of the song (`UIState.timeline`).
///
/// Zoom/pan is view-only, so it works under Stage Lock too:
/// - +/− / fit buttons in the header (⌘= ⌘− ⌘0), pinch (iPad, Mac trackpad), ⌘/⌥-scroll (Mac).
/// - Pan: drag the overview strip; two-finger horizontal scroll (Mac); drag the waveform when locked.
/// - In edit mode a drag on the waveform still scrubs/seeks (at the zoomed precision).
/// - While playing, the window pages to follow the playhead; jumps outside the window bring it into view.
struct WaveformTimeline: View {
    let song: Song
    let metrics: DeckMetrics
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui
    /// Local scrub position while dragging; committed to the engine on release.
    @State private var scrubTime: TimeInterval?
    /// Window start when a pan-drag (Stage Lock) began.
    @State private var panBase: TimeInterval?
    /// Viewport when a pinch began.
    @State private var pinchBase: TimelineViewport?
    @State private var dragActive = false
    /// A pinch happened during the current drag → don't seek when it ends.
    @State private var dragSawPinch = false

    private var viewport: TimelineViewport { ui.timeline }
    private var displayTime: TimeInterval { scrubTime ?? show.currentTime }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 14)

            GeometryReader { geo in
                let width = Double(geo.size.width)
                ZStack(alignment: .topLeading) {
                    if let grid = song.grid {
                        BarLinesCanvas(grid: grid, duration: song.duration, viewport: viewport)
                            .frame(height: metrics.waveAreaHeight)
                    }
                    WaveformCanvas(peaks: show.peaks, viewport: viewport, playTime: displayTime)
                        .frame(height: metrics.waveHeight)
                        .offset(y: metrics.isPad ? 25 : 34)

                    ForEach(Array(song.cues.enumerated()), id: \.element.id) { index, cue in
                        if viewport.contains(cue.time) {
                            CueMarker(index: index, cue: cue,
                                      height: metrics.waveAreaHeight - 19,
                                      hideLabel: !viewport.isZoomed && metrics.width < 620 && index % 2 == 1)
                                .offset(x: viewport.x(for: cue.time, width: width))
                        }
                    }

                    if viewport.contains(displayTime) {
                        PlayLine(height: metrics.waveAreaHeight - 25)
                            .offset(x: viewport.x(for: displayTime, width: width), y: 20)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .clipped()
                .contentShape(Rectangle())
                .gesture(dragGesture(width: width))
                .simultaneousGesture(pinchGesture(width: width))
                #if os(macOS)
                .background(ScrollWheelReader { event, location in
                    handleScroll(event, x: Double(location.x), width: width)
                })
                #endif
                .onAppear { ui.timelineWidth = width }
                .onChange(of: geo.size.width) { _, new in ui.timelineWidth = Double(new) }
            }
            .frame(height: metrics.waveAreaHeight)

            ruler

            if viewport.isZoomed {
                TimelineOverview(peaks: show.peaks, viewport: viewport, playTime: displayTime,
                                 cueTimes: song.cues.map(\.time)) { time in
                    ui.timeline.center(on: time)
                }
                .frame(height: metrics.isPad ? 26 : 20)
                .padding(.top, 8)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 15)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .background(Neon.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Neon.border))
        .animation(.easeOut(duration: 0.15), value: viewport.isZoomed)
        .onChange(of: song.id, initial: true) { ui.showTimeline(for: song) }
        .onChange(of: song.duration) { ui.showTimeline(for: song) }
        .onChange(of: show.currentTime) { old, new in
            if scrubTime == nil, panBase == nil, pinchBase == nil { ui.timeline.follow(from: old, to: new) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Timeline")
    }

    // MARK: Header & ruler

    private var header: some View {
        HStack(spacing: 10) {
            Text("TIMELINE / \(String(format: "%02d", songNumber))")
                .tracking(1)
            Spacer(minLength: 8)
            if metrics.width >= 620 {
                Text(headerHint)
                    .font(.mono(11))
                    .foregroundStyle(show.isLocked ? Color(hex: 0xB2B2C4) : Neon.magenta)
                    .lineLimit(1)
            }
            ZoomControls(viewport: viewport, isPad: metrics.isPad,
                         zoomIn: { ui.zoomTimeline(by: TimelineViewport.zoomStep, playhead: displayTime) },
                         zoomOut: { ui.zoomTimeline(by: 1 / TimelineViewport.zoomStep, playhead: displayTime) },
                         fit: { ui.timeline.fit() })
        }
        .font(.system(size: 11))
        .foregroundStyle(Color(hex: 0x9D9DB2))
        .accessibilityElement(children: .contain)
    }

    private var headerHint: String {
        switch (show.isLocked, viewport.isZoomed) {
        case (true, false): song.hasStems
            ? "\(song.stems?.count ?? 0) STEMS · \(song.formatDescription)"
            : "SINGLE FILE · \(song.formatDescription)"
        case (true, true): "DRAG TO SCROLL"
        case (false, false): "DRAG TO SEEK · EDIT MODE"
        case (false, true): "DRAG TO SEEK · STRIP TO SCROLL"
        }
    }

    private var ruler: some View {
        let fine = viewport.length < 30
        return HStack {
            ForEach(0..<6, id: \.self) { i in
                if metrics.width >= 620 || i % 2 == 0 || i == 5 {
                    let time = viewport.start + viewport.length * Double(i) / 5
                    Text(fine ? TimeFormat.withTenths(time) : TimeFormat.minutesSeconds(time))
                    if i < 5 { Spacer(minLength: 0) }
                }
            }
        }
        .font(.mono(11))
        .foregroundStyle(Color(hex: 0x9693AD))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Position")
        .accessibilityValue("\(TimeFormat.minutesSeconds(show.currentTime)) of \(TimeFormat.minutesSeconds(song.duration))")
        .accessibilityAdjustableAction { direction in
            let step: TimeInterval = direction == .increment ? 5 : -5
            show.seek(to: show.currentTime + step)
        }
    }

    private var songNumber: Int {
        (show.library.songs.firstIndex { $0.id == song.id } ?? 0) + 1
    }

    // MARK: Gestures

    private func dragGesture(width: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if !dragActive {
                    dragActive = true
                    dragSawPinch = pinchBase != nil
                }
                guard !dragSawPinch, pinchBase == nil else { return }
                if show.isLocked {
                    // Locked: dragging scrolls the zoomed view (never seeks).
                    guard viewport.isZoomed else { return }
                    let base = panBase ?? viewport.start
                    panBase = base
                    ui.timeline.setStart(base - Double(value.translation.width) * viewport.secondsPerPoint(width: width))
                } else {
                    scrubTime = viewport.time(at: Double(value.location.x), width: width)
                }
            }
            .onEnded { value in
                defer {
                    scrubTime = nil
                    panBase = nil
                    dragActive = false
                    dragSawPinch = false
                }
                guard !dragSawPinch else { return }
                let time = viewport.time(at: Double(value.location.x), width: width)
                if show.isLocked {
                    // A tap (not a scroll) explains the lock: seek() refuses and sets the status.
                    if abs(value.translation.width) < 4 { show.seek(to: time) }
                } else {
                    show.seek(to: time)
                }
            }
    }

    private func pinchGesture(width: Double) -> some Gesture {
        MagnifyGesture(minimumScaleDelta: 0.01)
            .onChanged { value in
                let base = pinchBase ?? viewport
                if pinchBase == nil {
                    pinchBase = base
                    dragSawPinch = true
                    scrubTime = nil
                }
                var next = base
                next.zoom(by: Double(value.magnification),
                          anchor: base.time(at: Double(value.startLocation.x), width: width))
                ui.timeline = next
            }
            .onEnded { _ in pinchBase = nil }
    }

    #if os(macOS)
    /// ⌘/⌥ + scroll zooms around the pointer; horizontal scroll pans when zoomed.
    /// Plain vertical scroll passes through to the page.
    private func handleScroll(_ event: NSEvent, x: Double, width: Double) -> Bool {
        let precise = event.hasPreciseScrollingDeltas
        let dx = Double(event.scrollingDeltaX), dy = Double(event.scrollingDeltaY)
        if !event.modifierFlags.intersection([.command, .option]).isEmpty {
            guard dy != 0 else { return true }
            ui.timeline.zoom(by: exp(dy * (precise ? 0.01 : 0.1)), anchor: viewport.time(at: x, width: width))
            return true
        }
        guard viewport.isZoomed, abs(dx) > abs(dy) else { return false }
        ui.timeline.pan(by: -dx * (precise ? 1 : 10) * viewport.secondsPerPoint(width: width))
        return true
    }
    #endif
}

/// − / zoom level (tap = fit) / +
struct ZoomControls: View {
    let viewport: TimelineViewport
    let isPad: Bool
    let zoomIn: () -> Void
    let zoomOut: () -> Void
    let fit: () -> Void

    private var size: CGFloat { isPad ? 34 : 24 }

    var body: some View {
        HStack(spacing: 4) {
            button("minus", label: "Zoom out", enabled: viewport.isZoomed, action: zoomOut)
                #if os(iOS)
                .keyboardShortcut("-", modifiers: .command)
                #endif
            Button(action: fit) {
                Text(zoomLabel)
                    .font(.mono(isPad ? 12 : 11, .semibold))
                    .foregroundStyle(viewport.isZoomed ? Neon.accent : Color(hex: 0x9D9DB2))
                    .frame(minWidth: isPad ? 46 : 38, minHeight: size)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!viewport.isZoomed)
            .accessibilityLabel("Fit whole song")
            .accessibilityValue("Zoom \(zoomLabel)")
            .help("Fit the whole song (⌘0)")
            #if os(iOS)
            .keyboardShortcut("0", modifiers: .command)
            #endif
            button("plus", label: "Zoom in", enabled: viewport.canZoomIn, action: zoomIn)
                #if os(iOS)
                .keyboardShortcut("=", modifiers: .command)
                #endif
        }
        .padding(.horizontal, 2)
        .background(Color(hex: 0x15151F), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Neon.border))
    }

    private var zoomLabel: String {
        let z = viewport.zoom
        return z < 1.05 ? "FIT" : (z < 10 ? String(format: "%.1f×", z) : String(format: "%.0f×", z))
    }

    private func button(_ icon: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: isPad ? 13 : 11, weight: .bold))
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? Neon.text : Neon.dim)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .help("\(label) (\(label == "Zoom in" ? "⌘=" : "⌘−"), pinch, or ⌘-scroll)")
    }
}

/// Bars like the prototype: 4pt pitch, cyan ahead of the playhead, lime behind it.
struct WaveformCanvas: View {
    let peaks: [Float]
    let viewport: TimelineViewport
    let playTime: TimeInterval

    var body: some View {
        Canvas { ctx, size in
            let pitch: CGFloat = 4
            let barWidth: CGFloat = 2.8
            let count = max(1, Int(size.width / pitch))
            let duration = viewport.duration
            let bars = duration > 0
                ? WaveformAnalyzer.bars(from: peaks, count: count,
                                        start: viewport.start / duration, end: viewport.end / duration)
                : []
            let mid = size.height / 2
            let step = size.width / CGFloat(count)
            let playedX = CGFloat(viewport.x(for: playTime, width: Double(size.width)))

            for i in 0..<count {
                let x = CGFloat(i) * step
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

/// Bar (measure) lines under the waveform for the visible window. Labels thin out to stay readable;
/// beat lines appear once zoomed in far enough to place a cue between bars.
struct BarLinesCanvas: View {
    let grid: BarGrid
    let duration: TimeInterval
    let viewport: TimelineViewport

    var body: some View {
        Canvas { ctx, size in
            guard duration > 0, viewport.length > 0 else { return }
            let width = Double(size.width)
            let pxPerBar = width * grid.barLength / viewport.length
            guard pxPerBar >= 2 else { return }
            // Pick the smallest power-of-two stride that leaves ≥ 34 pt between labels.
            var labelStride = 1
            while Double(labelStride) * pxPerBar < 34 { labelStride *= 2 }
            let phraseStride = 4  // brighter line every 4 bars (a phrase)
            let pxPerBeat = pxPerBar / Double(grid.beatsPerBar)

            let first = Int(((viewport.start - grid.downbeatOffset) / grid.barLength).rounded(.down))
            let last = Int(((viewport.end - grid.downbeatOffset) / grid.barLength).rounded(.up))
            for k in first...max(first, last) {
                let time = grid.downbeatOffset + Double(k) * grid.barLength
                let bar = k + 1

                if pxPerBeat >= 10 {
                    for beat in 1..<grid.beatsPerBar {
                        let beatTime = time + Double(beat) * grid.beatLength
                        guard beatTime >= 0, beatTime <= duration, viewport.contains(beatTime) else { continue }
                        let x = viewport.x(for: beatTime, width: width)
                        var line = Path()
                        line.move(to: CGPoint(x: x, y: 24))
                        line.addLine(to: CGPoint(x: x, y: size.height - 14))
                        ctx.stroke(line, with: .color(Color(hex: 0x7A6E9C, opacity: 0.08)),
                                   style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    }
                }

                guard time >= 0, time <= duration, viewport.contains(time) else { continue }
                let x = viewport.x(for: time, width: width)
                let isPhrase = (bar - 1) % phraseStride == 0
                var line = Path()
                line.move(to: CGPoint(x: x, y: 24))
                line.addLine(to: CGPoint(x: x, y: size.height - 14))
                ctx.stroke(line, with: .color(Color(hex: 0x7A6E9C, opacity: isPhrase ? 0.34 : 0.13)), lineWidth: 1)

                if bar >= 1, (bar - 1) % labelStride == 0, x + 16 <= width {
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

/// Whole-song mini waveform under a zoomed timeline: the bright box is the visible window.
/// Tap or drag to move the window (view-only, works under Stage Lock).
struct TimelineOverview: View {
    let peaks: [Float]
    let viewport: TimelineViewport
    let playTime: TimeInterval
    let cueTimes: [TimeInterval]
    let move: (TimeInterval) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = Double(geo.size.width)
            Canvas { ctx, size in
                let duration = viewport.duration
                guard duration > 0 else { return }
                func x(_ t: TimeInterval) -> CGFloat { CGFloat(t / duration) * size.width }

                let count = max(1, Int(size.width / 3))
                let bars = WaveformAnalyzer.bars(from: peaks, count: count)
                let mid = size.height / 2
                for i in 0..<count {
                    let peak = bars.isEmpty ? 0.04 : CGFloat(bars[i])
                    let h = max(1, peak * (size.height - 6))
                    ctx.fill(Path(CGRect(x: CGFloat(i) * size.width / CGFloat(count), y: mid - h / 2,
                                         width: 1.8, height: h)),
                             with: .color(Neon.cyan.opacity(0.32)))
                }
                for t in cueTimes {
                    ctx.fill(Path(CGRect(x: x(t), y: 0, width: 1, height: size.height)),
                             with: .color(Neon.magenta.opacity(0.55)))
                }
                let window = CGRect(x: x(viewport.start), y: 0.5,
                                    width: max(3, x(viewport.end) - x(viewport.start)), height: size.height - 1)
                ctx.fill(Path(roundedRect: window, cornerRadius: 3), with: .color(Neon.accent.opacity(0.10)))
                ctx.stroke(Path(roundedRect: window, cornerRadius: 3), with: .color(Neon.accent.opacity(0.7)),
                           lineWidth: 1)
                ctx.fill(Path(CGRect(x: x(playTime), y: 0, width: 1.5, height: size.height)),
                         with: .color(Neon.accent))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard width > 0 else { return }
                move(min(max(0, Double(value.location.x) / width), 1) * viewport.duration)
            })
        }
        .accessibilityElement()
        .accessibilityLabel("Timeline overview")
        .accessibilityValue("Showing \(TimeFormat.minutesSeconds(viewport.start)) to \(TimeFormat.minutesSeconds(viewport.end))")
        .accessibilityAdjustableAction { direction in
            let step = viewport.length * 0.5
            move(viewport.start + viewport.length / 2 + (direction == .increment ? step : -step))
        }
    }
}

#if os(macOS)
/// Delivers scroll-wheel / trackpad scroll events over this view without blocking clicks:
/// a local event monitor, filtered to the view's bounds. Return true from `onScroll` to consume.
struct ScrollWheelReader: NSViewRepresentable {
    var onScroll: (NSEvent, CGPoint) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) { view.onScroll = onScroll }

    final class MonitorView: NSView {
        var onScroll: ((NSEvent, CGPoint) -> Bool)?
        private var monitor: Any?

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            // Local monitors run on the main thread.
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                nonisolated(unsafe) let event = event
                let consumed = MainActor.assumeIsolated { () -> Bool in
                    guard let self, event.window === self.window else { return false }
                    let point = self.convert(event.locationInWindow, from: nil)
                    return self.bounds.contains(point) && self.onScroll?(event, point) == true
                }
                return consumed ? nil : event
            }
        }
    }
}
#endif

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
    @Environment(UIState.self) private var ui

    /// Snaps to the bar in the whole-song view; when zoomed, only if the playhead is within a few
    /// points of a bar line, so a precisely placed playhead is kept.
    private var addCueTitle: String {
        let time = show.cueTimeAtPlayhead(snapWithin: ui.cueSnapTolerance)
        if let grid = song.grid, abs(grid.nearestDownbeat(to: time) - time) < 0.001 {
            return "ADD CUE @ BAR \(grid.position(at: time).bar)"
        }
        return "ADD CUE @ \(TimeFormat.withTenths(time))"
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
                    Button { show.addCueAtPlayhead(snapWithin: ui.cueSnapTolerance) } label: {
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
