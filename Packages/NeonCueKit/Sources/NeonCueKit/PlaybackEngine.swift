import AVFoundation
import Foundation

/// Abstraction over the audio engine so the show controller can be tested with a fake.
@MainActor
public protocol PlaybackEngine: AnyObject {
    var duration: TimeInterval { get }
    var currentTime: TimeInterval { get }
    var isPlaying: Bool { get }
    /// Metronome / count-in configuration. Changing it while playing reschedules the clicks.
    var clickPlan: ClickPlan { get set }
    /// Seconds left before the music starts (> 0 only during a count-in).
    var countInRemaining: TimeInterval { get }
    /// Output device + click routing. Applying it stops playback (callers only change it when stopped).
    var outputConfig: OutputConfig { get set }
    /// The wiring actually in effect (may mute the click if the route is unavailable).
    var outputPlan: OutputPlan { get }
    var outputDeviceName: String { get }
    /// Re-reads the hardware (channel count / device) and re-applies routing.
    func reapplyOutput()
    /// Called once when playback reaches the end of the file (not on stop/pause/seek).
    var onFinished: (() -> Void)? { get set }
    /// Called when the system stops the engine (device unplugged, route change).
    var onInterrupted: (() -> Void)? { get set }

    /// Loads one file, or several stems that play sample-aligned as one song.
    func load(urls: [URL]) throws
    func unload()
    /// Per-track mute, same order as `load(urls:)`. Live control: changes apply while playing,
    /// with a short fade so a mute never clicks.
    var trackMutes: [Bool] { get set }
    /// Per-track level in dB (cut or boost), same order as `load(urls:)`. Live control.
    var trackGains: [Double] { get set }
    /// Key change in semitones for everything the song plays (full mix or all stems together).
    /// Live control; tempo is unchanged.
    var transpose: Int { get set }
    /// Starts playback; with `countIn` the click plan's count-in plays first.
    func play(countIn: Bool) throws
    func pause()
    func stop()
    /// Moves the playhead; starts playback if `play` is true.
    func seek(to time: TimeInterval, play: Bool, countIn: Bool) throws
}

public extension PlaybackEngine {
    func load(url: URL) throws { try load(urls: [url]) }
    func play() throws { try play(countIn: false) }
    func seek(to time: TimeInterval, play: Bool) throws { try seek(to: time, play: play, countIn: false) }
}

public enum PlaybackError: LocalizedError {
    case noFileLoaded
    case engineStart(Error)

    public var errorDescription: String? {
        switch self {
        case .noFileLoaded: "No audio file loaded"
        case .engineStart(let error): "Audio engine failed to start: \(error.localizedDescription)"
        }
    }
}

/// Two AVAudioEngines on the same output device: one for the backing track, one for the
/// click. Separate engines let each be channel-mapped to different hardware outputs
/// (click to in-ears, never the PA). Both start against the same host-clock timestamp,
/// so clicks stay aligned with the music and the count-in hands over exactly on the beat.
///
/// The music engine holds one player node per track: the full mix, or the song's stems.
/// All stem nodes are scheduled from the same song time and started on one host timestamp,
/// so they stay sample-aligned through every cue jump. The longest file is the reference
/// for the playhead and the end-of-song callback.
@MainActor
public final class AudioEnginePlayer: PlaybackEngine {
    private let engine = AVAudioEngine()
    private let clickEngine = AVAudioEngine()
    private var nodes: [AVAudioPlayerNode] = []
    /// One gain stage per player (same order), between the player and the main mixer.
    private var gainStages: [AVAudioUnitEQ] = []
    /// Every track's gain stage feeds this bus, then one pitch shifter, then the main mixer:
    /// stems are shifted as one sum, so they stay phase-coherent and cost one unit of CPU.
    private let songBus = AVAudioMixerNode()
    private let pitchStage = AVAudioUnitTimePitch()
    private let clickNode = AVAudioPlayerNode()
    private let clickFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private lazy var accentClick = ClickSound.buffer(format: clickFormat, frequency: 1_760, gain: 0.9)
    private lazy var beatClick = ClickSound.buffer(format: clickFormat, frequency: 1_175, gain: 0.55)

