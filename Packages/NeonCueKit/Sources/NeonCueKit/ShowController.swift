import Foundation
import Observation

/// The single source of truth for the live show: library, transport, cues, stage lock.
///
/// Live-safety rules:
/// - Stage Lock (default on) allows cue pads + transport only; seeking and editing are blocked.
/// - Selecting another song while playing *arms* it as UP NEXT instead of cutting the music.
/// - When a song ends, the armed (or following) song is loaded but not started.
@MainActor
@Observable
public final class ShowController {
    public private(set) var library: LibraryDocument
    public private(set) var currentSongID: UUID?
    public private(set) var armedSongID: UUID?
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var isPlaying = false
    public private(set) var isLocked = true
    public private(set) var status = "READY"
    public private(set) var peaks: [Float] = []
    public private(set) var isImporting = false
    public private(set) var isAnalyzingTempo = false
    /// 1…beatsPerBar while a count-in is sounding, else nil.
    public private(set) var countInBeat: Int?
    public private(set) var outputName = "SYSTEM OUTPUT"
    /// Routing actually in effect (e.g. "MUSIC 1–2 · CLICK 3–4"), refreshed from the engine.
    public private(set) var outputPlan = OutputRouter.plan(route: .withMusic, deviceChannels: 2)

    @ObservationIgnored private let engine: PlaybackEngine
    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var peaksTask: Task<Void, Never>?

    public init(engine: PlaybackEngine, store: LibraryStore) {
        self.engine = engine
        self.store = store
        do {
            library = try store.load()
        } catch {
            library = LibraryDocument()
            status = "LIBRARY UNREADABLE / STARTED EMPTY"
        }
        // Libraries saved before auto names followed pad order ("1 CUE 4"): fix on load, saved
        // with the next change.
        for i in library.songs.indices {
            library.songs[i].cues = CueRules.renumberingAutoNames(CueRules.sorted(library.songs[i].cues))
        }
        engine.onFinished = { [weak self] in self?.handleSongFinished() }
        engine.onInterrupted = { [weak self] in self?.handleInterruption() }
        applyOutputConfig()
        if let first = library.songs.first { load(songID: first.id, announce: false) }
    }

    // MARK: - Derived state

    public var currentSong: Song? {
        library.songs.first { $0.id == currentSongID }
    }

    public var duration: TimeInterval { currentSong?.duration ?? 0 }
    public var remaining: TimeInterval { max(0, duration - currentTime) }
    public var progress: Double { duration > 0 ? min(1, currentTime / duration) : 0 }

    public var currentGrid: BarGrid? { currentSong?.grid }

    /// "BAR 28.3" style position, when the song has a tempo.
    public var barPosition: (bar: Int, beat: Int)? {
        currentGrid?.position(at: currentTime)
    }

    public var activeCueIndex: Int? {
        guard let song = currentSong else { return nil }
        return CueRules.activeIndex(in: song.cues, at: currentTime)
    }

    /// The song that will load after this one, and whether it was explicitly armed.
    public var upNext: (song: Song, armed: Bool)? {
        if let armed = library.songs.first(where: { $0.id == armedSongID }) { return (armed, true) }
        guard let index = library.songs.firstIndex(where: { $0.id == currentSongID }),
              index + 1 < library.songs.count else { return nil }
        return (library.songs[index + 1], false)
    }

    public func refreshOutputName() {
        outputName = engine.outputDeviceName.uppercased()
        outputPlan = engine.outputPlan
    }

    /// True when a click is enabled but shares the music outputs (would reach the PA).
    public var clickSharesMusicOutputs: Bool {
        (settings.metronome || settings.countIn) && outputPlan.clickEnabled && !(settings.clickRoute ?? .withMusic).isIsolated
    }

    // MARK: - Output routing (setup — only while stopped)

    public func setClickRoute(_ route: ClickRoute) {
        guard guardStopped() else { return }
        var s = settings
        s.clickRoute = route
        library.settings = s
        persist()
        applyOutputConfig()
        status = outputPlan.warning ?? "OUTPUT / \(outputPlan.summary)"
    }

    /// nil = follow the system default output (macOS).
    public func setOutputDevice(uid: String?) {
        guard guardStopped() else { return }
        var s = settings
        s.outputDeviceUID = uid
        library.settings = s
        persist()
        applyOutputConfig()
        status = outputPlan.warning ?? "OUTPUT / \(outputName) · \(outputPlan.summary)"
    }

    /// Hardware changed (interface plugged/unplugged, iPad route change).
    public func outputsChanged() {
        if !isPlaying { engine.reapplyOutput() }
        refreshOutputName()
        if let warning = outputPlan.warning { status = warning }
    }

    private func applyOutputConfig() {
        let s = settings
        engine.outputConfig = OutputConfig(deviceUID: s.outputDeviceUID, clickRoute: s.clickRoute ?? .withMusic)
        refreshOutputName()
    }

