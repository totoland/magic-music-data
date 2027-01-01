import AVFoundation
import Foundation
import Testing
@testable import NeonCueKit

// MARK: - Fakes & fixtures

@MainActor
final class FakeEngine: PlaybackEngine {
    var duration: TimeInterval = 200
    var currentTime: TimeInterval = 0
    var isPlaying = false
    var onFinished: (() -> Void)?
    var onInterrupted: (() -> Void)?
    var clickPlan = ClickPlan()
    var countInRemaining: TimeInterval = 0
    var deviceChannels = 2
    var outputConfig = OutputConfig() { didSet { applied += 1 } }
    var outputPlan: OutputPlan { OutputRouter.plan(route: outputConfig.clickRoute, deviceChannels: deviceChannels) }
    var outputDeviceName = "Fake Interface"
    var applied = 0
    func reapplyOutput() { applied += 1 }
    var loaded: [URL] = []
    var countIns: [Bool] = []

    var loadedBatches: [[URL]] = []
    var trackMutes: [Bool] = []
    var trackGains: [Double] = []
    var transpose = 0
    /// URLs that fail to load (simulates a missing stem file).
    var failing: Set<URL> = []

    func load(urls: [URL]) throws {
        if !failing.isDisjoint(with: urls) { throw PlaybackError.noFileLoaded }
        loaded.append(contentsOf: urls)
        loadedBatches.append(urls)
        trackMutes = Array(repeating: false, count: urls.count)
        trackGains = Array(repeating: 0, count: urls.count)
        currentTime = 0
        isPlaying = false
    }
    func unload() { isPlaying = false }
    func play(countIn: Bool) throws { isPlaying = true; countIns.append(countIn) }
    func pause() { isPlaying = false }
    func stop() { isPlaying = false; currentTime = 0 }
    func seek(to time: TimeInterval, play: Bool, countIn: Bool) throws {
        currentTime = time
        isPlaying = play
        if play { countIns.append(countIn) }
    }
    func finish() { isPlaying = false; onFinished?() }
}

func tempRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "neoncue-tests-\(UUID().uuidString)")
}

/// Writes a short stereo sine WAV: quiet first half, loud second half.
func makeWAV(seconds: Double = 2, at url: URL) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
    let file = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
        AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
    ])
    let frames = AVAudioFrameCount(seconds * 44_100)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for i in 0..<Int(frames) {
        let amplitude: Float = i < Int(frames) / 2 ? 0.1 : 0.8
        let v = amplitude * sin(Float(i) * 2 * .pi * 440 / 44_100)
        buffer.floatChannelData![0][i] = v
        buffer.floatChannelData![1][i] = v
    }
    try file.write(from: buffer)
}

func song(_ title: String, cues: [(String, Double)] = [("INTRO", 0), ("VERSE", 18), ("CHORUS", 52)]) -> Song {
    Song(title: title, fileName: "\(title).wav", duration: 200, cues: cues.map { Cue(name: $0.0, time: $0.1) })
}

@MainActor
func makeController(songs: [Song]) throws -> (ShowController, FakeEngine) {
    let store = LibraryStore(root: tempRoot())
    try store.save(LibraryDocument(setlistName: "Test", songs: songs))
    let engine = FakeEngine()
    return (ShowController(engine: engine, store: store), engine)
}

// MARK: - CueRules

@Suite struct CueRulesTests {
    let cues = [Cue(name: "A", time: 0), Cue(name: "B", time: 10), Cue(name: "C", time: 20)]

    @Test func activeIndexTracksSections() {
        #expect(CueRules.activeIndex(in: cues, at: 0) == 0)
        #expect(CueRules.activeIndex(in: cues, at: 9.99) == 0)
        #expect(CueRules.activeIndex(in: cues, at: 10) == 1)
        #expect(CueRules.activeIndex(in: cues, at: 500) == 2)
        #expect(CueRules.activeIndex(in: [Cue(name: "late", time: 5)], at: 1) == nil)
    }

    @Test func addingKeepsOrderAndNamesDefaults() throws {
        let result = try CueRules.adding(to: cues, at: 15, duration: 30)
        #expect(result.cues.map(\.time) == [0, 10, 15, 20])
        #expect(result.added.name == "CUE 3")   // named after its pad, not the cue count
    }

    @Test func autoNamesFollowPadOrderAndTypedNamesStay() throws {
        var list = [Cue(name: "INTRO", time: 0), Cue(name: "CUE 2", time: 20)]
        list = try CueRules.adding(to: list, at: 10, duration: 60).cues   // lands on pad 2
        #expect(list.map(\.name) == ["INTRO", "CUE 2", "CUE 3"])
        list = try CueRules.adding(to: list, at: 5, duration: 60).cues
        #expect(list.map(\.name) == ["INTRO", "CUE 2", "CUE 3", "CUE 4"])
        #expect(list.map(\.time) == [0, 5, 10, 20])

        // An old library where pad 1 read "CUE 4".
        let old = [Cue(name: "CUE 4", time: 3), Cue(name: "CUE 2", time: 34), Cue(name: "CUE 3", time: 55)]
        #expect(CueRules.renumberingAutoNames(old).map(\.name) == ["CUE 1", "CUE 2", "CUE 3"])
        // Only the exact auto pattern is renamed.
        let typed = [Cue(name: "CUE IN", time: 0), Cue(name: "CUE 2 ALT", time: 1), Cue(name: "cue 9", time: 2)]
        #expect(CueRules.renumberingAutoNames(typed).map(\.name) == ["CUE IN", "CUE 2 ALT", "cue 9"])
    }

    @Test func addingRejectsNearbyFullAndOutOfRange() {
        #expect(throws: CueRules.AddError.tooClose(existing: "B")) {
            try CueRules.adding(to: cues, at: 10.1, duration: 30)
        }
        #expect(throws: CueRules.AddError.outOfRange) {
            try CueRules.adding(to: cues, at: 31, duration: 30)
        }
        let full = (0..<CueRules.maxCues).map { Cue(name: "\($0)", time: Double($0)) }
        #expect(throws: CueRules.AddError.limitReached) {
            try CueRules.adding(to: full, at: 50, duration: 100)
        }
    }

    @Test func timeFormatting() {
        #expect(TimeFormat.minutesSeconds(224) == "03:44")
        #expect(TimeFormat.withTenths(52.37) == "00:52.3")
        #expect(TimeFormat.minutesSeconds(-3) == "00:00")
        #expect(TimeFormat.minutesSeconds(.nan) == "00:00")
    }
}

// MARK: - ShowController

@MainActor
@Suite struct ShowControllerTests {
    @Test func cueJumpSeeksAndPlays() throws {
        let (show, engine) = try makeController(songs: [song("One")])
        show.triggerCue(at: 2)
        #expect(engine.isPlaying)
        #expect(engine.currentTime == 52)
        #expect(show.isPlaying)
        #expect(show.activeCueIndex == 2)
        #expect(show.status == "CHORUS / JUMP + PLAY")
    }

    @Test func outOfRangeCueIsIgnored() throws {
        let (show, engine) = try makeController(songs: [song("One")])
        show.triggerCue(at: 8)
        #expect(!engine.isPlaying)
    }

    @Test func stageLockBlocksSeekAndEditButNotCues() throws {
        let (show, engine) = try makeController(songs: [song("One")])
        #expect(show.isLocked)
        #expect(show.seek(to: 100) == false)
        #expect(engine.currentTime == 0)
        show.addCueAtPlayhead()
        #expect(show.currentSong?.cues.count == 3)

        show.triggerCue(at: 1)
        #expect(engine.currentTime == 18)

        show.toggleLock()
        #expect(show.seek(to: 100))
        #expect(engine.currentTime == 100)
        show.addCueAtPlayhead()
        #expect(show.currentSong?.cues.map(\.time) == [0, 18, 52, 100])
    }

    @Test func selectingWhilePlayingArmsInsteadOfCutting() throws {
        let songs = [song("One"), song("Two"), song("Three")]
        let (show, engine) = try makeController(songs: songs)
        show.togglePlay()
        show.select(songID: songs[2].id)

        #expect(show.currentSongID == songs[0].id)
        #expect(show.armedSongID == songs[2].id)
        #expect(show.upNext?.song.id == songs[2].id)
        #expect(show.upNext?.armed == true)
        #expect(engine.isPlaying)

        engine.finish()
        #expect(show.currentSongID == songs[2].id)
        #expect(show.armedSongID == nil)
        #expect(!show.isPlaying)
    }

    @Test func selectingWhileStoppedLoadsImmediately() throws {
        let songs = [song("One"), song("Two")]
        let (show, engine) = try makeController(songs: songs)
        show.select(songID: songs[1].id)
        #expect(show.currentSongID == songs[1].id)
        #expect(engine.loaded.last?.lastPathComponent == "Two.wav")
    }

    @Test func songEndLoadsFollowingSongWithoutPlaying() throws {
        let songs = [song("One"), song("Two")]
        let (show, engine) = try makeController(songs: songs)
        show.togglePlay()
        engine.finish()
        #expect(show.currentSongID == songs[1].id)
        #expect(!show.isPlaying)
        #expect(show.status == "SONG ENDED / TWO READY")

        show.togglePlay()
        engine.finish()
        #expect(show.status == "SET COMPLETE")
    }

    @Test func reorderMatchesSwiftUIMoveSemantics() throws {
        let songs = ["A", "B", "C", "D"].map { song($0) }
        let (show, _) = try makeController(songs: songs)
        show.moveSongs(from: [0], to: 3)               // locked → ignored
        #expect(show.library.songs.map(\.title) == ["A", "B", "C", "D"])
        show.toggleLock()
        show.moveSongs(from: [0], to: 3)
        #expect(show.library.songs.map(\.title) == ["B", "C", "A", "D"])
        show.moveSongs(from: [3], to: 0)
        #expect(show.library.songs.map(\.title) == ["D", "B", "C", "A"])
        show.moveSongs(from: [1, 2], to: 4)
        #expect(show.library.songs.map(\.title) == ["D", "A", "B", "C"])
    }

    @Test func editsPersistAcrossReload() throws {
        let root = tempRoot()
        let store = LibraryStore(root: root)
        let original = song("One")
        try store.save(LibraryDocument(songs: [original]))

        let show = ShowController(engine: FakeEngine(), store: store)
        show.toggleLock()
        let verse = show.currentSong!.cues[1].id
        show.renameCue(id: verse, to: "  Verse 2 ")
        show.updateSong(id: original.id, title: "Night Runner", artist: "Neon District", bpm: 128, key: "F♯m")

        let reloaded = try store.load()
        #expect(reloaded.songs[0].cues[1].name == "Verse 2")
        #expect(reloaded.songs[0].title == "Night Runner")
        #expect(reloaded.songs[0].bpm == 128)
    }
}