    private var files: [AVAudioFile] = []
    /// Index of the longest file: drives the playhead and the end-of-song callback.
    private var reference = 0
    private var rampTasks: [Int: Task<Void, Never>] = [:]
    /// Frame (in the reference file) the current segment was scheduled from.
    private var segmentStart: AVAudioFramePosition = 0
    /// Host time at which the music (not the count-in) starts.
    private var musicStartHost: UInt64 = 0
    /// Bumped on every reschedule/stop so stale completion callbacks are ignored.
    private var generation = 0
    private var configObservers: [NSObjectProtocol] = []
    private var lastOutputApply = Date.distantPast

    /// Scheduling lead when clicks must line up with the music (covers the render-ahead).
    private static let syncLead: TimeInterval = 0.03

    public private(set) var isPlaying = false
    public var onFinished: (() -> Void)?
    public var onInterrupted: (() -> Void)?

    public private(set) var outputPlan = OutputRouter.plan(route: .withMusic, deviceChannels: 2)
    public private(set) var outputDeviceName = "SYSTEM OUTPUT"

    public var outputConfig = OutputConfig() {
        didSet { if outputConfig != oldValue { applyOutputConfig() } }
    }

    public var clickPlan = ClickPlan() {
        didSet {
            clickNode.volume = clickPlan.volume
            guard clickPlan != oldValue, isPlaying, countInRemaining == 0 else { return }
            rescheduleClicksFromNow()
        }
    }

    public var trackMutes: [Bool] = [] {
        didSet { applyMutes(fade: isPlaying) }
    }

    /// Applied on a gain stage after each player (node volume tops out at 1, so it can't boost;
    /// volume stays the mute fader).
    public var trackGains: [Double] = [] {
        didSet {
            for (index, stage) in gainStages.enumerated() {
                stage.globalGain = Float(trackGains.indices.contains(index) ? trackGains[index] : 0)
            }
        }
    }

    /// Bypassed at 0 so the original key plays untouched. TimePitch measured at 0 ms latency
    /// (offline, 48 kHz), so clicks and the playhead stay aligned when the key changes.
    public var transpose = 0 {
        didSet {
            pitchStage.pitch = Float(transpose * 100)
            pitchStage.bypass = transpose == 0
        }
    }

