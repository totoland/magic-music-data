# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

**MIXZA** (app name on the Home Screen, Dock, Finder and menu bar; the in-app logo reads TOTOLAND//MIXZA; code name NEON//CUE, so targets, schemes, the package and the bundle ID keep `NeonCue`): a live backing-track player for **Mac + iPad** with a cyberpunk UI. One full-mix audio file per song (optionally with stems that play in its place, mutable live), a waveform timeline with up to 9 cue points, and jump-to-cue on keys `1`–`9` (Mac) or big touch pads (iPad). Original requirements and visual direction: `HANDOFF.md`, `design/neon-cue.fragment.html`. Stack rationale, live-performance rules, roadmap, risks: `docs/adr/0001-stack.md`; stems decision: `docs/adr/0002-stems.md`; link/YouTube import: `docs/adr/0003-link-import.md`.

**Requirement history:** HANDOFF.md says "no multi-track"; the user reversed that on 2026-12-02 (ADR 0002). Stems are optional per song. The full-mix file is still required: it drives the waveform and Auto BPM, and it is the fallback when stems are missing.

## Commands

```bash
xcodegen generate                                   # regenerate NeonCue.xcodeproj after editing project.yml (never hand-edit the .xcodeproj)
(cd Packages/NeonCueKit && swift test)              # all core tests (Swift Testing)
(cd Packages/NeonCueKit && swift test --filter ShowControllerTests)            # one suite
(cd Packages/NeonCueKit && swift test --filter "ShowControllerTests/cueJumpSeeksAndPlays")  # one test
xcodebuild -project NeonCue.xcodeproj -scheme NeonCue -destination 'platform=macOS' build
xcodebuild -project NeonCue.xcodeproj -scheme NeonCue -destination 'platform=iOS Simulator,id=<udid>' build   # iPad sim: use the UDID, names can fail to resolve
```

App icon (Mac + iPad sizes in `App/Assets.xcassets/AppIcon.appiconset`, from `design/app-icon-source.png`; uses the mark only, not the wordmark):

```bash
swiftc -O scripts/make-app-icon.swift -o build/make-app-icon && build/make-app-icon design/app-icon-source.png App/Assets.xcassets/AppIcon.appiconset
```

Demo library (4 synthesized songs with cues/BPM). The Mac app is sandboxed, so seed into its container while the app is quit:

```bash
swiftc -O scripts/seed-demo-library.swift -o build/seed-demo
build/seed-demo ~/Library/Containers/com.totoland.magicmusic/Data/Library/Application\ Support/NeonCue
```

Click-routing check on a real audio interface (macOS only; prints automated checks, then a 16 s listening test):

```bash
cd Packages/NeonCueKit && swift run -c release NeonCueHardwareCheck "<device name substring>" 3   # or 5, 7… or split
```

On-device AI stem model (146 MB, gitignored `Models/`; the app builds without it and AI SPLIT is hidden). Only Debug bundles it: the weights are for scientific use only, so Release sets `BUNDLE_AI_MODEL=NO`. Don't turn that on for a build that is sold or given away (`docs/app-store.md`):

```bash
~/.venvs/demucs/bin/python tools/coreml/convert_htdemucs.py && xcodegen generate
```

Spleeter (trial, `docs/adr/0004-spleeter.md`): MIT with its weights, so every configuration bundles it when `Models/Spleeter4.mlpackage` exists, and it wins over Demucs (`-useDemucs YES` switches back in Debug):

```bash
~/.venvs/demucs/bin/python tools/coreml/convert_spleeter.py && xcodegen generate
scripts/compare-stems.sh song.wav    # Spleeter and Demucs side by side
```

YouTube import (Mac only; ~124 MB yt-dlp folder build in gitignored `Vendor/`; without it the app builds and YouTube links are refused):

```bash
scripts/fetch-yt-dlp.sh            # latest, SHA-256 checked; or pass a version, e.g. 2026.11.23
```

Only Debug bundles it. Release sets `BUNDLE_YTDLP=NO`, so App Store archives never carry yt-dlp; pass `BUNDLE_YTDLP=YES` for a Developer ID build. Store checklist and archive commands: `docs/app-store.md`. A new required-reason API (file timestamps, disk space, boot time, UserDefaults) must be declared in `App/PrivacyInfo.xcprivacy`.

DEBUG-only launch args (see `App/DebugLaunchHooks.swift`) drive the UI into states for screenshots without tapping: `-debugEditMode`, `-debugMetronome`, `-debugOutputSheet`, `-debugCountInPlay`, `-debugZoom 8 -debugZoomAt 52`, `-debugSplitStems YES` (with `-debugEditMode`), `-debugStemLevels YES -debugStemGain 3`, `-debugFullMix YES` (with `-debugEditMode`), `-debugLinkSheet YES`, `-debugTranspose 2`, `-debugDemoSong YES` (empty library only), `-debugAbout YES`. `scripts/store-screenshots.sh` uses them for the 13" iPad store set. Headless checks that print and `exit(0)`: `-debugFetchLink <url>` (download only, prints `DEBUG FETCH OK/FAILED`), `-debugRunYTDLP " --version"` (Mac; the leading space stops UserDefaults reading `--version` as a key).

## Architecture

Two layers. Keep logic in the package so it stays testable without a UI.

- **`Packages/NeonCueKit`** (no SwiftUI): models, audio, analysis, storage, and the controller.
- **`App/`**: one multiplatform SwiftUI target (macOS 14 / iPadOS 17, `TARGETED_DEVICE_FAMILY=2`, no Catalyst). Views are thin; they read `ShowController` state and call its methods. Mac vs iPad layout is chosen in `RootView`. Sizing comes from `DeckMetrics` in `Theme.swift`.

### `ShowController` is the single source of truth

`@Observable @MainActor`. It owns the library, current/armed song, transport state, Stage Lock, settings, and output plan. It talks to audio only through the `PlaybackEngine` protocol. `AudioEnginePlayer` is the real implementation; tests inject a `FakeEngine`. A 20 ms ticker mirrors `currentTime` and count-in beat into observable state. `persist()` re-applies the click plan, then saves the library.

The live-safety rules are enforced **in the controller, not the views**. Preserve them when adding features:

- **Stage Lock** (on by default):
  - Blocked: seek, cue/song edits, reorder, delete.
  - Still allowed: cue pads, transport, metronome/count-in toggles, import.
  - View-only actions (e.g. zoom) must stay allowed while locked.
- **Selecting a song while playing** arms it as UP NEXT instead of cutting playback.
- **Count-in** plays only when starting from stop/pause, never on a jump while playing.
- **Output routing** can change only while stopped.
- **Stems:**
  - Mute/unmute and per-stem level (`setStemGain`, −24…+6 dB) are allowed under lock: live controls, Mac mute keys `Q`–`I`, level keys `⇧`/`⌥` + `Q`–`I` = ±1 dB (`nudgeStemGain`).
  - Attaching or deleting stems, and the STEMS / FULL MIX switch (`setPlaysFullMix`), need edit mode and playback stopped.
  - FULL MIX must never delete stems (users A/B with it); only `deleteStems()` does, behind a confirmation.
  - A missing stem file falls back to the full mix.
  - **AI SPLIT** (`splitStemsWithAI`) is setup: edit mode + stopped. While it runs, play and cue pads are refused (CPU saturation). Results attach by song ID.
- **Key change** (`setTranspose` / `nudgeTranspose`, `KeyRules`, `Song.transposeSemitones`, ±6): one `AVAudioUnitTimePitch` after a song bus, so the full mix and all stems shift together; tempo/cues/grid/click unchanged. Under Stage Lock only while stopped or paused (refused mid-song); in edit mode also while playing. Bypassed at 0. Export renders it too.
- **Mix export** (`renderMixForExport`, `MixExport.swift`): renders what plays now (stems with mutes + levels, else the full mix) offline with the same player → EQ `globalGain` → mixer graph, then encodes AAC. Read-only, so allowed under lock; refused while playing or splitting, and play is refused while it renders. Output rate is clamped to 44.1–48 kHz (AAC refuses 256 kbit/s at 22.05 kHz). A peak over full scale turns the whole file down instead of clipping. The app saves it with `fileExporter` (Mac needs `user-selected.read-write`) and `discardExport` deletes the temp folder.
- **Demo song** (`importDemoSong`, `DemoSong.swift`): a synthesized one-minute song with stems and cues for an empty library; append-only, allowed under lock. Keep it free of samples and third-party music.
- **Import from link** (`importFromLink`) is append-only like file import: allowed under lock and while playing; the new song is loaded only when nothing plays.

### Audio engine (`PlaybackEngine.swift`)

- **Music engine:** `AVAudioEngine` + `AVAudioPlayerNode.scheduleSegment`.
  - Cue jumps reschedule from any frame.
  - A `generation` token discards stale completion callbacks, so a cue jump never looks like "song ended".
- **Metronome/count-in engine:** a second `AVAudioEngine`, started on the same `mach_absolute_time` host-time stamp as the music (`play(at:)`).
  - Click events come from the pure `ClickScheduler` (`Metronome.swift`).
- **Click routing (`OutputRouting.swift`):**
  - `OutputRouter.plan(route:deviceChannels:)` builds per-engine `channelMap`s: with-music, split L/R, or pair 3–4+.
  - If the chosen outputs are unavailable, the click is **muted** (never moved onto the PA) and count-in is skipped.
  - On Mac, `setDeviceID` selects the interface; `AudioOutputInfo` enumerates Core Audio devices.
- **Stems:**
  - One player node per stem.
  - All stems are scheduled from the same song time and started on one host timestamp (`play(at:)`).
  - The longest file is the reference for `currentTime` and `onFinished`.
  - Mute sets node volume to 0 with a ~30 ms fade, so the node keeps playing and stays in sync.
  - Level: player → bypassed 1-band `AVAudioUnitEQ` (`globalGain`) → song bus, because node volume can't go above 1.
  - Song bus (`AVAudioMixerNode`) → `AVAudioUnitTimePitch` (key change, `transpose`) → main mixer. TimePitch measured at 0 ms latency, so clicks and the playhead stay aligned.
  - `trackMutes` / `trackGains` are in the order passed to `load(urls:)`.
- **Config changes:** configuration-change notifications re-apply routing. A 1 s echo guard avoids loops.

### AI stem separation (`StemSeparator.swift`, `DemucsSpectrogram.swift`)

- Demucs `htdemucs_6s` split in two: the network is Core ML (`tools/coreml/convert_htdemucs.py`); STFT/iSTFT, chunking, blending and normalization are a Swift port of `apply_model(shifts=0, overlap=0.25)`. Keep it numerically identical: validate against PyTorch (it matched at 84–106 dB SDR per stem).
- `CoreMLDemucsNetwork` runs **CPU only** on purpose: the GPU path was nondeterministic (~1 in 10 predictions differ). fp16/int8 variants were measured and rejected.
- Output is written per segment (float WAV), and the residual (mix − Σ stems) is folded into OTHER.
- `predict` runs inside `autoreleasepool`: Core ML's output buffers are autoreleased, and without a pool they lived until the split ended (5:18 song: peak 1.8 GB, growing). With it memory is flat: about 0.6 GB + ~1 MB per second of audio (5:18 → 0.93 GB peak).
- `StemSeparating` is the seam: tests inject `FakeSeparator` / `PassThroughNetwork`.
- The app bundles the model through a build-phase script (not a file reference) so clones without `Models/` still build.

### Link import (`LinkImport.swift`)

- `AudioLink.parse` (pure): YouTube single video (playlists/channels refused), Dropbox → `dl=1`, Google Drive → `drive.usercontent.google.com/download?…&confirm=t`, else a plain link.
- `AudioLinkDownloader` (seam: `AudioLinkDownloading`; tests inject `FakeLinkDownloader` or stub `URLProtocol`): `URLSession` download with progress; refuses non-2xx and `text/html`, validates with `AVAudioFile`, then hands off to `importFiles`.
- YouTube: `YTDLPAudioFetcher` (macOS only) runs the bundled yt-dlp as a `Process` (`bestaudio[ext=m4a]`, no ffmpeg), parses a custom progress template, cancel = `terminate()`. iPad has no YouTube path.
- **Sandbox:** only the yt-dlp *folder* build works (the single-file PyInstaller build dies on `semctl`). The `project.yml` build phase copies `Vendor/yt-dlp` into `Resources/yt-dlp`, signs each Mach-O in `_internal`, then signs the executable with `App/yt-dlp.entitlements` (sandbox + inherit + disable-library-validation). Keep that order if you touch it.

### Analysis

- **`WaveformAnalyzer`:** normalized max-abs peaks.
  - Time-based resolution: 100 buckets/s (min 1200, max 360k), cached as raw Float32 under `Peaks/<id>.v2.peaks`.
  - Older `<id>.peaks` caches (fixed 1200) are deleted and rebuilt on first load. Bump the file suffix if the format changes again.
- **`TimelineViewport`:** pure zoom/pan model (start, length, follow-playhead paging, zoom-aware snap tolerance).
  - Lives in `UIState.timeline` (view state, not show state), reset per song.
  - Zoom is allowed under Stage Lock. Under lock a waveform drag pans; in edit mode it scrubs.
  - Downsampled for drawing.
- **`TempoAnalyzer`:** produces `TempoEstimate` (bpm, downbeatOffset, beatsPerBar, confidence). Pipeline:
  1. 2-band onset flux
  2. autocorrelation with a 120 BPM prior
  3. whole-file fold refinement
  4. double-time guard
  5. downbeat from low-band (kick) energy
- **Using the estimate:** `Song.grid` exposes a `BarGrid`. New cues snap to the nearest downbeat.
- **Import:** tempo is applied automatically only when confidence ≥ 0.25.

### Persistence (`LibraryStore`)

- **Location:** `Application Support/NeonCue/`, containing `library.json`, `Audio/` (imported files are **copied** in, security-scoped), and `Peaks/`.
- **Format:** `LibraryDocument` is versioned Codable.
- **Adding fields:** new model fields must be **optional** so older `library.json` files still decode.

## Conventions

- Swift 6 strict concurrency. Audio callbacks hop back with `Task { @MainActor in … }`.
- Tests use Swift Testing (`@Suite`/`@Test`) in one file, `Tests/NeonCueKitTests/NeonCueKitTests.swift`.
  - Helpers synthesize WAVs and beat tracks (`makeWAV`, `makeBeatTrack`).
  - The real-engine count-in timing test measures wall-clock time, because parallel suites can stall the MainActor.
- iPad pads fire on **touch-down** while locked, via `InstantButtonStyle`.
- Status line (`StatusText.kind`): transport echoes (READY, PLAYING…) are hidden, confirmations fade after ~4 s, progress and problems stay (problems in magenta). Don't add a status just to restate what a control already shows.
- Cue auto names (`CUE n`) follow pad order (`CueRules.renumberingAutoNames`, also applied on load); typed names are never changed.
- Bar numbers below 1 (the pickup) are never shown: the readout shows "—", cue pads show only the time.
- Deck hierarchy (keep it when adding controls): the accent color is for PLAY and cue pads only; stem pads are neutral when on and magenta when muted; cyan is the waveform. View options (LEVELS) stay neutral.
- `DeckView` pins status + transport + footer below a scroll area. The waveform gives up height first (`DeckMetrics.squeeze`, down to 40 pt) so stems and cue pads fit; the area scrolls only when that isn't enough.
- Theme colors live in `Theme.swift`:

  | Use | Hex |
  |---|---|
  | Background | `#0c0c14` |
  | Accent | `#d9ff43` |
  | Waveform | `#3bd1e2` |
  | Played | `#bce735` |
  | Magenta | `#edaaff` |