// MARK: - Storage & waveform (real audio)

@Suite struct LibraryStoreTests {
    @Test func importCopiesFileReadsMetadataAndCachesPeaks() throws {
        let sourceDir = tempRoot()
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        let source = sourceDir.appending(path: "night_runner-backing.wav")
        try makeWAV(seconds: 2, at: source)

        let store = LibraryStore(root: tempRoot())
        let song = try store.importAudio(from: source)

        #expect(song.title == "Night Runner Backing")
        #expect(abs(song.duration - 2) < 0.01)
        #expect(song.formatDescription == "WAV · STEREO")
        #expect(song.cues.map(\.name) == ["INTRO"])
        #expect(FileManager.default.fileExists(atPath: store.audioURL(for: song).path))

        let peaks = try #require(store.cachedPeaks(for: song))
        #expect(peaks.count == WaveformAnalyzer.defaultBucketCount)
        #expect(peaks.max() == 1)
        // Quiet first half (0.1) vs loud second half (0.8) → ~0.125 ratio.
        let firstHalf = peaks.prefix(peaks.count / 2 - 10).max()!
        #expect(firstHalf < 0.2)

        store.delete(song)
        #expect(!FileManager.default.fileExists(atPath: store.audioURL(for: song).path))
    }

    @Test func peaksRoundTripAndDownsample() {
        let peaks: [Float] = [0.1, 0.5, 0.2, 1.0, 0.3, 0.4]
        #expect(WaveformAnalyzer.decode(WaveformAnalyzer.encode(peaks)) == peaks)
        #expect(WaveformAnalyzer.bars(from: peaks, count: 3) == [0.5, 1.0, 0.4])
    }

    @Test func missingLibraryLoadsEmpty() throws {
        let doc = try LibraryStore(root: tempRoot()).load()
        #expect(doc.songs.isEmpty)
    }
}

// MARK: - Tempo / bar grid

/// Drum-machine-like track: accented kick on downbeats, softer kicks on other beats,
/// hats on off-beats, a sustained bass drone. First downbeat at `downbeat` seconds.
func makeBeatTrack(bpm: Double, seconds: Double, downbeat: Double, beatsPerBar: Int = 4,
                   sampleRate: Double = 22_050, at url: URL) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    let frames = AVAudioFrameCount(seconds * sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    let beat = 60 / bpm
    var noise: UInt32 = 42
    for i in 0..<Int(frames) {
        let t = Double(i) / sampleRate
        var s: Float = Float(sin(2 * .pi * 98 * t)) * 0.05
        let sinceGrid = t - downbeat
        // Pickup before the first downbeat stays on the same grid.
        let beatIndex = Int((sinceGrid / beat).rounded(.down))
        let phase = sinceGrid - Double(beatIndex) * beat
        let isDownbeat = ((beatIndex % beatsPerBar) + beatsPerBar) % beatsPerBar == 0
        let kickGain: Float = isDownbeat ? 1.0 : 0.45
        s += kickGain * Float(sin(2 * .pi * 55 * phase) * exp(-phase * 25))
        noise = noise &* 1_664_525 &+ 1_013_904_223
        let white = Float(Int32(bitPattern: noise)) / Float(Int32.max)
        let off = phase - beat / 2
        if off >= 0 { s += white * Float(exp(-off * 80)) * 0.25 }
        buffer.floatChannelData![0][i] = s * 0.6
        buffer.floatChannelData![1][i] = s * 0.6
    }
    let file = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
    ])
    try file.write(from: buffer)
}

func tempFile(_ name: String) throws -> URL {
    let dir = tempRoot()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appending(path: name)
}

@Suite struct TempoAnalyzerTests {
    @Test(arguments: [(128.0, 0.4), (92.0, 1.1), (140.0, 0.0), (75.0, 0.7)])
    func detectsTempoAndDownbeat(bpm: Double, downbeat: Double) throws {
        let url = try tempFile("beat-\(Int(bpm)).wav")
        try makeBeatTrack(bpm: bpm, seconds: 40, downbeat: downbeat, at: url)

        let estimate = try #require(try TempoAnalyzer.analyze(url: url))
        #expect(abs(estimate.bpm - bpm) < 0.05, "got \(estimate.bpm)")
        let bar = 4 * 60 / bpm
        let expected = downbeat.truncatingRemainder(dividingBy: bar)
        let error = abs(estimate.downbeatOffset - expected)
        #expect(min(error, bar - error) < 0.03, "downbeat \(estimate.downbeatOffset) vs \(expected)")
        #expect(estimate.confidence >= TempoAnalyzer.minimumConfidence)
    }

    @Test func steadyToneHasNoTempo() throws {
        let url = try tempFile("tone.wav")
        try makeWAV(seconds: 6, at: url)
        let estimate = try TempoAnalyzer.analyze(url: url)
        #expect(estimate == nil || estimate!.confidence < TempoAnalyzer.minimumConfidence)
    }

    @Test func barGridPositions() {
        let grid = BarGrid(bpm: 120, downbeatOffset: 0.5, beatsPerBar: 4) // bar = 2 s
        #expect(grid.position(at: 0.5) == (1, 1))
        #expect(grid.position(at: 1.0) == (1, 2))
        #expect(grid.position(at: 2.49) == (1, 4))
        #expect(grid.position(at: 2.5) == (2, 1))
        #expect(grid.position(at: 0.2) == (0, 4))          // pickup bar
        #expect(grid.nearestDownbeat(to: 3.4) == 2.5)
        #expect(grid.nearestDownbeat(to: 3.6) == 4.5)
        #expect(grid.downbeats(upTo: 7) == [0.5, 2.5, 4.5, 6.5])
    }
}

@MainActor
@Suite struct TempoControllerTests {
    @Test func autoBPMFillsGridAndCuesSnapToBars() async throws {
        let store = LibraryStore(root: tempRoot())
        let source = try tempFile("Night Runner.wav")
        try makeBeatTrack(bpm: 120, seconds: 30, downbeat: 0.5, at: source)
        var song = try store.importAudio(from: source)
        #expect(song.bpm == 120)                           // auto on import
        song.bpm = nil; song.downbeatOffset = nil
        try store.save(LibraryDocument(songs: [song]))

        let show = ShowController(engine: FakeEngine(), store: store)
        await show.detectTempo()                           // locked → refused
        #expect(show.currentSong?.bpm == nil)

        show.toggleLock()
        await show.detectTempo()
        #expect(show.currentSong?.bpm == 120)
        #expect(abs((show.currentSong?.downbeatOffset ?? 9) - 0.5) < 0.03)
        #expect(show.status.hasPrefix("120 BPM · 4/4"))

        _ = show.seek(to: 11.3)                            // bar 6 starts at 10.5, bar 7 at 12.5
        show.addCueAtPlayhead()
        let added = try #require(show.currentSong?.cues.last)
        #expect(abs(added.time - 10.5) < 0.04)
        #expect(show.status.hasSuffix("BAR 6"))

        _ = show.seek(to: 4.5)
        show.setDownbeatAtPlayhead()                       // re-anchor: offset folds into first bar
        #expect(abs((show.currentSong?.downbeatOffset ?? 9) - 0.5) < 0.001)
        #expect(show.barPosition?.bar == 3)
    }
}

// MARK: - Metronome / count-in

@Suite struct ClickSchedulerTests {
    @Test func countInIsOneBarAtSongTempo() {
        let plan = ClickPlan(countIn: true, grid: BarGrid(bpm: 120, downbeatOffset: 0.5))
        let result = ClickScheduler.events(plan: plan, musicStart: 10.5, duration: 200, withCountIn: true)
        #expect(result.countInDuration == 2.0)
        #expect(result.events.map(\.time) == [0, 0.5, 1.0, 1.5])
        #expect(result.events.map(\.accent) == [true, false, false, false])
    }

    @Test func countInWithoutGridUses120In4() {
        let plan = ClickPlan(countIn: true)
        let result = ClickScheduler.events(plan: plan, musicStart: 0, duration: 60, withCountIn: true)
        #expect(result.events.count == 4)
        #expect(result.countInDuration == 2.0)
    }

    @Test func metronomeFollowsGridAndAccentsDownbeats() {
        let grid = BarGrid(bpm: 120, downbeatOffset: 0.5)               // beats at 0.5, 1.0, …
        let plan = ClickPlan(metronome: true, grid: grid)
        let result = ClickScheduler.events(plan: plan, musicStart: 10.2, duration: 13, withCountIn: false)
        // Next beat after 10.2 is 10.5 (bar 6 beat 1) → 0.3 s after music start.
        #expect(abs(result.events[0].time - 0.3) < 1e-9)
        #expect(result.events.map(\.accent) == [true, false, false, false, true, false])
        #expect(result.events.count == 6)                               // 10.5 … 13.0, stops at duration
    }

    @Test func countInThenMetronomeLandsOnTheBeat() {
        let grid = BarGrid(bpm: 100, downbeatOffset: 0)                 // beat 0.6 s
        let plan = ClickPlan(metronome: true, countIn: true, grid: grid)
        let result = ClickScheduler.events(plan: plan, musicStart: 12, duration: 13.3, withCountIn: true)
        let times = result.events.map(\.time)
        #expect(abs(result.countInDuration - 2.4) < 1e-9)
        // 4 count-in clicks, then the first song beat exactly at the hand-over.
        #expect(zip(times, [0, 0.6, 1.2, 1.8, 2.4, 3.0]).allSatisfy { abs($0 - $1) < 1e-9 })
        #expect(result.events[4].accent)                                // 12 s = bar 6 beat 1
    }

    @Test func metronomeWithoutGridIsSilent() {
        let plan = ClickPlan(metronome: true)
        #expect(ClickScheduler.events(plan: plan, musicStart: 0, duration: 60, withCountIn: false).events.isEmpty)
    }
}

@MainActor
@Suite struct MetronomeControllerTests {
    @Test func countInOnlyWhenStartingFromSilence() throws {
        let (show, engine) = try makeController(songs: [song("One")])
        show.toggleCountIn()                                            // allowed under Stage Lock
        #expect(show.settings.countIn)
        #expect(engine.clickPlan.countIn)

        show.togglePlay()                                               // from stop → count-in
        show.triggerCue(at: 2)                                          // while playing → no gap
        show.togglePlay()                                               // pause
        show.triggerCue(at: 1)                                          // from pause → count-in
        #expect(engine.countIns == [true, false, true])
        #expect(show.status == "COUNT-IN → VERSE")
    }