    private func guardStopped() -> Bool {
        if isPlaying { status = "STOP PLAYBACK TO CHANGE OUTPUTS" }
        return !isPlaying
    }

    // MARK: - Transport

    /// Jump + play. Count-in only applies when starting from silence — a jump while the
    /// band is already playing must never insert a gap.
    public func triggerCue(at index: Int) {
        guard let song = currentSong, song.cues.indices.contains(index), guardNotSplitting() else { return }
        let cue = song.cues[index]
        let countIn = !isPlaying && settings.countIn
        do {
            try engine.seek(to: cue.time, play: true, countIn: countIn)
            setPlaying(true)
            currentTime = cue.time
            status = countIn ? "COUNT-IN → \(cue.name.uppercased())" : "\(cue.name.uppercased()) / JUMP + PLAY"
        } catch {
            fail(error)
        }
    }

    public func togglePlay() {
        guard currentSong != nil else { return }
        if isPlaying {
            engine.pause()
            setPlaying(false)
            currentTime = engine.currentTime
            status = "PAUSED / POSITION HELD"
        } else {
            guard guardNotSplitting() else { return }
            do {
                try engine.play(countIn: settings.countIn)
                setPlaying(true)
                status = settings.countIn ? "COUNT-IN / \(engine.clickPlan.countInBeats) BEATS → PLAY" : "PLAYING / TIMELINE ACTIVE"
            } catch {
                fail(error)
            }
        }
    }

    // MARK: - Metronome & count-in (performance controls — allowed under Stage Lock)

    public var settings: ShowSettings { library.settings ?? ShowSettings() }

    public func toggleMetronome() {
        var s = settings
        s.metronome.toggle()
        library.settings = s
        persist()
        if s.metronome && currentGrid == nil {
            status = "METRONOME ON / NEEDS BPM — USE AUTO BPM"
        } else {
            status = s.metronome ? "METRONOME ON" : "METRONOME OFF"
        }
    }

    public func toggleCountIn() {
        var s = settings
        s.countIn.toggle()
        library.settings = s
        persist()
        let beats = currentSong?.beatsPerBar ?? 4
        let numbers = (1...beats).map(String.init).joined(separator: "-")
        status = s.countIn ? "COUNT-IN ON / \(numbers) BEFORE PLAY" : "COUNT-IN OFF"
    }

    public func setClickVolume(_ volume: Float) {
        var s = settings
        s.clickVolume = max(0, min(1, volume))
        library.settings = s
        persist()
    }

    /// Keeps the engine's click plan in sync with the song grid + settings.
    private func applyClickPlan() {
        let s = settings
        engine.clickPlan = ClickPlan(metronome: s.metronome, countIn: s.countIn,
                                     grid: currentGrid, volume: s.clickVolume)
    }

    public func stop() {
        guard let song = currentSong else { return }
        engine.stop()
        setPlaying(false)
        currentTime = 0
        let first = song.cues.first?.name.uppercased() ?? "START"
        status = "STOPPED / \(first) READY"
    }

    /// Returns false (and explains why) when Stage Lock blocks seeking.
    @discardableResult
    public func seek(to time: TimeInterval) -> Bool {
        guard currentSong != nil else { return false }
        guard !isLocked else {
            status = "STAGE LOCK / USE CUE PADS TO JUMP"
            return false
        }
        let clamped = min(max(0, time), duration)
        do {
            try engine.seek(to: clamped, play: isPlaying)
            currentTime = clamped
        } catch {
            fail(error)
        }
        return true
    }

    public func toggleLock() {
        isLocked.toggle()
        status = isLocked ? "STAGE LOCK / CUE PADS ACTIVE" : "EDIT MODE / TIMELINE UNLOCKED"
    }

    // MARK: - Song selection

    public func select(songID: UUID) {
        guard songID != currentSongID else {
            if armedSongID != nil { armedSongID = nil; status = "UP NEXT CLEARED" }
            return
        }
        if isPlaying {
            armedSongID = (armedSongID == songID) ? nil : songID
            let name = library.songs.first { $0.id == songID }?.title.uppercased() ?? "SONG"
            status = armedSongID == nil ? "UP NEXT CLEARED" : "\(name) ARMED / LOADS AFTER THIS SONG"
        } else {
            load(songID: songID, announce: true)
        }
    }

    private func load(songID: UUID, announce: Bool) {
        guard let song = library.songs.first(where: { $0.id == songID }) else { return }
        setPlaying(false)
        currentSongID = songID
        if armedSongID == songID { armedSongID = nil }
        currentTime = 0
        peaks = store.cachedPeaks(for: song) ?? []
        loadAudio(for: song, announce: announce)
        if peaks.isEmpty { rebuildPeaks(for: song) }
        applyClickPlan()
        refreshOutputName()
    }