    public init() {
        engine.attach(songBus)
        engine.attach(pitchStage)
        pitchStage.bypass = true
        clickEngine.attach(clickNode)
        clickEngine.connect(clickNode, to: clickEngine.mainMixerNode, format: clickFormat)
        clickNode.volume = clickPlan.volume
        for observed in [engine, clickEngine] {
            configObservers.append(NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: observed, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleConfigurationChange() }
            })
        }
        applyOutputConfig()
    }

    private var file: AVAudioFile? { files.indices.contains(reference) ? files[reference] : nil }
    private var node: AVAudioPlayerNode? { nodes.indices.contains(reference) ? nodes[reference] : nil }
    private var sampleRate: Double { file?.processingFormat.sampleRate ?? 44_100 }
    private var totalFrames: AVAudioFramePosition { file?.length ?? 0 }

    public var duration: TimeInterval {
        guard file != nil else { return 0 }
        return Double(totalFrames) / sampleRate
    }

    /// Number of player nodes currently loaded (1 = full mix).
    public var trackCount: Int { nodes.count }

    public var currentTime: TimeInterval {
        Double(currentFrame) / sampleRate
    }

    public var countInRemaining: TimeInterval {
        guard isPlaying else { return 0 }
        let now = mach_absolute_time()
        guard musicStartHost > now else { return 0 }
        return AVAudioTime.seconds(forHostTime: musicStartHost - now)
    }

    private var currentFrame: AVAudioFramePosition {
        guard isPlaying, countInRemaining == 0, let node,
              let renderTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: renderTime)
        else { return segmentStart }
        let played = max(0, playerTime.sampleTime)
        return min(totalFrames, segmentStart + played)
    }

    public func load(urls: [URL]) throws {
        stopNodes()
        // Open everything first: a missing stem must not leave a half-loaded song.
        let newFiles = try urls.map { try AVAudioFile(forReading: $0) }
        guard !newFiles.isEmpty else { throw PlaybackError.noFileLoaded }
        detachNodes()
        files = newFiles
        reference = newFiles.indices.max { a, b in
            Double(newFiles[a].length) / newFiles[a].processingFormat.sampleRate
                < Double(newFiles[b].length) / newFiles[b].processingFormat.sampleRate
        } ?? 0
        connectSongBus(format: newFiles[reference].processingFormat)
        for newFile in newFiles {
            let player = AVAudioPlayerNode()
            let stage = Self.makeGainStage()
            engine.attach(player)
            engine.attach(stage)
            connect(player, through: stage, format: newFile.processingFormat)
            nodes.append(player)
            gainStages.append(stage)
        }
        segmentStart = 0
        trackMutes = Array(repeating: false, count: newFiles.count)
        trackGains = Array(repeating: 0, count: newFiles.count)
        engine.prepare()
    }

    public func unload() {
        stopNodes()
        detachNodes()
        files = []
        reference = 0
        segmentStart = 0
    }

    private func detachNodes() {
        for task in rampTasks.values { task.cancel() }
        rampTasks = [:]
        for player in nodes { engine.detach(player) }
        for stage in gainStages { engine.detach(stage) }
        nodes = []
        gainStages = []
    }

    /// A bypassed single-band EQ used only for its global gain (−96…+24 dB, no latency).
    private static func makeGainStage() -> AVAudioUnitEQ {
        let stage = AVAudioUnitEQ(numberOfBands: 1)
        stage.bands[0].bypass = true
        stage.globalGain = 0
        return stage
    }

    private func connect(_ player: AVAudioPlayerNode, through stage: AVAudioUnitEQ, format: AVAudioFormat) {
        engine.connect(player, to: stage, format: format)
        engine.connect(stage, to: songBus, fromBus: 0, toBus: songBus.nextAvailableInputBus, format: format)
    }

    /// songBus → pitch → main mixer, stereo at the song's rate (the bus mixes and resamples).
    private func connectSongBus(format: AVAudioFormat) {
        let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2)!
        engine.disconnectNodeOutput(songBus)
        engine.disconnectNodeOutput(pitchStage)
        engine.connect(songBus, to: pitchStage, format: stereo)
        engine.connect(pitchStage, to: engine.mainMixerNode, format: stereo)
    }

    public func play(countIn: Bool) throws {
        guard file != nil else { throw PlaybackError.noFileLoaded }
        if isPlaying { return }
        if segmentStart >= totalFrames { segmentStart = 0 }
        try startEngineIfNeeded()

        let musicStart = Double(segmentStart) / sampleRate
        // A muted click (route unavailable) must not leave a silent count-in gap.
        let plan = outputPlan.clickEnabled
            ? ClickScheduler.events(plan: clickPlan, musicStart: musicStart, duration: duration, withCountIn: countIn)
            : (events: [], countInDuration: 0)
        schedule(from: segmentStart)

        if plan.events.isEmpty && nodes.count == 1 {
            // Full mix, no clicks: start immediately for the lowest possible cue latency.
            musicStartHost = 0
            nodes[0].play()
        } else if plan.events.isEmpty {
            // Stems, no clicks: one shared host timestamp keeps every stem sample-aligned.
            musicStartHost = 0
            let start = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: Self.syncLead))
            for player in nodes { player.play(at: start) }
        } else {
            let clickStartHost = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: Self.syncLead)
            musicStartHost = clickStartHost + AVAudioTime.hostTime(forSeconds: plan.countInDuration)
            let start = AVAudioTime(hostTime: musicStartHost)
            for player in nodes { player.play(at: start) }
            startClicks(plan.events, atHost: clickStartHost)
        }
        isPlaying = true
    }

    public func pause() {
        guard isPlaying else { return }
        let frame = currentFrame
        stopNodes()
        segmentStart = frame
    }

    public func stop() {
        stopNodes()
        segmentStart = 0
    }

    public func seek(to time: TimeInterval, play shouldPlay: Bool, countIn: Bool) throws {
        guard file != nil else { throw PlaybackError.noFileLoaded }
        stopNodes()
        let frame = AVAudioFramePosition((time * sampleRate).rounded())
        segmentStart = min(max(0, frame), totalFrames)
        if shouldPlay { try play(countIn: countIn) }
    }

    // MARK: - Internals

    private func startEngineIfNeeded() throws {
        do {
            if !engine.isRunning { try engine.start() }
            if !clickEngine.isRunning { try clickEngine.start() }
        } catch {
            throw PlaybackError.engineStart(error)
        }
    }

    public func reapplyOutput() { applyOutputConfig() }

    /// Picks the device, reads its channel count, and channel-maps music + click.
    private func applyOutputConfig() {
        lastOutputApply = Date()
        let wasPlaying = isPlaying
        let frame = currentFrame
        stopNodes()
        segmentStart = frame
        engine.stop()
        clickEngine.stop()

        #if os(macOS)
        let device = outputConfig.deviceUID.flatMap(AudioOutputInfo.device(uid:)) ?? AudioOutputInfo.defaultOutputDevice()
        if let device {
            try? engine.outputNode.auAudioUnit.setDeviceID(device.id)
            try? clickEngine.outputNode.auAudioUnit.setDeviceID(device.id)
        }
        outputDeviceName = device?.name ?? "SYSTEM OUTPUT"
        #else
        let session = AVAudioSession.sharedInstance()
        try? session.setPreferredOutputNumberOfChannels(session.maximumOutputNumberOfChannels)
        outputDeviceName = session.currentRoute.outputs.first?.portName ?? "SYSTEM OUTPUT"
        #endif

        let hardware = engine.outputNode.outputFormat(forBus: 0)
        let plan = OutputRouter.plan(route: outputConfig.clickRoute, deviceChannels: Int(hardware.channelCount))
        outputPlan = plan
        let rate = hardware.sampleRate > 0 ? hardware.sampleRate : 48_000

        wire(engine, channels: plan.musicChannels, map: plan.musicMap, rate: rate)
        wire(clickEngine, channels: plan.clickChannels, map: plan.clickMap, rate: rate)
        clickEngine.mainMixerNode.outputVolume = plan.clickEnabled ? 1 : 0
        engine.prepare()
        clickEngine.prepare()
        if wasPlaying { onInterrupted?() }
    }

    /// What the hardware actually reports after routing — read back, not what we asked for.
    public struct WiringDiagnostics: Sendable, CustomStringConvertible {
        public var deviceName: String
        public var hardwareChannels: Int
        public var sampleRate: Double
        public var musicClientChannels: Int
        public var clickClientChannels: Int
        public var musicMap: [Int]?
        public var clickMap: [Int]?
        public var sameDevice: Bool

        public var description: String {
            """
            device          : \(deviceName) — \(hardwareChannels) outs @ \(Int(sampleRate)) Hz
            music engine    : \(musicClientChannels) ch → map \(musicMap.map { "\($0)" } ?? "nil")
            click engine    : \(clickClientChannels) ch → map \(clickMap.map { "\($0)" } ?? "nil")
            same device     : \(sameDevice)
            """
        }
    }

    public var wiringDiagnostics: WiringDiagnostics {
        let hardware = engine.outputNode.outputFormat(forBus: 0)
        #if os(macOS)
        let same = engine.outputNode.auAudioUnit.deviceID == clickEngine.outputNode.auAudioUnit.deviceID
        #else
        let same = true
        #endif
        return WiringDiagnostics(
            deviceName: outputDeviceName,
            hardwareChannels: Int(hardware.channelCount),
            sampleRate: hardware.sampleRate,
            musicClientChannels: Int(engine.outputNode.inputFormat(forBus: 0).channelCount),
            clickClientChannels: Int(clickEngine.outputNode.inputFormat(forBus: 0).channelCount),
            musicMap: engine.outputNode.auAudioUnit.channelMap?.map(\.intValue),
            clickMap: clickEngine.outputNode.auAudioUnit.channelMap?.map(\.intValue),
            sameDevice: same)
    }

    private func wire(_ target: AVAudioEngine, channels: Int, map: [Int], rate: Double) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate,
                                         channels: AVAudioChannelCount(max(1, channels))) else { return }
        target.disconnectNodeOutput(target.mainMixerNode)
        target.connect(target.mainMixerNode, to: target.outputNode, format: format)
        // One entry per device channel → which engine channel feeds it (-1 = silent).
        target.outputNode.auAudioUnit.channelMap = map.map { NSNumber(value: $0) }
    }

    /// Schedules every track from the same song time. Only the reference (longest) track
    /// reports completion, so the song ends once — after its last sample.
    private func schedule(from frame: AVAudioFramePosition) {
        guard file != nil else { return }
        generation += 1
        let token = generation
        let time = Double(frame) / sampleRate
        for (index, (player, trackFile)) in zip(nodes, files).enumerated() {
            let rate = trackFile.processingFormat.sampleRate
            let start = min(trackFile.length, AVAudioFramePosition((time * rate).rounded()))
            let remaining = AVAudioFrameCount(max(0, trackFile.length - start))
            guard remaining > 0 else { continue }
            if index == reference {
                player.scheduleSegment(trackFile, startingFrame: start, frameCount: remaining, at: nil,
                                       completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    Task { @MainActor in self?.segmentCompleted(token: token) }
                }
            } else {
                player.scheduleSegment(trackFile, startingFrame: start, frameCount: remaining, at: nil)
            }
        }
    }

    /// Mute = volume 0 on that track's node (it keeps playing, so it stays in sync and
    /// un-mutes instantly). While playing, volume moves over ~30 ms to avoid a click.
    private func applyMutes(fade: Bool) {
        for (index, player) in nodes.enumerated() {
            let target: Float = trackMutes.indices.contains(index) && trackMutes[index] ? 0 : 1
            rampTasks[index]?.cancel()
            rampTasks[index] = nil
            guard fade, player.volume != target else {
                player.volume = target
                continue
            }
            let from = player.volume
            rampTasks[index] = Task { @MainActor [weak player] in
                let steps = 8
                for step in 1...steps {
                    try? await Task.sleep(for: .milliseconds(4))
                    guard !Task.isCancelled, let player else { return }
                    player.volume = from + (target - from) * Float(step) / Float(steps)
                }
            }
        }
    }

    /// Schedules click buffers on the click node's own timeline, starting at `host`.
    private func startClicks(_ events: [ClickEvent], atHost host: UInt64) {
        clickNode.stop()
        guard !events.isEmpty else { return }
        let rate = clickFormat.sampleRate
        for event in events {
            let when = AVAudioTime(sampleTime: AVAudioFramePosition((event.time * rate).rounded()), atRate: rate)
            clickNode.scheduleBuffer(event.accent ? accentClick : beatClick, at: when, options: [], completionHandler: nil)
        }
        clickNode.play(at: AVAudioTime(hostTime: host))
    }

    /// Metronome toggled mid-song: re-plan the clicks from a moment slightly ahead.
    private func rescheduleClicksFromNow() {
        let host = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: Self.syncLead)
        let musicAtHost = currentTime + Self.syncLead
        let plan = ClickScheduler.events(plan: clickPlan, musicStart: musicAtHost,
                                         duration: duration, withCountIn: false)
        if plan.events.isEmpty { clickNode.stop() } else { startClicks(plan.events, atHost: host) }
    }

    private func segmentCompleted(token: Int) {
        // Only the most recent schedule may end the song; stop()/seek() bump the generation.
        guard token == generation, isPlaying else { return }
        stopNodes()
        segmentStart = totalFrames
        onFinished?()
    }

    private func stopNodes() {
        generation += 1
        for player in nodes { player.stop() }
        clickNode.stop()
        musicStartHost = 0
        isPlaying = false
    }

    private func handleConfigurationChange() {
        // Device plugged/unplugged or its format changed: both engines have stopped.
        // Hold position, re-read the hardware and re-apply routing (muting an unavailable
        // isolated click rather than leaking it to the PA). Re-applying can itself post a
        // change notification, so ignore echoes for a moment.
        let wasPlaying = isPlaying
        guard Date().timeIntervalSince(lastOutputApply) > 1 || wasPlaying else { return }
        if let file { connectSongBus(format: file.processingFormat) }
        for ((player, stage), trackFile) in zip(zip(nodes, gainStages), files) {
            engine.disconnectNodeOutput(player)
            engine.disconnectNodeOutput(stage)
            connect(player, through: stage, format: trackFile.processingFormat)
        }
        applyOutputConfig()
    }
}