    @Test func metronomeSettingPersistsAndCarriesGrid() throws {
        var tempoSong = song("One")
        tempoSong.bpm = 128
        tempoSong.downbeatOffset = 0.2
        let root = tempRoot()
        let store = LibraryStore(root: root)
        try store.save(LibraryDocument(songs: [tempoSong]))
        let engine = FakeEngine()
        let show = ShowController(engine: engine, store: store)

        show.toggleMetronome()
        #expect(engine.clickPlan.metronome)
        #expect(engine.clickPlan.grid == BarGrid(bpm: 128, downbeatOffset: 0.2, beatsPerBar: 4))
        #expect(show.status == "METRONOME ON")
        #expect(try store.load().settings?.metronome == true)

        let reopened = ShowController(engine: FakeEngine(), store: store)
        #expect(reopened.settings.metronome)
    }

    @Test func metronomeWithoutTempoExplainsWhy() throws {
        let (show, _) = try makeController(songs: [song("One")])
        show.toggleMetronome()
        #expect(show.status == "METRONOME ON / NEEDS BPM — USE AUTO BPM")
    }
}

// MARK: - Real engine smoke test

@MainActor
@Suite struct AudioEnginePlayerTests {
    @Test func loadSeekAndPauseHoldPosition() throws {
        let dir = tempRoot()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "tone.wav")
        try makeWAV(seconds: 3, at: url)

        let player = AudioEnginePlayer()
        try player.load(url: url)
        #expect(abs(player.duration - 3) < 0.01)

        // Seek without playing: position is exact and does not need an output device.
        try player.seek(to: 1.5, play: false)
        #expect(abs(player.currentTime - 1.5) < 0.001)
        #expect(!player.isPlaying)

        player.stop()
        #expect(player.currentTime == 0)
    }

    /// Real engine, silent file, muted clicks: music must hold at the cue for exactly one
    /// count-in bar, then roll. Skips when the machine has no usable audio output.
    @Test func countInHoldsMusicThenStartsOnTheBeat() async throws {
        let url = try tempFile("silence.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let silent = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100 * 6)!
        silent.frameLength = silent.frameCapacity          // zero-filled
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: silent)

        let player = AudioEnginePlayer()
        try player.load(url: url)
        // 240 BPM fallback → 4 beats = 1.0 s count-in.
        player.clickPlan = ClickPlan(countIn: true, volume: 0, fallbackBPM: 240)
        try player.seek(to: 2.0, play: false)
        let started = Date()
        do { try player.play(countIn: true) } catch PlaybackError.engineStart { return }
        let lead = 1.0 + 0.03                              // count-in + sync lead

        #expect(player.countInRemaining > 0.9 && player.countInRemaining <= 1.05)
        // Other suites run in parallel and can stall the main actor, so compare against
        // measured wall-clock time rather than assuming the sleep length.
        try await Task.sleep(for: .milliseconds(400))
        let mid = Date().timeIntervalSince(started)
        if mid < lead - 0.1 {
            #expect(player.currentTime == 2.0, "music must not move during the count-in")
            #expect(abs(player.countInRemaining - (lead - mid)) < 0.08)
        }

        while Date().timeIntervalSince(started) < lead + 0.5 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(player.countInRemaining == 0)
        let rolled = player.currentTime - 2.0
        let expected = elapsed - lead
        // Render-ahead/lastRenderTime granularity: allow ±150 ms.
        #expect(abs(rolled - expected) < 0.15, "rolled \(rolled)s, expected \(expected)s")
        player.stop()
    }
}

// MARK: - Output routing

@Suite struct OutputRouterTests {
    @Test func withMusicSharesOutputsOneTwo() {
        let plan = OutputRouter.plan(route: .withMusic, deviceChannels: 4)
        #expect(plan.musicMap == [0, 1, -1, -1])
        #expect(plan.clickMap == [0, 1, -1, -1])
        #expect(plan.clickEnabled)
        #expect(plan.summary == "MUSIC + CLICK 1–2")
    }

    @Test func splitPutsMonoMusicLeftAndClickRight() {
        let plan = OutputRouter.plan(route: .splitLeftRight, deviceChannels: 2)
        #expect(plan.musicChannels == 1)
        #expect(plan.musicMap == [0, -1])
        #expect(plan.clickChannels == 1)
        #expect(plan.clickMap == [-1, 0])
        #expect(plan.clickEnabled)
    }

    @Test func pairRoutesClickToItsOwnOutputs() {
        let plan = OutputRouter.plan(route: .pair(firstChannel: 5), deviceChannels: 8)
        #expect(plan.musicMap == [0, 1, -1, -1, -1, -1, -1, -1])
        #expect(plan.clickMap == [-1, -1, -1, -1, 0, 1, -1, -1])
        #expect(plan.summary == "MUSIC 1–2 · CLICK 5–6")
        #expect(plan.warning == nil)
    }

    @Test func unavailableIsolatedRouteMutesInsteadOfLeakingToPA() {
        // Interface unplugged → back on 2-channel built-in output.
        let plan = OutputRouter.plan(route: .pair(firstChannel: 3), deviceChannels: 2)
        #expect(!plan.clickEnabled)
        #expect(plan.clickMap.allSatisfy { $0 == -1 })
        #expect(plan.warning?.contains("CLICK MUTED") == true)

        let mono = OutputRouter.plan(route: .splitLeftRight, deviceChannels: 1)
        #expect(!mono.clickEnabled)
    }

    @Test func offeredRoutesMatchDeviceChannels() {
        #expect(OutputRouter.availableRoutes(deviceChannels: 2) == [.withMusic, .splitLeftRight])
        #expect(OutputRouter.availableRoutes(deviceChannels: 6) ==
                [.withMusic, .splitLeftRight, .pair(firstChannel: 3), .pair(firstChannel: 5)])
    }

    @Test func routeSurvivesJSONRoundTrip() throws {
        let settings = ShowSettings(clickRoute: .pair(firstChannel: 3), outputDeviceUID: "Scarlett-UID")
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(ShowSettings.self, from: data) == settings)
        // Libraries saved before routing existed still decode.
        let legacy = #"{"metronome":true,"countIn":false,"clickVolume":0.8}"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode(ShowSettings.self, from: legacy).clickRoute == nil)
    }
}

@MainActor
@Suite struct OutputRoutingControllerTests {
    @Test func routeAppliesPersistsAndIsBlockedWhilePlaying() throws {
        let root = tempRoot()
        let store = LibraryStore(root: root)
        try store.save(LibraryDocument(songs: [song("One")]))
        let engine = FakeEngine()
        engine.deviceChannels = 4
        let show = ShowController(engine: engine, store: store)

        show.setClickRoute(.pair(firstChannel: 3))
        #expect(engine.outputConfig.clickRoute == .pair(firstChannel: 3))
        #expect(show.outputPlan.summary == "MUSIC 1–2 · CLICK 3–4")
        #expect(try store.load().settings?.clickRoute == .pair(firstChannel: 3))

        show.togglePlay()
        show.setClickRoute(.withMusic)                                  // refused mid-song
        #expect(engine.outputConfig.clickRoute == .pair(firstChannel: 3))
        #expect(show.status == "STOP PLAYBACK TO CHANGE OUTPUTS")

        // Reopen: routing restored from the library.
        let reopened = FakeEngine()
        reopened.deviceChannels = 4
        _ = ShowController(engine: reopened, store: store)
        #expect(reopened.outputConfig.clickRoute == .pair(firstChannel: 3))
    }

    @Test func warnsWhenClickWouldReachThePA() throws {
        let (show, engine) = try makeController(songs: [song("One")])
        #expect(!show.clickSharesMusicOutputs)                          // click off → fine
        show.toggleCountIn()
        #expect(show.clickSharesMusicOutputs)                           // count-in on main outs
        engine.deviceChannels = 2
        show.setClickRoute(.splitLeftRight)
        #expect(!show.clickSharesMusicOutputs)
    }

    @Test func unpluggedInterfaceSurfacesMuteWarning() throws {
        let (show, engine) = try makeController(songs: [song("One")])
        engine.deviceChannels = 4
        show.setClickRoute(.pair(firstChannel: 3))
        engine.deviceChannels = 2                                       // interface gone
        show.outputsChanged()
        #expect(!show.outputPlan.clickEnabled)
        #expect(show.status.contains("CLICK MUTED"))
    }
}

@MainActor
@Suite struct OutputEngineSmokeTests {
    /// Real device: split routing must wire both engines and still play (silent file, muted click).
    @Test func splitRoutingPlaysOnRealHardware() async throws {
        let url = try tempFile("silence.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let silent = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100 * 3)!
        silent.frameLength = silent.frameCapacity
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: silent)

        let player = AudioEnginePlayer()
        player.outputConfig = OutputConfig(clickRoute: .splitLeftRight)
        guard player.outputPlan.deviceChannels >= 2 else { return }    // no stereo output here
        #expect(player.outputPlan.musicMap.prefix(2) == [0, -1])
        #expect(player.outputPlan.clickMap.prefix(2) == [-1, 0])

        try player.load(url: url)
        player.clickPlan = ClickPlan(metronome: false, countIn: true, volume: 0, fallbackBPM: 480)
        do { try player.play(countIn: true) } catch PlaybackError.engineStart { return }
        let started = Date()
        while Date().timeIntervalSince(started) < 1.2 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.isPlaying)
        #expect(player.currentTime > 0.3, "music should roll after the 0.5 s count-in")
        player.stop()
    }
}

// MARK: - Waveform zoom

@Suite struct TimelineViewportTests {
    @Test func startsFittedAndMapsWholeSong() {
        let v = TimelineViewport(duration: 200)
        #expect(!v.isZoomed && v.zoom == 1)
        #expect(v.x(for: 100, width: 1000) == 500)
        #expect(v.time(at: 250, width: 1000) == 50)
        #expect(v.time(at: -20, width: 1000) == 0)          // clamped to the window
        #expect(v.snapTolerance(width: 1000) == nil)          // fit view: always snap to the bar
    }

    @Test func zoomKeepsAnchorUnderThePointer() {
        var v = TimelineViewport(duration: 200)
        v.zoom(by: 4, anchor: 50)                             // 50 s sat at x = 25 %
        #expect(v.length == 50)
        #expect(abs(v.x(for: 50, width: 1000) - 250) < 1e-9)
        #expect(v.isZoomed && v.zoom == 4)
        v.zoom(by: 1 / 4, anchor: 50)
        #expect(!v.isZoomed)
    }