    /// Stems when the song has them (with their saved mutes and levels) and isn't switched to
    /// FULL MIX, else the full mix. A missing stem file falls back to the full mix rather than
    /// leaving the song silent.
    private func loadAudio(for song: Song, announce: Bool) {
        engine.transpose = song.transpose
        let ready = "\(song.cues.first?.name.uppercased() ?? "START") SELECTED / READY"
        if song.usesStems, let stems = song.stems {
            do {
                try engine.load(urls: stems.map(store.audioURL(for:)))
                engine.trackMutes = stems.map(\.isMuted)
                engine.trackGains = stems.map(\.gain)
                if announce { status = ready }
                return
            } catch {
                status = "STEMS MISSING / PLAYING FULL MIX"
            }
        }
        do {
            try engine.load(url: store.audioURL(for: song))
            if announce && !song.hasStems { status = ready }
            if announce && song.hasStems && !song.usesStems { status = "FULL MIX / STEMS KEPT, SWITCH BACK ANY TIME" }
        } catch {
            status = "FILE MISSING / RE-IMPORT \(song.title.uppercased())"
        }
    }

    private func rebuildPeaks(for song: Song) {
        peaksTask?.cancel()
        let store = self.store
        peaksTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) { try? store.peaks(for: song) }.value
            guard !Task.isCancelled, let self, self.currentSongID == song.id, let result else { return }
            self.peaks = result
        }
    }

    // MARK: - Key change

    /// Shifts the current song's key (full mix or all stems together); tempo, cues and the bar
    /// grid are unchanged. Saved per song. In edit mode it works while playing, to audition. Under
    /// Stage Lock it works only while stopped or paused: a stray tap mid-song would put the band
    /// in the wrong key, which is worse than a wrong level.
    public func setTranspose(_ semitones: Int) {
        guard let songIndex = library.songs.firstIndex(where: { $0.id == currentSongID }) else { return }
        guard !(isLocked && isPlaying) else { status = "KEY LOCKED WHILE PLAYING / PAUSE OR UNLOCK"; return }
        let value = KeyRules.clamped(semitones)
        library.songs[songIndex].transposeSemitones = value == 0 ? nil : value
        engine.transpose = value
        let song = library.songs[songIndex]
        let key = song.playingKey.map { " / \($0)" } ?? ""
        status = value == 0 ? "KEY 0 / ORIGINAL\(key)" : "KEY \(KeyRules.label(value))\(key)"
        persist()
    }

    /// Key − / + (one semitone).
    public func nudgeTranspose(by semitones: Int) {
        guard let song = currentSong else { return }
        setTranspose(song.transpose + semitones)
    }

    // MARK: - Stems

    public var stems: [Stem] { currentSong?.stems ?? [] }

    /// Live control (allowed under Stage Lock, like the metronome): mutes/unmutes one stem
    /// without interrupting playback. The state is saved with the song.
    public func toggleStem(at index: Int) {
        guard var stems = currentSong?.stems, stems.indices.contains(index) else { return }
        guard currentSong?.usesStems == true else { status = "PLAYING FULL MIX / SWITCH TO STEMS TO MUTE"; return }
        stems[index].isMuted.toggle()
        let updated = stems
        mutateCurrentSong { $0.stems = updated }
        engine.trackMutes = updated.map(\.isMuted)
        let stem = updated[index]
        status = stem.isMuted ? "\(stem.name) MUTED" : "\(stem.name) ON"
    }

    /// Live control (allowed under Stage Lock, like mute): sets one stem's level in dB, clamped to
    /// `StemRules.gainRange`. Applies immediately; `save: false` while a slider is being dragged
    /// (one disk write when it's released).
    public func setStemGain(at index: Int, to dB: Double, save: Bool = true) {
        guard let songIndex = library.songs.firstIndex(where: { $0.id == currentSongID }),
              var stems = library.songs[songIndex].stems, stems.indices.contains(index) else { return }
        let value = StemRules.clampedGain(dB)
        if stems[index].gain != value {
            stems[index].gainDB = value == 0 ? nil : value
            library.songs[songIndex].stems = stems
            if library.songs[songIndex].usesStems { engine.trackGains = stems.map(\.gain) }
        }
        status = "\(stems[index].name) \(StemRules.gainLabel(value))"
        if save { persist() }
    }

    /// − / + buttons: one `StemRules.gainStep`.
    public func nudgeStemGain(at index: Int, by steps: Double) {
        guard stems.indices.contains(index) else { return }
        let stem = stems[index]
        setStemGain(at: index, to: stem.gain + steps * StemRules.gainStep)
    }

    /// Every stem back to 0 dB (live; mutes are kept).
    public func resetStemGains() {
        guard var stems = currentSong?.stems, !stems.isEmpty else { return }
        for i in stems.indices { stems[i].gainDB = nil }
        let updated = stems
        mutateCurrentSong { $0.stems = updated }
        if currentSong?.usesStems == true { engine.trackGains = updated.map(\.gain) }
        status = "STEM LEVELS RESET / 0 dB"
    }

    /// STEMS / FULL MIX switch (edit mode, stopped). Never deletes anything: the stems, their
    /// mutes and levels stay with the song, so switching back needs no new split.
    public func setPlaysFullMix(_ fullMix: Bool) {
        guard guardEditable(), let song = currentSong, song.hasStems, splitProgress == nil else { return }
        guard song.usesStems == fullMix else { return }
        guard !isPlaying else { status = "STOP PLAYBACK TO SWITCH STEMS / FULL MIX"; return }
        mutateCurrentSong { $0.playsFullMix = fullMix ? true : nil }
        load(songID: song.id, announce: false)
        if fullMix {
            status = "FULL MIX / STEMS KEPT, SWITCH BACK ANY TIME"
        } else if currentSong?.usesStems == true {
            status = "\(stems.count) STEMS / MUTE WITH \(stems.indices.map(StemRules.keyLabel(at:)).joined())"
        }
    }

    /// Replaces the current song's stems (edit mode, stopped). All-or-nothing: if any file is
    /// unreadable or doesn't match the song's length, nothing changes.
    public func attachStems(_ urls: [URL]) async {
        guard guardEditable(), let song = currentSong, !urls.isEmpty else { return }
        guard !isPlaying else { status = "STOP PLAYBACK TO CHANGE STEMS"; return }
        guard splitProgress == nil else { status = "AI SPLIT RUNNING / WAIT OR CANCEL"; return }
        await importStems(urls, into: song)
    }

    /// Copies `urls` into the library as `song`'s stems, replacing any it had. Targets the song
    /// by ID, so switching songs meanwhile can't attach them to the wrong one.
    private func importStems(_ urls: [URL], into song: Song) async {
        guard urls.count <= StemRules.maxStems else {
            status = "TOO MANY STEMS / MAX \(StemRules.maxStems) PER SONG"
            return
        }
        isImporting = true
        defer { isImporting = false }
        status = "IMPORTING \(urls.count) STEM(S)…"
        let store = self.store
        let songID = song.id
        var imported: [LibraryStore.ImportedStem] = []
        var problems: [String] = []
        for url in urls {
            do {
                let stem = try await Task.detached(priority: .userInitiated) {
                    try store.importStem(from: url, songID: songID)
                }.value
                imported.append(stem)
                if abs(stem.duration - song.duration) > StemRules.durationTolerance {
                    problems.append("\(url.lastPathComponent) \(TimeFormat.minutesSeconds(stem.duration))")
                }
            } catch {
                problems.append("\(url.lastPathComponent) UNREADABLE")
            }
        }
        guard problems.isEmpty else {
            store.deleteStemFiles(imported.map(\.stem))
            status = "STEMS REJECTED / SONG IS \(TimeFormat.minutesSeconds(song.duration)): \(problems.joined(separator: ", ").uppercased())"
            return
        }
        // The song may have been deleted, or started playing (stems can't swap mid-song).
        guard let index = library.songs.firstIndex(where: { $0.id == songID }),
              !(isPlaying && currentSongID == songID) else {
            store.deleteStemFiles(imported.map(\.stem))
            status = "STEMS NOT ATTACHED / SONG CHANGED"
            return
        }
        let old = library.songs[index].stems ?? []
        let stems = StemRules.uniquelyNamed(StemRules.sorted(imported.map(\.stem)))
        library.songs[index].stems = stems
        library.songs[index].playsFullMix = nil   // new stems → play them
        persist()
        store.deleteStemFiles(old)
        if currentSongID == songID { load(songID: songID, announce: false) }
        let keys = stems.indices.map(StemRules.keyLabel(at:)).joined()
        status = "\(stems.count) STEMS READY / MUTE WITH \(keys)"
    }

    // MARK: - AI stem split (edit mode, stopped)

    /// Set by the app when the separation model is bundled; nil hides/disables AI split.
    @ObservationIgnored public var stemSeparator: (any StemSeparating)?
    /// 0…1 while an AI split runs, else nil. Playback can't start meanwhile.
    public private(set) var splitProgress: Double?
    @ObservationIgnored private var splitTask: Task<[URL], Error>?

    public var canSplitStems: Bool { stemSeparator != nil }

    /// Splits the current song's full mix into stems with the on-device AI model, then attaches
    /// them like STEMS… does. Setup work: edit mode and stopped. Playback stays blocked until it
    /// finishes or is cancelled — separation saturates the CPU, which would risk dropouts.
    public func splitStemsWithAI() async {
        guard guardEditable(), let song = currentSong else { return }
        guard let separator = stemSeparator else { status = "AI STEM MODEL NOT INSTALLED"; return }
        guard !isPlaying else { status = "STOP PLAYBACK TO SPLIT STEMS"; return }
        guard splitProgress == nil, exportProgress == nil, !isImporting else { return }

        let input = store.audioURL(for: song)
        let folder = FileManager.default.temporaryDirectory.appending(path: "NeonCue-Split-\(UUID().uuidString)")
        splitProgress = 0
        status = "AI SPLIT / \(song.title.uppercased()) / 0%"
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            try separator.separate(input: input, into: folder) { fraction in
                Task { @MainActor in self?.reportSplitProgress(fraction, title: song.title) }
            }
        }
        splitTask = task
        defer {
            splitTask = nil
            splitProgress = nil
            try? FileManager.default.removeItem(at: folder)
        }
        do {
            let urls = try await task.value
            await importStems(urls, into: song)
        } catch is CancellationError {
            status = "AI SPLIT CANCELLED"
        } catch {
            status = "AI SPLIT FAILED / \(error.localizedDescription.uppercased())"
        }
    }

    public func cancelStemSplit() {
        splitTask?.cancel()
    }

    private func reportSplitProgress(_ fraction: Double, title: String) {
        guard splitProgress != nil, splitTask?.isCancelled == false else { return }
        splitProgress = fraction
        status = "AI SPLIT / \(title.uppercased()) / \(Int(fraction * 100))%"
    }

    /// Playback start is refused while an AI split or a mix export runs (both use the CPU hard).
    private func guardNotSplitting() -> Bool {
        if splitProgress != nil { status = "AI SPLIT RUNNING / CANCEL TO PLAY" }
        if exportProgress != nil { status = "EXPORTING MIX / WAIT OR CANCEL TO PLAY" }
        return splitProgress == nil && exportProgress == nil
    }

    // MARK: - Mix export (stopped; allowed under Stage Lock — it changes nothing in the show)

    /// 0…1 while a mix export renders, else nil. Playback can't start meanwhile.
    public private(set) var exportProgress: Double?
    @ObservationIgnored private var exportTask: Task<MixExport.Result, Error>?

    /// Renders the current song as it plays now (stems with their mutes and levels, or the full
    /// mix) to an M4A in a temp folder, named by `MixExport.suggestedName(for:)`. Returns the
    /// file for the app to save (the caller deletes it with `discardExport(_:)`), or nil.
    public func renderMixForExport() async -> URL? {
        guard let song = currentSong else { return nil }
        guard !isPlaying else { status = "STOP PLAYBACK TO EXPORT"; return nil }
        guard splitProgress == nil else { status = "AI SPLIT RUNNING / WAIT OR CANCEL"; return nil }
        guard exportProgress == nil, !isImporting else { return nil }

        let tracks = MixExport.tracks(for: song, store: store)
        let transpose = song.transpose
        let folder = FileManager.default.temporaryDirectory.appending(path: "NeonCue-Mix-\(UUID().uuidString)")
        let output = folder.appending(path: MixExport.suggestedName(for: song) + ".m4a")
        exportProgress = 0
        status = "EXPORTING \(song.title.uppercased()) / 0%"
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try MixExport.render(tracks, transpose: transpose, to: output) { fraction in
                Task { @MainActor in self?.reportExportProgress(fraction, title: song.title) }
            }
        }
        exportTask = task
        defer {
            exportTask = nil
            exportProgress = nil
        }
        do {
            let result = try await task.value
            let trimmed = result.reductionDB > 0.05 ? String(format: " / TURNED DOWN %.1f dB TO AVOID CLIPPING", result.reductionDB) : ""
            status = "MIX READY / CHOOSE WHERE TO SAVE\(trimmed)"
            return output
        } catch {
            try? FileManager.default.removeItem(at: folder)
            if error is CancellationError {
                status = "EXPORT CANCELLED"
            } else {
                status = "EXPORT FAILED / \(error.localizedDescription.uppercased())"
            }
            return nil
        }
    }

    public func cancelExport() {
        exportTask?.cancel()
    }

    /// Deletes a rendered mix's temp folder once the app has saved (or abandoned) it.
    /// `savedAs`: the saved file's name for the status line; nil = the save was cancelled.
    public func discardExport(_ file: URL, savedAs name: String?) {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        status = name.map { "EXPORTED / \($0.uppercased())" } ?? "EXPORT NOT SAVED"
    }

    private func reportExportProgress(_ fraction: Double, title: String) {
        guard exportProgress != nil, exportTask?.isCancelled == false else { return }
        exportProgress = fraction
        status = "EXPORTING \(title.uppercased()) / \(Int(fraction * 100))%"
    }

    /// Deletes the stems for good (edit mode, stopped): files, mutes and levels. The UI asks
    /// first; to just hear the full mix, use `setPlaysFullMix(true)` instead.
    public func deleteStems() {
        guard guardEditable(), let song = currentSong, song.hasStems, splitProgress == nil else { return }
        guard !isPlaying else { status = "STOP PLAYBACK TO CHANGE STEMS"; return }
        let old = song.stems ?? []
        mutateCurrentSong { $0.stems = nil; $0.playsFullMix = nil }
        store.deleteStemFiles(old)
        load(songID: song.id, announce: false)
        status = "STEMS DELETED / FULL MIX"
    }

    // MARK: - Cue editing (edit mode only)

    /// Adds a cue at the playhead, snapped to the nearest bar line when the song has a grid.
    /// Where a cue added now would land: the nearest bar line when the song has a grid and the
    /// playhead is within `tolerance` seconds of it (`nil` = always snap), otherwise the playhead.
    public func cueTimeAtPlayhead(snapWithin tolerance: TimeInterval? = nil) -> TimeInterval {
        let time = currentTime
        guard let song = currentSong, let grid = song.grid else { return time }
        let snapped = grid.nearestDownbeat(to: time)
        guard snapped >= 0, snapped <= song.duration else { return time }
        if let tolerance, abs(snapped - time) > tolerance { return time }
        return snapped
    }

    /// Adds a cue at the playhead. `snapWithin`: see `cueTimeAtPlayhead(snapWithin:)` — the zoomed
    /// timeline passes a small tolerance so a precisely placed playhead is kept as-is.
    public func addCueAtPlayhead(snapWithin tolerance: TimeInterval? = nil) {
        guard guardEditable(), let song = currentSong else { return }
        let time = cueTimeAtPlayhead(snapWithin: tolerance)
        do throws(CueRules.AddError) {
            let result = try CueRules.adding(to: song.cues, at: time, duration: song.duration)
            mutateCurrentSong { $0.cues = result.cues }
            let bar = song.grid.map { $0.position(at: time).bar }.flatMap { $0 >= 1 ? " · BAR \($0)" : nil } ?? ""
            status = "\(result.added.name) ADDED / \(TimeFormat.withTenths(result.added.time))\(bar)"
        } catch {
            switch error {
            case .limitReached: status = "CUE LIMIT / MAX \(CueRules.maxCues) PER SONG"
            case .tooClose(let existing): status = "TOO CLOSE TO \(existing.uppercased())"
            case .outOfRange: status = "PLAYHEAD OUT OF RANGE"
            }
        }
    }

    public func renameCue(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard guardEditable(), !trimmed.isEmpty else { return }
        mutateCurrentSong { song in
            if let i = song.cues.firstIndex(where: { $0.id == id }) { song.cues[i].name = trimmed }
        }
    }

    /// Moves a cue to the current playhead (e.g. to fine-tune its position by ear).
    public func moveCueToPlayhead(id: UUID) {
        guard guardEditable() else { return }
        let time = currentTime
        mutateCurrentSong { song in
            guard let i = song.cues.firstIndex(where: { $0.id == id }) else { return }
            song.cues[i].time = time
            song.cues = CueRules.renumberingAutoNames(CueRules.sorted(song.cues))
        }
        status = "CUE MOVED / \(TimeFormat.withTenths(time))"
    }

    public func deleteCue(id: UUID) {
        guard guardEditable() else { return }
        mutateCurrentSong { song in
            song.cues.removeAll { $0.id == id }
            song.cues = CueRules.renumberingAutoNames(song.cues)
        }
        status = "CUE REMOVED"
    }

    // MARK: - Tempo & bar grid (edit mode only)

    /// AUTO BPM: detects tempo + downbeat for a song and builds its bar grid.
    public func detectTempo(songID: UUID? = nil) async {
        guard guardEditable(), !isAnalyzingTempo,
              let id = songID ?? currentSongID,
              let song = library.songs.first(where: { $0.id == id }) else { return }
        isAnalyzingTempo = true
        defer { isAnalyzingTempo = false }
        status = "ANALYZING TEMPO / \(song.title.uppercased())…"

        let url = store.audioURL(for: song)
        let beats = song.beatsPerBar ?? 4
        let estimate: TempoEstimate?
        do {
            estimate = try await Task.detached(priority: .userInitiated) {
                try TempoAnalyzer.analyze(url: url, beatsPerBar: beats)
            }.value
        } catch {
            status = "TEMPO FAILED / \(error.localizedDescription.uppercased())"
            return
        }
        guard let estimate, let i = library.songs.firstIndex(where: { $0.id == id }) else {
            status = "NO CLEAR BEAT FOUND / ENTER BPM MANUALLY"
            return
        }
        library.songs[i].apply(estimate)
        persist()
        let bpmText = estimate.bpm.rounded() == estimate.bpm ? "\(Int(estimate.bpm))" : String(format: "%.2f", estimate.bpm)
        let confidence = Int((estimate.confidence * 100).rounded())
        let caution = estimate.confidence < TempoAnalyzer.minimumConfidence ? " — CHECK BY EAR" : ""
        status = "\(bpmText) BPM · \(estimate.beatsPerBar)/4 · BAR 1 @ \(TimeFormat.withTenths(estimate.downbeatOffset)) · \(confidence)%\(caution)"
    }

    /// Re-anchors bar 1 to the playhead (fixes a wrongly detected downbeat).
    public func setDownbeatAtPlayhead() {
        guard guardEditable(), let song = currentSong else { return }
        guard let grid = song.grid else {
            status = "SET BPM FIRST / USE AUTO BPM"
            return
        }
        // Keep the offset inside the first bar so bar numbering starts near the top of the file.
        let offset = currentTime - (currentTime / grid.barLength).rounded(.down) * grid.barLength
        let barsBefore = Int((currentTime / grid.barLength).rounded(.down))
        mutateCurrentSong { $0.downbeatOffset = offset }
        status = "BAR GRID ANCHORED / BAR \(barsBefore + 1) @ \(TimeFormat.withTenths(currentTime))"
    }

    // MARK: - Library editing (edit mode only)

    public func updateSong(id: UUID, title: String, artist: String, bpm: Double?, key: String?, beatsPerBar: Int? = nil) {
        guard guardEditable(), let i = library.songs.firstIndex(where: { $0.id == id }) else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespaces)
        library.songs[i].title = trimmedTitle.isEmpty ? library.songs[i].title : trimmedTitle
        library.songs[i].artist = artist.trimmingCharacters(in: .whitespaces)
        library.songs[i].bpm = bpm.flatMap { $0 > 0 ? $0 : nil }
        if let beatsPerBar { library.songs[i].beatsPerBar = max(1, min(12, beatsPerBar)) }
        let trimmedKey = key?.trimmingCharacters(in: .whitespaces)
        library.songs[i].key = (trimmedKey?.isEmpty ?? true) ? nil : trimmedKey
        persist()
    }

    public func moveSongs(from source: IndexSet, to destination: Int) {
        guard guardEditable() else { return }
        // Same semantics as SwiftUI's `move(fromOffsets:toOffset:)`, without importing SwiftUI.
        let moving = source.map { library.songs[$0] }
        let insertAt = destination - source.filter { $0 < destination }.count
        for index in source.sorted(by: >) { library.songs.remove(at: index) }
        library.songs.insert(contentsOf: moving, at: min(max(0, insertAt), library.songs.count))
        persist()
    }

    public func deleteSong(id: UUID) {
        guard guardEditable(), let song = library.songs.first(where: { $0.id == id }) else { return }
        let wasCurrent = id == currentSongID
        if wasCurrent { engine.unload(); setPlaying(false) }
        library.songs.removeAll { $0.id == id }
        if armedSongID == id { armedSongID = nil }
        store.delete(song)
        persist()
        if wasCurrent {
            currentSongID = nil
            peaks = []
            if let first = library.songs.first { load(songID: first.id, announce: true) }
        }
        status = "\(song.title.uppercased()) REMOVED"
    }

    /// Import is allowed under Stage Lock: it only appends to the setlist and never touches playback.
    public func importFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        isImporting = true
        defer { isImporting = false }
        status = "IMPORTING \(urls.count) FILE(S)…"

        let store = self.store
        var imported: [Song] = []
        var failed: [String] = []
        for url in urls {
            do {
                let song = try await Task.detached(priority: .userInitiated) { try store.importAudio(from: url) }.value
                imported.append(song)
            } catch {
                failed.append(url.lastPathComponent)
            }
        }
        library.songs.append(contentsOf: imported)
        persist()
        if currentSongID == nil, let first = imported.first { load(songID: first.id, announce: false) }
        status = failed.isEmpty
            ? "IMPORTED \(imported.count) TRACK(S) / OFFLINE READY"
            : "IMPORTED \(imported.count) / FAILED: \(failed.joined(separator: ", "))"
    }

    /// Adds a short synthesized song with cues and stems (`DemoSong`), so the app can be tried
    /// without any audio files. Append-only like file import, so it's allowed under Stage Lock.
    public func importDemoSong() async {
        guard !isImporting else { return }
        isImporting = true
        defer { isImporting = false }
        status = "MAKING THE DEMO SONG…"
        let store = self.store
        do {
            let song = try await Task.detached(priority: .userInitiated) { try store.importDemoSong() }.value
            library.songs.append(song)
            persist()
            if currentSongID == nil { load(songID: song.id, announce: false) }
            status = "DEMO SONG READY / TAP A CUE PAD"
        } catch {
            status = "DEMO SONG FAILED / \(error.localizedDescription.uppercased())"
        }
    }

    // MARK: - Import from a link (YouTube on Mac, Dropbox, Google Drive, direct files)

    /// Fetches links for `importFromLink`. The app swaps in one with YouTube support on Mac.
    @ObservationIgnored public var linkDownloader: any AudioLinkDownloading = AudioLinkDownloader()
    /// Non-nil while a link import runs: 0…1, or -1 while the size is unknown.
    public private(set) var linkImportProgress: Double?
    @ObservationIgnored private var linkTask: Task<URL, Error>?

    public var supportsYouTubeImport: Bool { linkDownloader.supportsYouTube }

    /// Downloads the audio behind a pasted link into a temp folder, then imports it like a file
    /// (copied into the library, Auto BPM). Like file import, it's append-only, so it's allowed
    /// under Stage Lock and while playing. A link import is selected when nothing is playing.
    @discardableResult
    public func importFromLink(_ text: String) async -> Bool {
        guard linkImportProgress == nil else { return false }
        let link: AudioLink
        do {
            link = try AudioLink.parse(text)
        } catch .youtubeNeedsVideo {
            status = linkDownloader.supportsYouTube
                ? "LINK / PASTE ONE YOUTUBE VIDEO, NOT A PLAYLIST OR CHANNEL"
                : "LINK / VIDEO SITES AREN'T SUPPORTED, USE AN AUDIO FILE"
            return false
        } catch {
            status = "LINK / NOT A WEB LINK"
            return false
        }
        if link.isYouTube && !linkDownloader.supportsYouTube {
            status = "LINK / VIDEO SITES AREN'T SUPPORTED, USE AN AUDIO FILE"
            return false
        }

        let folder = FileManager.default.temporaryDirectory.appending(path: "NeonCue-Link-\(UUID().uuidString)")
        let downloader = linkDownloader
        let source = link.sourceLabel
        linkImportProgress = -1
        status = "DOWNLOADING / \(source)…"
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            try await downloader.download(link, into: folder) { fraction in
                Task { @MainActor in self?.reportLinkProgress(fraction, source: source) }
            }
        }
        linkTask = task
        defer {
            linkTask = nil
            linkImportProgress = nil
            try? FileManager.default.removeItem(at: folder)
        }
        let file: URL
        do {
            file = try await task.value
        } catch is CancellationError {
            status = "DOWNLOAD CANCELLED"
            return false
        } catch let error as URLError where error.code == .cancelled {
            status = "DOWNLOAD CANCELLED"
            return false
        } catch {
            status = "DOWNLOAD FAILED / \(error.localizedDescription.uppercased())"
            return false
        }
        let before = Set(library.songs.map(\.id))
        await importFiles([file])
        guard let song = library.songs.last(where: { !before.contains($0.id) }) else { return false }
        if !isPlaying { load(songID: song.id, announce: false) }
        status = "IMPORTED FROM \(source) / \(song.title.uppercased())"
        return true
    }

    public func cancelLinkImport() {
        linkTask?.cancel()
    }

    private func reportLinkProgress(_ fraction: Double?, source: String) {
        guard linkImportProgress != nil, linkTask?.isCancelled == false else { return }
        linkImportProgress = fraction ?? -1
        if let fraction {
            status = "DOWNLOADING / \(source) / \(Int(fraction * 100))%"
        }
    }

    // MARK: - Engine events

    private func handleSongFinished() {
        setPlaying(false)
        currentTime = duration
        if let next = upNext {
            load(songID: next.song.id, announce: false)
            status = "SONG ENDED / \(next.song.title.uppercased()) READY"
        } else {
            status = "SET COMPLETE"
        }
    }

    private func handleInterruption() {
        setPlaying(false)
        currentTime = engine.currentTime
        refreshOutputName()
        status = outputPlan.warning.map { "PAUSED / \($0)" } ?? "OUTPUT CHANGED / PAUSED — PRESS PLAY"
    }

    /// iPad audio-session interruption (phone/FaceTime/Siri): hold position, never auto-resume.
    public func systemInterrupted() {
        guard isPlaying else { return }
        engine.pause()
        setPlaying(false)
        currentTime = engine.currentTime
        status = "AUDIO INTERRUPTED / PRESS PLAY TO RESUME"
    }

    // MARK: - Helpers

    private func setPlaying(_ playing: Bool) {
        isPlaying = playing
        ticker?.cancel()
        ticker = nil
        countInBeat = nil
        guard playing else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.currentTime = self.engine.currentTime
                self.updateCountInBeat()
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    private func updateCountInBeat() {
        let remaining = engine.countInRemaining
        guard remaining > 0 else {
            if countInBeat != nil { countInBeat = nil }
            return
        }
        let plan = engine.clickPlan
        let beatsLeft = Int((remaining / plan.countInBeatLength - 1e-6).rounded(.up))
        let beat = min(plan.countInBeats, max(1, plan.countInBeats - beatsLeft + 1))
        if countInBeat != beat { countInBeat = beat }
    }

    private func guardEditable() -> Bool {
        if isLocked { status = "STAGE LOCK / UNLOCK TO EDIT" }
        return !isLocked
    }

    private func mutateCurrentSong(_ body: (inout Song) -> Void) {
        guard let i = library.songs.firstIndex(where: { $0.id == currentSongID }) else { return }
        body(&library.songs[i])
        persist()
    }

    /// Saves the library and re-syncs the click plan (grid or settings may have changed).
    private func persist() {
        applyClickPlan()
        do { try store.save(library) } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        setPlaying(false)
        status = "ERROR / \(error.localizedDescription.uppercased())"
    }
}
