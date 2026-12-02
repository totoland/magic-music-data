# NEON//CUE

Live backing-track player for **Mac + iPad**: one audio file per song, waveform timeline,
hot cues on keys 1–9 / big iPad pads, auto BPM + bar grid, metronome and count-in.

Stack and rationale: [docs/adr/0001-stack.md](docs/adr/0001-stack.md) · UI reference: [design/](design/)

## Screenshots (iPad, demo library)

| Performance (Stage Lock) | Edit mode (Auto BPM, bar grid) | Audio output & click routing |
|---|---|---|
| ![Performance mode](docs/screenshots/ipad-performance.png) | ![Edit mode](docs/screenshots/ipad-edit-mode.png) | ![Audio output sheet](docs/screenshots/ipad-audio-output.png) |

## Layout

| Path | What |
|---|---|
| `Packages/NeonCueKit` | Core logic (no UI): models, `ShowController`, AVAudioEngine player + click track, waveform, tempo/downbeat analyzer, JSON library store |
| `App/` | SwiftUI app (one multiplatform target: macOS 14+, iPadOS 17+) |
| `project.yml` | XcodeGen spec → `NeonCue.xcodeproj` (generated, don't hand-edit) |
| `scripts/seed-demo-library.swift` | Synthesises 4 demo tracks + `library.json` for trying the app |

## Build & test

```bash
brew install xcodegen          # once
xcodegen generate
(cd Packages/NeonCueKit && swift test)
xcodebuild -project NeonCue.xcodeproj -scheme NeonCue -destination 'platform=macOS' build
```

Run on Mac: open `NeonCue.xcodeproj` in Xcode → scheme **NeonCue** → *My Mac* or an iPad simulator.
For a real iPad, set your Development Team in Signing & Capabilities.

## Demo data

```bash
swiftc -O scripts/seed-demo-library.swift -o build/seed-demo
# Mac (sandboxed app; quit it first):
build/seed-demo ~/Library/Containers/com.magicmusic.neoncue/Data/Library/Application\ Support/NeonCue
```

## Controls

| Action | Mac | iPad |
|---|---|---|
| Jump to cue + play | `1`–`9` | tap pad (fires on touch-down) |
| Play / pause | `Space` | PLAY |
| Metronome on/off | `M` | CLICK |
| Count-in on/off | `C` | COUNT 4 |
| Stage Lock / Edit mode | `⌘L` | lock button |
| Import audio | `⌘O` or drop files | IMPORT |
| Auto BPM + bars | `⌘B` (edit mode) | AUTO BPM (edit mode) |
| Add cue (snaps to bar; when zoomed only if the playhead is within ~12 pt of a bar line) | `⌘K` (edit mode) | ADD CUE (edit mode) |
| Zoom waveform in / out / fit | `⌘=` / `⌘−` / `⌘0`, trackpad pinch, `⌘`/`⌥`+scroll | − / + / FIT, pinch |
| Scroll zoomed waveform | two-finger swipe, drag the overview strip | drag the overview strip (or the waveform under Stage Lock) |

Zoom goes down to a 4 s window (bars + beat lines show), works under Stage Lock (view-only), and pages to follow the playhead while playing.
| Audio output & click routing | `⇧⌘,` or click the OUTPUT footer | tap the OUTPUT footer |

## Click routing (keep the metronome off the PA)

| Route | Interface | Wiring |
|---|---|---|
| With music (1–2) | any | rehearsal / headphones only — footer warns `⚠ CLICK ON MAIN OUTS` |
| Split L/R | any 2-output | Out 1 (L) → PA (music, mono) · Out 2 (R) → in-ear (click) |
| Separate 3–4, 5–6 … | 4+ outputs | Out 1–2 → PA (music) · chosen pair → in-ear (click) |

If the chosen outputs disappear (interface unplugged), the click is **muted**, never moved onto the PA, and count-in is skipped so there's no silent gap.

### Hardware check (real interface)

```bash
cd Packages/NeonCueKit
swift run -c release NeonCueHardwareCheck                  # list output devices
swift run -c release NeonCueHardwareCheck "Scarlett" 3     # click → outs 3–4
swift run -c release NeonCueHardwareCheck "Scarlett" split # music L / click R
```

Reads back the channel maps from the hardware, checks count-in timing, then plays a 16 s
listening test: A) music only, B) click only, C) count-in + both — listen on each output.