    @Test func zoomIsClampedToMinimumWindowAndSong() {
        var v = TimelineViewport(duration: 200)
        v.zoom(by: 1_000, anchor: 199)
        #expect(v.length == TimelineViewport.minimumLength)
        #expect(!v.canZoomIn)
        #expect(v.end <= 200 && v.contains(199))
        v.zoom(by: 0.0001, anchor: 0)
        #expect(v.start == 0 && v.length == 200)

        var short = TimelineViewport(duration: 2)             // shorter than the minimum window
        short.zoom(by: 8, anchor: 1)
        #expect(!short.isZoomed && !short.canZoomIn)
    }

    @Test func anchorOutsideWindowZoomsAroundCenter() {
        var v = TimelineViewport(duration: 200)
        v.zoom(by: 4, anchor: 0)                              // window 0…50
        v.zoom(by: 2, anchor: 150)                            // not visible → around 25
        #expect(v.start == 12.5 && v.length == 25)
    }

    @Test func panAndCenterStayInsideTheSong() {
        var v = TimelineViewport(duration: 200)
        v.zoom(by: 10, anchor: 0)                             // 20 s window
        v.pan(by: -5)
        #expect(v.start == 0)
        v.pan(by: 500)
        #expect(v.start == 180 && v.end == 200)
        v.center(on: 100)
        #expect(v.start == 90)
        v.fit()
        #expect(v == TimelineViewport(duration: 200))
    }

    @Test func followPagesWhilePlayingAndOnJumps() {
        var v = TimelineViewport(duration: 200)
        v.zoom(by: 10, anchor: 0)                             // 0…20
        var moved = v.follow(from: 10, to: 10.02)
        #expect(!moved)                                       // inside: nothing
        moved = v.follow(from: 18.39, to: 18.41)
        #expect(moved)                                        // crossed the 92 % edge → page
        #expect(abs(v.start - (18.41 - 20 * 0.08)) < 1e-9)
        moved = v.follow(from: v.start + 5, to: 150)
        #expect(moved)                                        // cue jump out of view
        #expect(v.contains(150))
        v.setStart(0)                                         // user scrolled away while playing
        moved = v.follow(from: 150, to: 150.02)
        #expect(!moved)                                       // …leave it alone
        moved = v.follow(from: 150.02, to: 0)
        #expect(!moved)                                       // stop → 0 is already visible
        #expect(v.start == 0)

        var fitted = TimelineViewport(duration: 200)
        moved = fitted.follow(from: 0, to: 150)
        #expect(!moved)                                       // never moves when not zoomed
    }

    @Test func snapToleranceShrinksWithZoom() throws {
        var v = TimelineViewport(duration: 200)
        v.zoom(by: 10, anchor: 0)                             // 20 s over 1000 pt = 0.02 s/pt
        let tolerance = try #require(v.snapTolerance(width: 1000))
        #expect(abs(tolerance - TimelineViewport.snapDistance * 0.02) < 1e-9)
    }
}

@Suite struct ZoomPeaksTests {
    @Test func bucketCountFollowsDuration() {
        #expect(WaveformAnalyzer.bucketCount(forDuration: 2) == WaveformAnalyzer.defaultBucketCount)
        #expect(WaveformAnalyzer.bucketCount(forDuration: 240) == 24_000)
        #expect(WaveformAnalyzer.bucketCount(forDuration: 99_999) == WaveformAnalyzer.maximumBucketCount)
        #expect(WaveformAnalyzer.bucketCount(forDuration: .nan) == WaveformAnalyzer.defaultBucketCount)
    }

    @Test func barsForVisibleWindow() {
        let peaks: [Float] = (0..<100).map { Float($0) / 99 }
        let left = WaveformAnalyzer.bars(from: peaks, count: 5, start: 0, end: 0.1)
        #expect(left.count == 5 && left.last! <= Float(10) / 99 + 1e-6)
        let right = WaveformAnalyzer.bars(from: peaks, count: 4, start: 0.9, end: 1)
        #expect(right.last == 1)
        // Zoomed past the resolution: bars repeat buckets instead of going empty.
        let deep = WaveformAnalyzer.bars(from: peaks, count: 50, start: 0.5, end: 0.52)
        #expect(deep.count == 50 && deep.allSatisfy { $0 >= 0.49 && $0 <= 0.53 })
    }

    @Test func longImportUsesTimeBasedResolutionAndReplacesLegacyCache() throws {
        let store = LibraryStore(root: tempRoot())
        let source = try tempFile("Long Song.wav")
        try makeWAV(seconds: 30, at: source)
        let song = try store.importAudio(from: source)
        #expect(store.cachedPeaks(for: song)?.count == 3_000)

        // A pre-zoom cache (fixed 1200 buckets, old file name) is ignored and rebuilt.
        let legacy = store.peaksDirectory.appending(path: "\(song.id.uuidString).peaks")
        try WaveformAnalyzer.encode([Float](repeating: 0.5, count: 1_200)).write(to: legacy)
        try FileManager.default.removeItem(at: store.peaksDirectory.appending(path: "\(song.id.uuidString).v2.peaks"))
        #expect(store.cachedPeaks(for: song) == nil)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
        #expect(try store.peaks(for: song).count == 3_000)
    }
}

@MainActor @Suite struct ZoomSnapControllerTests {
    @Test func zoomedAddCueKeepsPrecisePlayheadButSnapsWhenClose() throws {
        var s = song("Grid", cues: [("INTRO", 0)])
        s.bpm = 120; s.downbeatOffset = 0.5                   // bars every 2 s from 0.5
        let (show, _) = try makeController(songs: [s])
        show.toggleLock()

        _ = show.seek(to: 11.3)
        #expect(show.cueTimeAtPlayhead() == 10.5)             // fit view: always the bar
        #expect(show.cueTimeAtPlayhead(snapWithin: 0.25) == 11.3)
        show.addCueAtPlayhead(snapWithin: 0.25)
        #expect(show.currentSong?.cues.map(\.time) == [0, 11.3])

        _ = show.seek(to: 20.6)                               // 0.1 s after bar 11 (20.5)
        show.addCueAtPlayhead(snapWithin: 0.25)
        #expect(show.currentSong?.cues.last?.time == 20.5)
    }
}

// MARK: - Stems

@Suite struct StemRulesTests {
    @Test(arguments: [
        ("vocals.wav", "VOCALS"), ("drums.wav", "DRUMS"), ("other.wav", "OTHER"),
        ("no_vocals.wav", "NO VOCALS"), ("Night Runner - Lead Vocals.wav", "VOCALS"),
        ("song_gtr_L.aif", "GUITAR"), ("Night Runner - Keys.m4a", "KEYS"),
        ("Night Runner - Theremin.wav", "THEREMIN")
    ])
    func namesFromFileNames(file: String, expected: String) {
        #expect(StemRules.name(fromFileName: file) == expected)
    }

    @Test func canonicalOrderAndUniqueNames() {
        let stems = ["OTHER", "BASS", "GUITAR", "VOCALS", "DRUMS", "GUITAR", "THEREMIN"]
            .map { Stem(name: $0, fileName: "\($0).wav") }
        let named = StemRules.uniquelyNamed(StemRules.sorted(stems)).map(\.name)
        #expect(named == ["VOCALS", "DRUMS", "BASS", "GUITAR", "GUITAR 2", "OTHER", "THEREMIN"])
        #expect(StemRules.keyLabel(at: 0) == "Q" && StemRules.keyLabel(at: 7) == "I")
        #expect(StemRules.keyLabel(at: 8).isEmpty)
    }

    @Test func libraryWithoutStemsStillDecodes() throws {
        let legacy = #"{"version":1,"setlistName":"Old","songs":[{"id":"8D7C2E4C-1F2A-4B7D-9E0F-0A1B2C3D4E5F","title":"A","artist":"","fileName":"a.wav","duration":10,"formatDescription":"","cues":[]}]}"#
        let doc = try JSONDecoder().decode(LibraryDocument.self, from: Data(legacy.utf8))
        #expect(doc.songs[0].stems == nil && !doc.songs[0].hasStems)
    }
}

@MainActor
@Suite struct StemControllerTests {
    /// A 2 s song with no real full-mix file (FakeEngine never opens it) + stem files on disk.
    func setup(stemFiles: [(String, Double)]) throws -> (ShowController, FakeEngine, LibraryStore, [URL]) {
        let root = tempRoot()
        let store = LibraryStore(root: root)
        try store.save(LibraryDocument(songs: [Song(title: "Stemmed", fileName: "mix.wav", duration: 2)]))
        let dir = tempRoot()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let urls = try stemFiles.map { name, seconds in
            let url = dir.appending(path: name)
            try makeWAV(seconds: seconds, at: url)
            return url
        }
        let engine = FakeEngine()
        return (ShowController(engine: engine, store: store), engine, store, urls)
    }

    @Test func attachSortsLoadsAndMutesLiveUnderStageLock() async throws {
        let (show, engine, store, urls) = try setup(stemFiles: [
            ("Night Runner - Bass.wav", 2.5), ("drums.wav", 2), ("vocals.wav", 2)
        ])
        await show.attachStems(urls)                       // locked → refused
        #expect(show.stems.isEmpty)

        show.toggleLock()
        await show.attachStems(urls)
        #expect(show.stems.map(\.name) == ["VOCALS", "DRUMS", "BASS"])
        #expect(engine.loadedBatches.last?.count == 3)
        #expect(show.stems.allSatisfy { FileManager.default.fileExists(atPath: store.audioURL(for: $0).path) })
        #expect(show.status.hasSuffix("MUTE WITH QWE"))

        show.toggleLock()                                  // back on stage: mutes still work
        show.togglePlay()
        show.toggleStem(at: 1)
        #expect(engine.trackMutes == [false, true, false])
        #expect(engine.isPlaying)
        #expect(show.status == "DRUMS MUTED")

        // Saved with the song and restored on the next load.
        let reopened = FakeEngine()
        _ = ShowController(engine: reopened, store: store)
        #expect(reopened.trackMutes == [false, true, false])
        #expect(reopened.loadedBatches.last?.map(\.lastPathComponent) == show.stems.map(\.fileName))
    }

    @Test func wrongLengthRejectsAllAndCleansUp() async throws {
        let (show, _, store, urls) = try setup(stemFiles: [("vocals.wav", 2), ("drums.wav", 9)])
        show.toggleLock()
        await show.attachStems(urls)
        #expect(show.stems.isEmpty)
        #expect(show.status.hasPrefix("STEMS REJECTED"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.audioDirectory.path)
        #expect(leftovers.allSatisfy { !$0.contains("-stem-") })
    }

