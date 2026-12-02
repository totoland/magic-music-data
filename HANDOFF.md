# Magic Music Data — Claude Code handoff

Prepared 2026-12-01 (Asia/Bangkok). The user explicitly requested transferring this conversation and its UI design to Claude Code on this Mac, in `/Users/totoland/git/magic-music-data`.

## Current task and scope

The user is planning an app for playing backing audio during live musical performances. They requested a UI design for **Mac and iPad**, with a **Cyberpunk** theme. A working, interactive design prototype has been made. The latest user request is to transfer this work to Claude Code; **the user has not yet requested implementing the production app**. Receive the handoff, inspect the design, acknowledge the requirements in Thai, and await their next direction. Do not treat this handoff as approval to choose a technology stack or build the entire app.

The folder was empty when the handoff was prepared. There is no existing application, repository history, dependency setup, Xcode project, or audio engine here.

## Explicit user requirements

- Platforms: Mac and iPad.
- Style: Cyberpunk (the user's words: “แบบดูเหมือน cyber puck theme”).
- **Do not support multiple audio tracks/stems per song.** The user explicitly removed this feature: “หลายแทร็กต่อเพลง ไม่ต้องมี”.
- Use one audio file per song as the current design assumption.
- A waveform **timeline with cue points** from which playback can start.
- **Shortcuts for starting playback at those points.** The user's words: “ผมอยากได้ให้มันมี timelab ที่เรามี shot cut ให้เริ่มจากจุดนั้นๆได้”. This was understood as timeline + cue markers + keyboard shortcuts.
- On Mac: visible key bindings for cues, initially keys 1–6.
- On iPad: large touch cue pads; the numbered pads also communicate cue identity.

## Prototype files

- `design/neon-cue.html`: standalone browser preview. Open locally to view the UI. Its preview wrapper uses the existing visualization runtime from allowed CDNs; the production app will not use that wrapper.
- `design/neon-cue.fragment.html`: editable source for both screen designs, with embedded CSS and JavaScript.

The prototype is named **NEON//CUE**. This is a proposed design name, not a user-approved app name. The user's project folder is `magic-music-data`.

The two designs are in a carousel, not two independent applications:

- **Mac · Control desk**: macOS title bar, setlist sidebar, current song, one waveform, cue markers, six keyboard cue buttons, transport, elapsed/remaining time, output status, next-song label.
- **iPad · Performance pads**: compact song picker, one waveform, larger cue pads in a 3×2 grid in landscape, larger transport controls, stage lock, and tablet frame. On narrow screens, the pads reflow into two columns.

The last preview interaction reported that **Mac · Control desk** was the visible variant. This only indicates which variant the user viewed; it is not final design approval.

## Visual direction

- Near-black base `#0c0c14`, dark purple secondary surfaces.
- Neon yellow/lime primary accent `#d9ff43` for active cue, play, and playback position.
- Cyan `#3bd1e2` waveform; played waveform portion is lime.
- Restrained purple/magenta detail and subtle glow.
- Large readable song title, monospaced time displays, clear key caps, generous performance controls.
- Readability during live performance should remain the priority.
- This is a product UI, not a decorative cyberpunk illustration.

## Demonstrated behavior (simulation only)

- Clicking a cue jumps the simulated timeline to its timestamp and starts simulated playback.
- Cue shortcuts 1–6 work when the app area has keyboard focus; Space toggles play/pause.
- Play/pause and stop/reset update the simulated transport.
- Stage lock protects timeline scrubbing, while cue pads remain active. Turning off lock enables timeline seeking.
- Selecting another demo song stops playback and selects that song. This is a prototype behavior, not a settled product decision for changing/queuing songs during a show.
- Timeline position, active cue, elapsed time, and remaining time update.
- The waveform, song names, BPM, keys, durations, output status, offline status, and filenames are **demonstration data**, not real imported files or detected hardware.
- There is **no real audio playback, import workflow, waveform decoding, device routing, marker editing/dragging, persistence backend, or MIDI integration**.
- UI-specific state storage and optional appearance tweaks use host APIs guarded for standalone operation.

Demo cue locations for the first song:

| Shortcut | Cue | Timestamp |
|---|---|---|
| 1 | Intro | 00:00 |
| 2 | Verse | 00:18 |
| 3 | Chorus | 00:52 |
| 4 | Bridge | 01:40 |
| 5 | Solo | 02:10 |
| 6 | Outro | 03:08 |

## Earlier suggested product scope (not all explicitly approved)

The previous assistant suggested library/import, setlists, playback transport, audio output selection, timeline waveform zoom, named/colored cue markers with editable timestamps and shortcuts, automatic saving, offline operation, and stage lock. These are design proposals, not confirmed implementation requirements.

Looping, MIDI/footswitch control, count-in/metronome, key/tempo changes, quantized jumps, lyrics/chords, and cloud sync were discussed only as possible later features. Multi-track playback should stay excluded unless the user changes the requirement.

## Open decisions

- Native SwiftUI app shared across macOS/iPadOS versus another stack: not chosen.
- Production audio engine and deployment targets: not chosen.
- Whether live cue jumps should be immediate or quantized: current mock uses immediate jumps, but the user has not explicitly chosen a timing policy.
- Shortcut customization, edit-cue UI, import formats, setlist persistence, and external audio interface behavior need definition when implementation is requested.
- Selecting/arming the next song should be distinguished from starting it; the existing mock switches songs immediately on selection and is not a finished live-show interaction model.

## Validation already performed

- Opened and visually inspected Mac and iPad previews in a browser.
- Verified cue jump, active-cue selection, pause, stop/reset, unlocked scrubbing, and Space shortcut in the prototype.
- Checked both designs at 320px width for horizontal element overflow; none detected.
- JavaScript syntax checked with Node.
- No production audio behavior has been tested because no audio engine exists yet.

## User communication

Continue in Thai. The user prefers direct action and concise updates. Preserve the explicit removal of multi-track support. If asked to implement, use this handoff and the actual source as references; do not claim the mockup is a functional music player.
