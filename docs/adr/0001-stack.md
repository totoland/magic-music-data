# ADR 0001 — Technology stack for NEON//CUE

- Status: Accepted (user delegated the choice, 2026-12-01)
- Scope: Mac + iPad live backing-track player, one audio file per song

## Decision

| Concern | Choice | Why |
|---|---|---|
| Language / UI | **Swift 6 + SwiftUI**, one multiplatform app target | Native on both Mac and iPad from one codebase; no web runtime in the audio path |
| Minimum OS | **macOS 14 / iPadOS 17** | `@Observable`, `onKeyPress`, modern `Canvas`; still covers most gig machines |
| Audio | **AVAudioEngine + AVAudioPlayerNode** (`scheduleSegment`) | Sample-accurate jumps from any frame; room to add quantized jumps, crossfades, output routing later without rewriting |
| Core logic | Local Swift package **`NeonCueKit`** | Models, audio, waveform, and storage are unit-testable with `swift test` without launching a UI |
| Waveform | Peaks precomputed off the main thread, cached to disk, drawn with SwiftUI `Canvas` | Instant redraw while playing; decoding happens once per import |
| Storage | **Codable JSON** library + audio files **copied into the app container** | Offline by design: no dangling bookmarks or missing external drives during a show; human-readable and easy to back up |
| Project | **XcodeGen** (`project.yml`) | Reproducible project file, clean diffs, CI-friendly |
| iPad audio | `AVAudioSession.playback` + background audio mode | Ignores the silent switch; keeps playing if the screen locks |

## Live-performance rules baked in

- ~~**Single file per song.** No stems/multitrack.~~ Superseded 2026-12-02 by [ADR 0002](0002-stems.md): optional per-song stems with live mute; the full-mix file remains.
- **Cue jump = immediate** (matches the prototype). Quantized jumps are a later option on the same engine.
- **Stage Lock on by default**: cue pads + transport work; seeking, cue editing, song editing, reorder and delete are blocked. Import stays allowed (append-only, never touches playback).
- **Selecting a song while playing arms it as UP NEXT** instead of cutting the current song. While stopped/paused it loads immediately.
- Mac shortcuts: `1`–`9` jump to cue and play, `Space` play/pause. Same shortcuts work on iPad with a hardware keyboard.
- **Auto BPM + bar grid**: offline onset analysis (2-band log-energy flux → autocorrelation with a 120 BPM prior → whole-file fold refinement → kick-energy downbeat). Runs on import and via AUTO BPM; ÷2 / ×2 and "BAR 1 HERE" fix octave/downbeat mistakes. New cues snap to the nearest bar.
- **Metronome + count-in**: second `AVAudioPlayerNode` with synthesised clicks, started on the same host-time stamp as the music (sample-aligned). Count-in = one bar at song tempo (120 BPM fallback), only when starting from stop/pause — never on a jump while playing.

## Rejected alternatives

- **Flutter / React Native / Electron**: extra audio bridging layer and latency risk; Mac + iPad only, so cross-platform reach buys nothing.
- **AVAudioPlayer**: simpler, but `currentTime` seeking is less precise and offers no path to quantize/crossfade/routing.
- **SwiftData**: fine, but harder to inspect/back up than plain JSON for a small library; migration overhead not justified yet.

## Evolution path

1. **MVP (now)**: import, setlist, waveform, cues 1–9, transport, Stage Lock, persistence.
2. **Stage hardening**: ✅ output device picker (Mac) + click on separate outputs (split L/R or pair 3–4+; two engines with `channelMap`, mute-on-unavailable). Next: quantized jumps (bar grid exists), MIDI/footswitch via CoreMIDI.
3. **Show tooling**: ✅ waveform zoom (100 peaks/s cache, 1×→4 s window, pinch/⌘-scroll/⌘=, overview strip, follow-playhead paging, zoom-aware cue snapping). Next: drag-to-move cues, multiple setlists, iCloud Drive export/import of a show bundle.

## Risks

| Risk | Mitigation |
|---|---|
| Audible gap on cue jump (stop → reschedule) | Measured gap is a few ms; next step is a two-node A/B crossfade |
| Large WAV files fill iPad storage | Show file size on import; allow delete; AAC/M4A support |
| Sandboxed import fails silently | Security-scoped access wrapped with explicit error status in UI |
| Metronome leaks to the PA | Click on its own engine + channel map (split L/R or 3–4+); unavailable route mutes the click; footer warns when click shares main outs |
| Two engines drift apart | Same device clock; both nodes start on one host-time stamp; reverified per start |
| Auto BPM wrong on rubato / half-time material | Confidence shown in status; ÷2 / ×2 / manual BPM / BAR 1 HERE overrides |