    @Test func changingStemsRequiresStoppedAndDeleteRemovesFiles() async throws {
        let (show, engine, store, urls) = try setup(stemFiles: [("vocals.wav", 2), ("other.wav", 2)])
        show.toggleLock()
        show.togglePlay()
        await show.attachStems(urls)
        #expect(show.stems.isEmpty && show.status == "STOP PLAYBACK TO CHANGE STEMS")
        show.stop()

        await show.attachStems(urls)
        let files = show.stems.map { store.audioURL(for: $0) }
        #expect(files.count == 2)
        show.deleteStems()
        #expect(show.stems.isEmpty)
        #expect(show.status == "STEMS DELETED / FULL MIX")
        #expect(files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(engine.loadedBatches.last?.map(\.lastPathComponent) == ["mix.wav"])
    }

    /// Regression: FULL MIX used to delete the stems, so going back meant splitting again.
    @Test func fullMixSwitchKeepsStemsMutesAndLevels() async throws {
        let (show, engine, store, urls) = try setup(stemFiles: [("vocals.wav", 2), ("drums.wav", 2)])
        show.toggleLock()
        await show.attachStems(urls)
        show.toggleStem(at: 1)
        show.setStemGain(at: 0, to: 4)
        let files = show.stems.map { store.audioURL(for: $0) }

        show.togglePlay()
        show.setPlaysFullMix(true)                         // not while playing
        #expect(show.currentSong?.usesStems == true)
        #expect(show.status == "STOP PLAYBACK TO SWITCH STEMS / FULL MIX")
        show.stop()

        show.setPlaysFullMix(true)
        #expect(engine.loadedBatches.last?.map(\.lastPathComponent) == ["mix.wav"])
        #expect(engine.trackGains == [0])
        #expect(show.stems.count == 2)                     // kept…
        #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })   // …on disk too
        show.toggleStem(at: 0)                             // no mute on a full-mix song
        #expect(show.stems[0].isMuted == false)

        // Survives a relaunch as "full mix", then switches back with nothing re-split.
        let reopened = FakeEngine()
        let relaunched = ShowController(engine: reopened, store: store)
        #expect(reopened.loadedBatches.last?.map(\.lastPathComponent) == ["mix.wav"])
        relaunched.toggleLock()
        relaunched.setPlaysFullMix(false)
        #expect(reopened.loadedBatches.last?.map(\.lastPathComponent) == relaunched.stems.map(\.fileName))
        #expect(reopened.trackMutes == [false, true])
        #expect(reopened.trackGains == [4, 0])
    }

    @Test func stemLevelsAreLiveClampedAndSaved() async throws {
        let (show, engine, store, urls) = try setup(stemFiles: [("vocals.wav", 2), ("bass.wav", 2)])
        show.toggleLock()
        await show.attachStems(urls)
        show.toggleLock()                                  // Stage Lock + playing: still allowed
        show.togglePlay()

        show.setStemGain(at: 1, to: 2.3, save: false)      // dragging: live, not saved yet
        #expect(engine.trackGains == [0, 2.5])
        #expect(engine.isPlaying)
        #expect(try store.load().songs[0].stems?[1].gainDB == nil)
        show.setStemGain(at: 1, to: 2.3)                   // released
        #expect(try store.load().songs[0].stems?[1].gainDB == 2.5)

        show.setStemGain(at: 0, to: 40)
        #expect(engine.trackGains[0] == StemRules.gainRange.upperBound)
        #expect(show.status == "VOCALS +6 dB")
        show.nudgeStemGain(at: 1, by: -1)
        #expect(engine.trackGains == [6, 1.5])
        show.setStemGain(at: 1, to: -100)
        #expect(engine.trackGains[1] == StemRules.gainRange.lowerBound)
        #expect(show.status == "BASS \u{2212}24 dB")

        show.resetStemGains()
        #expect(engine.trackGains == [0, 0])
        #expect(try store.load().songs[0].stems?.allSatisfy { $0.gainDB == nil } == true)
        #expect(StemRules.gainLabel(-4.5) == "\u{2212}4.5 dB" && StemRules.gainLabel(0) == "0 dB")
    }

    @Test func stemsWithoutLevelsStillDecode() throws {
        let legacy = #"{"version":1,"setlistName":"Old","songs":[{"id":"8D7C2E4C-1F2A-4B7D-9E0F-0A1B2C3D4E5F","title":"A","artist":"","fileName":"a.wav","duration":10,"formatDescription":"","cues":[],"stems":[{"id":"9D7C2E4C-1F2A-4B7D-9E0F-0A1B2C3D4E5F","name":"VOCALS","fileName":"v.wav","isMuted":true}]}]}"#
        let song = try JSONDecoder().decode(LibraryDocument.self, from: Data(legacy.utf8)).songs[0]
        #expect(song.usesStems && song.playsFullMix == nil)
        #expect(song.stems?[0].gain == 0 && song.stems?[0].isMuted == true)
    }

    @Test func missingStemFallsBackToFullMix() async throws {
        let (show, _, store, urls) = try setup(stemFiles: [("vocals.wav", 2), ("drums.wav", 2)])
        show.toggleLock()
        await show.attachStems(urls)
        let stemURLs = show.stems.map { store.audioURL(for: $0) }

        let engine = FakeEngine()
        engine.failing = [stemURLs[1]]
        let reopened = ShowController(engine: engine, store: store)
        #expect(reopened.status == "STEMS MISSING / PLAYING FULL MIX")
        #expect(engine.loadedBatches.last?.map(\.lastPathComponent) == ["mix.wav"])
    }
}

@Suite struct StemEngineTests {
    /// Real engine with three stems of different lengths: the longest one sets the duration,
    /// muting doesn't stop playback, and the song ends exactly once.
    @MainActor
    @Test func stemsPlayTogetherAndEndOnce() async throws {
        var urls: [URL] = []
        for (name, seconds) in [("a.wav", 1.0), ("b.wav", 1.2), ("c.wav", 0.8)] {
            let url = try tempFile(name)
            let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
            let silent = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(44_100 * seconds))!
            silent.frameLength = silent.frameCapacity
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: silent)
            urls.append(url)
        }
        let player = AudioEnginePlayer()
        try player.load(urls: urls)
        #expect(player.trackCount == 3)
        #expect(abs(player.duration - 1.2) < 0.001)
        try player.seek(to: 0.4, play: false)
        #expect(abs(player.currentTime - 0.4) < 0.001)

        var finished = 0
        player.onFinished = { finished += 1 }
        do { try player.play() } catch PlaybackError.engineStart { return }
        try await Task.sleep(for: .milliseconds(250))
        player.trackMutes = [true, false, true]
        player.trackGains = [6, -24, 0]                    // boost/cut live, no glitch in transport
        player.transpose = 2                               // key change live: still plays and ends once
        player.transpose = -3
        #expect(player.isPlaying)
        #expect(player.currentTime > 0.4)

        let started = Date()
        while finished == 0, Date().timeIntervalSince(started) < 4 {
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(finished == 1)
        #expect(!player.isPlaying)

        try player.load(url: urls[0])                      // back to a single full-mix track
        #expect(player.trackCount == 1 && abs(player.duration - 1.0) < 0.001)
    }
}

// MARK: - AI stem separation

/// Returns the input segment as source 0's time branch and silence everywhere else, so source 0
/// must come back as the original mix after chunk padding, blending and de-normalization.
/// (Real STFT/iSTFT accuracy was checked against PyTorch: 84–106 dB SDR per stem, see ADR 0002.)
struct PassThroughNetwork: DemucsNetwork {
    let config: DemucsConfiguration
    func configuration() throws -> DemucsConfiguration { config }
    func predict(mix: [Float], spec: [Float]) throws -> (spec: [Float], wave: [Float]) {
        let sources = config.sources.count
        var wave = [Float](repeating: 0, count: sources * mix.count)
        wave.replaceSubrange(0..<mix.count, with: mix)
        return ([Float](repeating: 0, count: sources * spec.count), wave)
    }
}

func readChannels(_ url: URL) throws -> [[Float]] {
    let file = try AVAudioFile(forReading: url)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    return (0..<Int(buffer.format.channelCount)).map {
        Array(UnsafeBufferPointer(start: buffer.floatChannelData![$0], count: Int(buffer.frameLength)))
    }
}

@Suite struct StemSeparatorTests {
    let small = DemucsConfiguration(sources: ["vocals", "other"], segmentLength: 3000, nfft: 256, hop: 64)

    @Test func spectrogramRoundTripsAndUsesTorchScale() throws {
        let spectrogram = try #require(DemucsSpectrogram(nfft: 256, hop: 64, length: 3000))
        #expect(spectrogram.frames == 47)
        let bin = 8
        let signal = (0..<3000).map { Float(sin(2 * Double.pi * Double(bin * $0) / 256)) }
        var re = [Float](repeating: 0, count: 128 * spectrogram.frames), im = re
        signal.withUnsafeBufferPointer { spectrogram.forward($0, re: &re, im: &im) }
        // torch.stft(normalized=True) of a unit sine at bin k: |X[k]| = Σhann / 2 / sqrt(nfft) = sqrt(256) / 4.
        let t = 20
        let magnitude = hypot(re[bin * spectrogram.frames + t], im[bin * spectrogram.frames + t])
        #expect(abs(magnitude - 4) < 1e-3)

        // _spec keeps frames 2..<2+T and _ispec zero-fills the rest, so (as in Demucs) only the
        // segment interior is a perfect round trip; the edges are covered by chunk overlap.
        var back = [Float](repeating: 0, count: 3000)
        spectrogram.inverse(re: re, im: im, into: &back)
        let interior = 160..<2700
        let error = interior.map { abs(signal[$0] - back[$0]) }.max()!
        #expect(error < 1e-4)
    }

    @Test func transitionWeightsMatchApplyModel() {
        let w = DemucsSeparator.transitionWeights(6)          // th.arange(1, 4) ++ th.arange(3, 0, -1)
        #expect(w == [1, 2, 3, 3, 2, 1].map { Float($0) / 3 })
    }

    @Test func chunkedSeparationReconstructsTheMixAndFoldsResidual() throws {
        let dir = tempRoot()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = dir.appending(path: "mix.wav")
        try makeWAV(seconds: 0.2, at: input)                  // 8820 samples → 4 segments, short last one
        let mix = try readChannels(input)

        var raw = DemucsSeparator(network: PassThroughNetwork(config: small), foldResidual: false)
        let progress = ProgressLog()
        let urls = try raw.separate(input: input, into: dir.appending(path: "raw")) { progress.append($0) }
        #expect(urls.map(\.lastPathComponent) == ["vocals.wav", "other.wav"])
        #expect(progress.values == [0, 0.25, 0.5, 0.75, 1])
        let vocals = try readChannels(urls[0])
        #expect(vocals[0].count == mix[0].count)
        #expect(zip(vocals[1], mix[1]).map { abs($0 - $1) }.max()! < 1e-4)

        raw.foldResidual = true
        let folded = try raw.separate(input: input, into: dir.appending(path: "folded")) { _ in }
        let parts = try folded.map(readChannels)
        let sum = (0..<mix[0].count).map { parts[0][0][$0] + parts[1][0][$0] }
        #expect(zip(sum, mix[0]).map { abs($0 - $1) }.max()! < 1e-6)
    }

    @Test func cancellationStopsBetweenSegments() async throws {
        let dir = tempRoot()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = dir.appending(path: "mix.wav")
        try makeWAV(seconds: 0.2, at: input)
        let separator = DemucsSeparator(network: PassThroughNetwork(config: small))
        let task = Task.detached { () -> [URL] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try separator.separate(input: input, into: dir.appending(path: "out")) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [Double] = []
    func append(_ value: Double) { lock.withLock { log.append(value) } }
    var values: [Double] { lock.withLock { log } }
}

/// Writes 2 s "vocals" + "other" stems, or (blocking) waits until cancelled.
struct FakeSeparator: StemSeparating {
    var blocks = false
    func separate(input: URL, into directory: URL, progress: @escaping @Sendable (Double) -> Void) throws -> [URL] {
        progress(0.5)
        while blocks {
            try Task.checkCancellation()
            Thread.sleep(forTimeInterval: 0.005)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try ["vocals.wav", "other.wav"].map {
            let url = directory.appending(path: $0)
            try makeWAV(seconds: 2, at: url)
            return url
        }
    }
}

@MainActor
@Suite struct StemSplitControllerTests {
    func setup(_ separator: (any StemSeparating)?) throws -> (ShowController, FakeEngine) {
        let store = LibraryStore(root: tempRoot())
        try store.save(LibraryDocument(songs: [Song(title: "Night Runner", fileName: "mix.wav", duration: 2)]))
        let engine = FakeEngine()
        let show = ShowController(engine: engine, store: store)
        show.stemSeparator = separator
        return (show, engine)
    }

    @Test func splitNeedsEditModeThenAttachesStems() async throws {
        let (show, engine) = try setup(FakeSeparator())
        await show.splitStemsWithAI()
        #expect(show.status == "STAGE LOCK / UNLOCK TO EDIT")
        #expect(show.stems.isEmpty)

        show.toggleLock()
        await show.splitStemsWithAI()
        #expect(show.stems.map(\.name) == ["VOCALS", "OTHER"])
        #expect(engine.loadedBatches.last?.count == 2)
        #expect(show.splitProgress == nil)
        #expect(show.status == "2 STEMS READY / MUTE WITH QW")
    }

    @Test func missingModelIsReported() async throws {
        let (show, _) = try setup(nil)
        show.toggleLock()
        #expect(!show.canSplitStems)
        await show.splitStemsWithAI()
        #expect(show.status == "AI STEM MODEL NOT INSTALLED")
    }

    @Test func playbackIsBlockedWhileSplittingAndCancelLeavesNothing() async throws {
        let (show, engine) = try setup(FakeSeparator(blocks: true))
        show.toggleLock()
        let split = Task { await show.splitStemsWithAI() }
        while show.splitProgress == nil { await Task.yield() }

        show.togglePlay()
        #expect(!engine.isPlaying)
        #expect(show.status == "AI SPLIT RUNNING / CANCEL TO PLAY")

        show.cancelStemSplit()
        await split.value
        #expect(show.status == "AI SPLIT CANCELLED")
        #expect(show.splitProgress == nil)
        #expect(show.stems.isEmpty)
        show.togglePlay()
        #expect(engine.isPlaying)
    }
}

// MARK: - Import from link

@Suite struct AudioLinkTests {
    @Test func youtubeVariantsBecomeOneVideo() throws {
        for text in ["https://www.youtube.com/watch?v=aqz-KE-bpKQ&list=PL123&t=42s",
                     "youtube.com/watch?v=aqz-KE-bpKQ",
                     "  https://youtu.be/aqz-KE-bpKQ?si=abc \n",
                     "https://m.youtube.com/watch?v=aqz-KE-bpKQ",
                     "https://music.youtube.com/watch?v=aqz-KE-bpKQ",
                     "https://www.youtube.com/shorts/aqz-KE-bpKQ",
                     "https://www.youtube.com/live/aqz-KE-bpKQ?feature=share"] {
            #expect(try AudioLink.parse(text) == .youtube(videoID: "aqz-KE-bpKQ"), "\(text)")
        }
        #expect(AudioLink.youtube(videoID: "aqz-KE-bpKQ").downloadURL.absoluteString
                == "https://www.youtube.com/watch?v=aqz-KE-bpKQ")
        #expect(throws: AudioLink.ParseError.youtubeNeedsVideo) { try AudioLink.parse("https://www.youtube.com/playlist?list=PL123") }
        #expect(throws: AudioLink.ParseError.youtubeNeedsVideo) { try AudioLink.parse("https://www.youtube.com/@somechannel") }
    }

    @Test func shareLinksBecomeDirectDownloads() throws {
        let dropbox = try AudioLink.parse("https://www.dropbox.com/scl/fi/abc/Song.wav?rlkey=xyz&dl=0")
        #expect(dropbox == .file(URL(string: "https://www.dropbox.com/scl/fi/abc/Song.wav?rlkey=xyz&dl=1")!, source: .dropbox))

        let expected = URL(string: "https://drive.usercontent.google.com/download?id=1AbC_d-E&export=download&confirm=t")!
        #expect(try AudioLink.parse("https://drive.google.com/file/d/1AbC_d-E/view?usp=sharing") == .file(expected, source: .googleDrive))
        #expect(try AudioLink.parse("https://drive.google.com/open?id=1AbC_d-E") == .file(expected, source: .googleDrive))

        let plain = try AudioLink.parse("https://band.example.com/tracks/night%20runner.mp3")
        #expect(plain.sourceLabel == "LINK")
        #expect(plain.downloadURL.lastPathComponent == "night runner.mp3")
    }

    @Test func rejectsNonLinks() {
        #expect(throws: AudioLink.ParseError.notALink) { try AudioLink.parse("night runner") }
        #expect(throws: AudioLink.ParseError.notALink) { try AudioLink.parse("ftp://example.com/a.wav") }
        #expect(throws: AudioLink.ParseError.notALink) { try AudioLink.parse("") }
    }

    @Test func downloadedFileNamesAreSafeAndPlayable() {
        let url = URL(string: "https://example.com/download")!
        #expect(AudioLinkDownloader.fileName(suggested: "Night Runner.wav", url: url, mime: "audio/wav") == "Night Runner.wav")
        #expect(AudioLinkDownloader.fileName(suggested: nil, url: url, mime: "audio/mpeg") == "Imported audio.mp3")
        #expect(AudioLinkDownloader.fileName(suggested: "a/b:c", url: url, mime: nil) == "a-b-c.m4a")
    }

    #if os(macOS)
    @Test func ytdlpOutputParsing() {
        #expect(YTDLPAudioFetcher.progress(fromLine: "NEONCUE-PROGRESS 250/1000") == .some(0.25))
        #expect(YTDLPAudioFetcher.progress(fromLine: "NEONCUE-PROGRESS 250/NA") == .some(nil))
        #expect(YTDLPAudioFetcher.progress(fromLine: "/tmp/x/Song.m4a") == nil)
        #expect(YTDLPAudioFetcher.errorMessage(fromStderr: "WARNING: x\nERROR: [youtube] aqz-KE-bpKQ: Video unavailable\n")
                == "Video unavailable")
        #expect(YTDLPAudioFetcher.errorMessage(fromStderr: "ERROR: Requested format is not available. Use --list-formats")
                == "no m4a audio stream for this video")
        let args = YTDLPAudioFetcher.arguments(videoID: "aqz-KE-bpKQ", directory: URL(filePath: "/tmp/dl"))
        #expect(args.contains("--no-playlist"))
        #expect(args.last == "https://www.youtube.com/watch?v=aqz-KE-bpKQ")
    }
    #endif
}

/// Serves canned responses to URLSession (registered per session configuration).
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: (status: Int, mime: String, body: Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let stub = Self.responses[request.url!.absoluteString] ?? (404, "text/plain", Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": stub.mime, "Content-Length": "\(stub.body.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized) struct AudioLinkDownloaderTests {
    func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    @Test func downloadsAudioAndRejectsPagesAndErrors() async throws {
        let wav = tempRoot().appendingPathExtension("wav")
        try makeWAV(seconds: 0.5, at: wav)
        StubURLProtocol.responses = [
            "https://example.com/tracks/Night%20Runner.wav": (200, "audio/wav", try Data(contentsOf: wav)),
            "https://example.com/page": (200, "text/html; charset=utf-8", Data("<html></html>".utf8)),
            "https://example.com/gone.wav": (404, "text/plain", Data()),
        ]
        let downloader = AudioLinkDownloader(session: session())
        let dir = tempRoot()
        let progress = ProgressLog()
        let file = try await downloader.download(try AudioLink.parse("https://example.com/tracks/Night%20Runner.wav"), into: dir) {
            if let p = $0 { progress.append(p) }
        }
        #expect(file.lastPathComponent == "Night Runner.wav")
        #expect(progress.values.last == 1)

        await #expect(throws: LinkImportError.webPage) {
            try await downloader.download(try AudioLink.parse("https://example.com/page"), into: dir) { _ in }
        }
        await #expect(throws: LinkImportError.httpStatus(404)) {
            try await downloader.download(try AudioLink.parse("https://example.com/gone.wav"), into: dir) { _ in }
        }
        await #expect(throws: LinkImportError.youtubeUnavailable) {
            try await downloader.download(.youtube(videoID: "aqz-KE-bpKQ"), into: dir) { _ in }
        }
    }
}

/// Writes a 1 s WAV named after the link, or waits until cancelled.
struct FakeLinkDownloader: AudioLinkDownloading {
    var supportsYouTube = true
    var blocks = false
    func download(_ link: AudioLink, into directory: URL,
                  progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        progress(0.5)
        while blocks {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(5))
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: link.isYouTube ? "Glass Hearts (Live).wav" : "Night Runner.wav")
        try makeWAV(seconds: 1, at: url)
        return url
    }
}

@MainActor
@Suite struct LinkImportControllerTests {
    func setup(_ downloader: FakeLinkDownloader) throws -> (ShowController, FakeEngine) {
        let store = LibraryStore(root: tempRoot())
        try store.save(LibraryDocument(songs: [song("Opener")]))
        let engine = FakeEngine()
        let show = ShowController(engine: engine, store: store)
        show.linkDownloader = downloader
        return (show, engine)
    }

    @Test func importsUnderStageLockAndSelectsTheSong() async throws {
        let (show, _) = try setup(FakeLinkDownloader())
        #expect(show.isLocked)
        let ok = await show.importFromLink("https://youtu.be/aqz-KE-bpKQ")
        #expect(ok)
        #expect(show.library.songs.map(\.title) == ["Opener", "Glass Hearts (Live)"])
        #expect(show.currentSong?.title == "Glass Hearts (Live)")
        #expect(show.status == "IMPORTED FROM YOUTUBE / GLASS HEARTS (LIVE)")
        #expect(show.linkImportProgress == nil)
    }

    @Test func importWhilePlayingDoesNotCutTheSong() async throws {
        let (show, engine) = try setup(FakeLinkDownloader())
        show.togglePlay()
        await show.importFromLink("https://example.com/Night%20Runner.wav")
        #expect(engine.isPlaying)
        #expect(show.currentSong?.title == "Opener")
        #expect(show.library.songs.count == 2)
    }

    @Test func reportsUnsupportedAndBadLinks() async throws {
        let (show, _) = try setup(FakeLinkDownloader(supportsYouTube: false))
        #expect(!show.supportsYouTubeImport)
        await show.importFromLink("https://www.youtube.com/watch?v=aqz-KE-bpKQ")
        #expect(show.status == "LINK / VIDEO SITES AREN'T SUPPORTED, USE AN AUDIO FILE")
        await show.importFromLink("https://www.youtube.com/playlist?list=PL1")
        #expect(show.status == "LINK / VIDEO SITES AREN'T SUPPORTED, USE AN AUDIO FILE")
        await show.importFromLink("hello")
        #expect(show.status == "LINK / NOT A WEB LINK")
        #expect(show.library.songs.count == 1)
    }

    @Test func cancelLeavesLibraryUnchanged() async throws {
        let (show, _) = try setup(FakeLinkDownloader(blocks: true))
        let task = Task { await show.importFromLink("https://youtu.be/aqz-KE-bpKQ") }
        while show.linkImportProgress == nil { await Task.yield() }
        show.cancelLinkImport()
        let ok = await task.value
        #expect(!ok)
        #expect(show.status == "DOWNLOAD CANCELLED")
        #expect(show.library.songs.count == 1)
        #expect(show.linkImportProgress == nil)
    }
}

// MARK: - Mix export

/// Stereo sine WAV (float) at `rate`.
func makeSine(at url: URL, amplitude: Float, seconds: Double = 1, rate: Double = 44_100, frequency: Float = 440) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let frames = AVAudioFrameCount(seconds * rate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for i in 0..<Int(frames) {
        let v = amplitude * sin(Float(i) * 2 * .pi * frequency / Float(rate))
        buffer.floatChannelData![0][i] = v
        buffer.floatChannelData![1][i] = v
    }
    try file.write(from: buffer)
}

/// Peak and RMS of a decoded file, skipping the first/last 50 ms (AAC priming and fades).
func levels(of url: URL) throws -> (peak: Float, rms: Float, duration: Double, rate: Double) {
    let file = try AVAudioFile(forReading: url)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    let rate = file.processingFormat.sampleRate
    let skip = Int(0.05 * rate), n = Int(buffer.frameLength)
    var peak: Float = 0, sum: Float = 0, count = 0
    for ch in 0..<Int(buffer.format.channelCount) {
        for i in skip..<max(skip, n - skip) {
            let v = buffer.floatChannelData![ch][i]
            peak = max(peak, abs(v)); sum += v * v; count += 1
        }
    }
    return (peak, (sum / Float(max(count, 1))).squareRoot(), Double(file.length) / rate, rate)
}

@Suite struct MixExportTests {
    let dir = tempRoot()
    func out(_ name: String = "mix") -> URL { dir.appending(path: "\(name).m4a") }

    @Test func mutedStemIsLeftOut() throws {
        let a = dir.appending(path: "a.wav"), b = dir.appending(path: "b.wav")
        try makeSine(at: a, amplitude: 0.5)
        try makeSine(at: b, amplitude: 0.001)
        try MixExport.render([.init(url: a, isMuted: true), .init(url: b)], to: out("muted"))
        #expect(try levels(of: out("muted")).rms < 0.01)

        let result = try MixExport.render([.init(url: a), .init(url: b)], to: out("both"))
        let both = try levels(of: out("both"))
        #expect(abs(both.rms - 0.5 / Float(2).squareRoot()) < 0.03)
        #expect(abs(both.duration - 1) < 0.1)
        #expect(result.reductionDB == 0)
    }

    @Test func gainIsAppliedLikeTheDeck() throws {
        let a = dir.appending(path: "a.wav")
        try makeSine(at: a, amplitude: 0.2)
        try MixExport.render([.init(url: a, gainDB: -6)], to: out())
        #expect(abs(try levels(of: out()).peak - 0.1) < 0.01)
    }

    @Test func boostedSumIsTurnedDownInsteadOfClipping() throws {
        let a = dir.appending(path: "a.wav"), b = dir.appending(path: "b.wav")
        try makeSine(at: a, amplitude: 0.8)
        try makeSine(at: b, amplitude: 0.8)
        let result = try MixExport.render([.init(url: a, gainDB: 6), .init(url: b)], to: out())
        #expect(result.reductionDB > 6)        // 0.8·2 + 0.8 = 2.4 → about 7.6 dB down
        #expect(try levels(of: out()).peak < 1.02)
    }

    @Test func mixedSampleRatesRenderAtTheHighest() throws {
        let a = dir.appending(path: "a.wav"), b = dir.appending(path: "b.wav")
        try makeSine(at: a, amplitude: 0.3, seconds: 2, rate: 48_000)
        try makeSine(at: b, amplitude: 0.3, seconds: 2, rate: 44_100)
        try MixExport.render([.init(url: a), .init(url: b)], to: out())
        let mix = try levels(of: out())
        #expect(mix.rate == 48_000)
        #expect(abs(mix.duration - 2) < 0.1)
    }

    @Test func lowRateFilesAreRaisedToCDRate() throws {
        let a = dir.appending(path: "a.wav")
        try makeSine(at: a, amplitude: 0.3, seconds: 1, rate: 22_050)
        try MixExport.render([.init(url: a)], to: out())
        let mix = try levels(of: out())
        #expect(mix.rate == 44_100)
        #expect(abs(mix.peak - 0.3) < 0.03)
    }

    @Test func nothingAudibleAndMissingFilesFail() throws {
        let a = dir.appending(path: "a.wav")
        try makeSine(at: a, amplitude: 0.3)
        #expect(throws: MixExport.Failure.nothingAudible) {
            try MixExport.render([.init(url: a, isMuted: true)], to: out())
        }
        #expect(throws: MixExport.Failure.unreadable("gone.wav")) {
            try MixExport.render([.init(url: dir.appending(path: "gone.wav"))], to: out())
        }
    }

    @Test func suggestedNameSaysWhatWasLeftOut() {
        var song = Song(title: "Night/Runner", fileName: "mix.wav", duration: 2)
        #expect(MixExport.suggestedName(for: song) == "Night-Runner")
        song.stems = [Stem(name: "VOCALS", fileName: "v.wav", isMuted: true), Stem(name: "DRUMS", fileName: "d.wav"),
                      Stem(name: "BASS", fileName: "b.wav", isMuted: true)]
        #expect(MixExport.suggestedName(for: song) == "Night-Runner (no VOCALS, BASS)")
        song.stems = [Stem(name: "VOCALS", fileName: "v.wav", gainDB: -3)]
        #expect(MixExport.suggestedName(for: song) == "Night-Runner (stem mix)")
        song.playsFullMix = true
        #expect(MixExport.suggestedName(for: song) == "Night-Runner")
    }
}

@MainActor
@Suite struct MixExportControllerTests {
    func setup() throws -> (ShowController, FakeEngine, LibraryStore) {
        let store = LibraryStore(root: tempRoot())
        var song = Song(title: "Night Runner", fileName: "mix.wav", duration: 1)
        song.stems = [Stem(name: "VOCALS", fileName: "v.wav", isMuted: true), Stem(name: "OTHER", fileName: "o.wav")]
        try makeSine(at: store.audioURL(for: song), amplitude: 0.5)
        for stem in song.stems! { try makeSine(at: store.audioURL(for: stem), amplitude: 0.3) }
        try store.save(LibraryDocument(songs: [song]))
        let engine = FakeEngine()
        return (ShowController(engine: engine, store: store), engine, store)
    }

    @Test func exportsUnderStageLockAndCleansUp() async throws {
        let (show, _, _) = try setup()
        #expect(show.isLocked)
        let file = try #require(await show.renderMixForExport())
        #expect(file.lastPathComponent == "Night Runner (no VOCALS).m4a")
        #expect(abs(try levels(of: file).rms - 0.3 / Float(2).squareRoot()) < 0.03)
        #expect(show.exportProgress == nil)
        #expect(show.status == "MIX READY / CHOOSE WHERE TO SAVE")

        show.discardExport(file, savedAs: file.lastPathComponent)
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path))
        #expect(show.status == "EXPORTED / NIGHT RUNNER (NO VOCALS).M4A")
    }

    @Test func exportIsRefusedWhilePlaying() async throws {
        let (show, _, _) = try setup()
        show.togglePlay()
        #expect(await show.renderMixForExport() == nil)
        #expect(show.status == "STOP PLAYBACK TO EXPORT")
    }
}

// MARK: - Key change

/// Dominant frequency of a decoded file from zero crossings (middle 60 %, left channel).
func frequency(of url: URL) throws -> Double {
    let file = try AVAudioFile(forReading: url)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: buffer)
    let n = Int(buffer.frameLength), a = n / 5, b = n - n / 5
    let x = buffer.floatChannelData![0]
    var crossings = 0
    for i in (a + 1)..<b where (x[i - 1] < 0) != (x[i] < 0) { crossings += 1 }
    return Double(crossings) / 2 / (Double(b - a - 1) / file.processingFormat.sampleRate)
}

@Suite struct KeyRulesTests {
    @Test func namesMoveAndKeepTheirSpelling() {
        #expect(KeyRules.transposed("F♯m", by: 2) == "G♯m")
        #expect(KeyRules.transposed("F#m", by: -1) == "Fm")
        #expect(KeyRules.transposed("E♭", by: -1) == "D")
        #expect(KeyRules.transposed("Bb", by: 1) == "B")
        #expect(KeyRules.transposed("Eb", by: 1) == "E")
        #expect(KeyRules.transposed("E♭", by: 3) == "G♭")
        #expect(KeyRules.transposed("C", by: -1) == "B")
        #expect(KeyRules.transposed("Am", by: 3) == "Cm")
        #expect(KeyRules.transposed("A minor", by: 12) == "A minor")
        #expect(KeyRules.transposed("?", by: 1) == nil)
    }

    @Test func rangeAndLabels() {
        #expect(KeyRules.clamped(9) == 6 && KeyRules.clamped(-9) == -6)
        #expect(KeyRules.label(2) == "+2" && KeyRules.label(-3) == "\u{2212}3" && KeyRules.label(0) == "0")
        var song = Song(title: "A", fileName: "a.wav", duration: 1, key: "F♯m")
        #expect(song.playingKey == "F♯m")
        song.transposeSemitones = -2
        #expect(song.playingKey == "Em")
        song.key = "drop D"
        #expect(song.playingKey == "drop D \u{2212}2")
        #expect(KeyRules.transposed("Dorian", by: 1) == nil)
        #expect(KeyRules.transposed("Dmaj7", by: 1) == "D♯maj7")
    }
}

@Suite struct KeyChangeControllerTests {
    @MainActor
    func setup() throws -> (ShowController, FakeEngine, LibraryStore) {
        let store = LibraryStore(root: tempRoot())
        var stemmed = Song(title: "Stemmed", fileName: "mix.wav", duration: 1, key: "F♯m")
        stemmed.stems = [Stem(name: "VOCALS", fileName: "v.wav"), Stem(name: "DRUMS", fileName: "d.wav")]
        let plain = Song(title: "Plain", fileName: "plain.wav", duration: 1)
        try makeSine(at: store.audioURL(for: stemmed), amplitude: 0.3)
        try makeSine(at: store.audioURL(for: plain), amplitude: 0.3)
        for stem in stemmed.stems! { try makeSine(at: store.audioURL(for: stem), amplitude: 0.3) }
        try store.save(LibraryDocument(songs: [stemmed, plain]))
        let engine = FakeEngine()
        return (ShowController(engine: engine, store: store), engine, store)
    }

    @Test @MainActor func keyChangeMovesStemsAndIsSavedPerSong() throws {
        let (show, engine, store) = try setup()
        #expect(show.isLocked && engine.transpose == 0)
        show.nudgeTranspose(by: 1)                         // Stage Lock + stopped: allowed
        show.nudgeTranspose(by: 1)
        #expect(engine.transpose == 2)
        #expect(engine.loadedBatches.last?.count == 2)     // the stems play, shifted together
        #expect(show.status == "KEY +2 / G♯m")
        #expect(try store.load().songs[0].transposeSemitones == 2)

        show.setTranspose(20)
        #expect(engine.transpose == KeyRules.range.upperBound)

        let plain = show.library.songs[1].id
        show.select(songID: plain)                         // another song: its own key
        #expect(engine.transpose == 0)
        show.select(songID: show.library.songs[0].id)
        #expect(engine.transpose == 6)

        show.setTranspose(0)
        #expect(show.status == "KEY 0 / ORIGINAL / F♯m")
        #expect(try store.load().songs[0].transposeSemitones == nil)

        let reopened = FakeEngine()                        // relaunch keeps the key
        show.setTranspose(-3)
        _ = ShowController(engine: reopened, store: store)
        #expect(reopened.transpose == -3)
    }

    @Test @MainActor func stageLockBlocksKeyChangeOnlyWhilePlaying() throws {
        let (show, engine, _) = try setup()
        show.togglePlay()
        show.nudgeTranspose(by: 1)
        #expect(engine.transpose == 0)
        #expect(show.status == "KEY LOCKED WHILE PLAYING / PAUSE OR UNLOCK")
        show.toggleLock()                                  // edit mode: audition while playing
        show.nudgeTranspose(by: -1)
        #expect(engine.transpose == -1)
        #expect(engine.isPlaying)
    }

    @Test @MainActor func exportCarriesTheKeyChange() async throws {
        let (show, _, _) = try setup()
        show.setTranspose(2)
        let file = try #require(await show.renderMixForExport())
        #expect(file.lastPathComponent == "Stemmed (key +2).m4a")
        #expect(abs(try frequency(of: file) - 493.9) < 3)   // 440 Hz, two semitones up
        show.discardExport(file, savedAs: file.lastPathComponent)
    }
}

@Suite struct KeyChangeRenderTests {
    @Test func renderShiftsPitchNotLength() throws {
        let dir = tempRoot()
        let a = dir.appending(path: "a.wav")
        try makeSine(at: a, amplitude: 0.3, seconds: 2)
        for (semitones, hz) in [(0, 440.0), (-3, 370.0), (5, 587.3)] {
            let out = dir.appending(path: "k\(semitones).m4a")
            try MixExport.render([.init(url: a)], transpose: semitones, to: out)
            #expect(abs(try frequency(of: out) - hz) < 3, "transpose \(semitones)")
            #expect(abs(try levels(of: out).duration - 2) < 0.1)
        }
    }
}

// MARK: - Status line

@Suite struct StatusTextTests {
    @Test func transportEchoesAreHiddenProblemsStayConfirmationsFade() {
        for routine in ["READY", "INTRO SELECTED / READY", "STOPPED / INTRO READY", "PLAYING / TIMELINE ACTIVE",
                        "PAUSED / POSITION HELD", "VERSE / JUMP + PLAY", "COUNT-IN / 4 BEATS → PLAY",
                        "SONG ENDED / JUST MONEY READY", ""] {
            #expect(StatusText.kind(of: routine) == .routine, "\(routine)")
        }
        for sticky in ["AI SPLIT / SONG / 40%", "IMPORTING 2 FILE(S)…", "EXPORT FAILED / X", "FILE MISSING / RE-IMPORT X",
                       "STEMS MISSING / PLAYING FULL MIX", "AUDIO INTERRUPTED / PRESS PLAY TO RESUME",
                       "MIX READY / CHOOSE WHERE TO SAVE", "PAUSED / CLICK OUTPUTS UNAVAILABLE"] {
            #expect(StatusText.kind(of: sticky) == .sticky, "\(sticky)")
        }
        for transient in ["VOCALS MUTED", "VOCALS +3 dB", "CUE 3 ADDED / 00:10.0", "STAGE LOCK / UNLOCK TO EDIT",
                          "EXPORTED / NIGHT RUNNER.M4A", "SET COMPLETE"] {
            #expect(StatusText.kind(of: transient) == .transient, "\(transient)")
        }
    }
}

// MARK: - Demo song

@Suite struct DemoSongTests {
    @Test func stemsSumToTheMixAndDoNotClip() throws {
        let dir = tempRoot()
        let rendered = try DemoSong.render(into: dir, seconds: 4)
        func samples(_ url: URL) throws -> [Float] {
            let file = try AVAudioFile(forReading: url)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            try file.read(into: buffer)
            return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        }
        let mix = try samples(rendered.mix)
        #expect(mix.count == Int(4 * DemoSong.sampleRate))
        let peak = mix.map { abs($0) }.max() ?? 0
        #expect(peak > 0.5 && peak < 0.95)
        let stems = try DemoSong.Part.allCases.map { try samples(rendered.stems[$0]!) }
        var worst: Float = 0
        for i in stride(from: 0, to: mix.count, by: 97) {
            worst = max(worst, abs(mix[i] - stems.reduce(0) { $0 + $1[i] }))
        }
        #expect(worst < 0.001)   // 16-bit rounding only
    }

    @Test func cuesSitOnBarLines() {
        let bar = 60 / DemoSong.bpm * 4
        for section in DemoSong.sections {
            #expect((section.start / bar).rounded() == section.start / bar, "\(section.name)")
        }
    }

    @MainActor
    @Test func fillsAnEmptyLibraryUnderStageLock() async throws {
        let (show, engine) = try makeController(songs: [])
        #expect(show.isLocked)
        #expect(show.currentSong == nil)
        await show.importDemoSong()
        let song = try #require(show.currentSong)
        #expect(song.title == DemoSong.title)
        #expect(song.cues.map(\.name) == ["INTRO", "VERSE", "CHORUS", "BREAK", "OUTRO"])
        #expect(song.stems?.map(\.name) == ["DRUMS", "BASS", "KEYS"])
        #expect(song.grid?.bpm == 128)
        #expect(!show.isImporting)
        show.triggerCue(at: 2)
        #expect(engine.isPlaying)
        #expect(engine.currentTime == 22.5)
    }
}

// MARK: - Spleeter

/// Masks that don't depend on the input: `levels[s]` for source s.
struct FixedMaskNetwork: SpleeterNetwork {
    var levels: [Float]
    func configuration() throws -> SpleeterConfiguration {
        SpleeterConfiguration(sources: ["vocals", "drums", "bass", "other"], frames: 32, bins: 1024)
    }
    func predict(magnitude: [Float]) throws -> [Float] {
        levels.flatMap { [Float](repeating: $0, count: magnitude.count) }
    }
}

@Suite struct SpleeterSeparatorTests {
    func split(_ levels: [Float], margin: Int) throws -> (mix: [Float], stems: [[Float]]) {
        let dir = tempRoot()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "tone.wav")
        try makeWAV(seconds: 1.3, at: url)
        var separator = SpleeterSeparator(network: FixedMaskNetwork(levels: levels))
        separator.margin = margin
        let urls = try separator.separate(input: url, into: dir.appending(path: "out")) { _ in }
        let mix = try StemAudioIO.readStereo(url, sampleRate: 44_100)[0]
        return (mix, try urls.map { try StemAudioIO.readStereo($0, sampleRate: 44_100)[0] })
    }

    /// One source takes everything: it must come back as the original, to the last sample.
    @Test(arguments: [0, 4]) func transformReconstructsTheSong(margin: Int) throws {
        let (mix, stems) = try split([1, 0, 0, 0], margin: margin)
        #expect(stems.allSatisfy { $0.count == mix.count })
        let worst = zip(mix, stems[0]).map { abs($0 - $1) }.max() ?? 1
        #expect(worst < 0.0005)
        #expect((stems[1].map { abs($0) }.max() ?? 1) < 0.0005)
    }

    /// Soft masks are turned into shares of m², so the stems always add up to the song.
    @Test func stemsSumToTheSong() throws {
        let (mix, stems) = try split([0.9, 0.3, 0.3, 0.1], margin: 4)
        let worst = mix.indices.map { i in abs(mix[i] - stems.reduce(Float(0)) { $0 + $1[i] }) }.max() ?? 1
        #expect(worst < 0.0005)
        let share = Float(0.81 / (0.81 + 0.09 + 0.09 + 0.01))
        let middle = mix.count / 2 + 1000
        #expect(abs(stems[0][middle] - mix[middle] * share) < 0.001)
    }
}
