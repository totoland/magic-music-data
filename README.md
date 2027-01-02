# MIXZA

_Code name NEON//CUE: the Xcode target, scheme, package and bundle ID keep `NeonCue`._

Live backing-track player for **Mac + iPad**: one audio file per song (optionally split into
stems you can mute live), waveform timeline with zoom, hot cues on keys 1–9 / big iPad pads,
auto BPM + bar grid, metronome and count-in.

Stack and rationale: [docs/adr/0001-stack.md](docs/adr/0001-stack.md) · Stems: [docs/adr/0002-stems.md](docs/adr/0002-stems.md) · Link import: [docs/adr/0003-link-import.md](docs/adr/0003-link-import.md) · UI reference: [design/](design/)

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
| `scripts/seed-demo-library.swift` | Synthesises 4 demo tracks + `library.json` (song 1 also ships as drums/bass/keys stems) |
| `scripts/split-stems.sh` | AI stem separation with the Demucs CLI, locally on the Mac |
| `scripts/fetch-yt-dlp.sh` | Downloads + checksum-verifies the yt-dlp folder build into `Vendor/yt-dlp/` (gitignored) for YouTube import on Mac |
| `tools/coreml/convert_*.py` | Convert the two Core ML models behind in-app AI SPLIT (`Models/`, gitignored) |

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
build/seed-demo ~/Library/Containers/com.totoland.magicmusic/Data/Library/Application\ Support/NeonCue
```

## Controls

| Action | Mac | iPad |
|---|---|---|
| Jump to cue + play | `1`–`9` | tap pad (fires on touch-down) |
| Play / pause | `Space` | PLAY |
| Mute / unmute stem 1–8 | `Q` `W` `E` `R` `T` `Y` `U` `I` | tap stem pad (fires on touch-down) |
| Export mix as M4A | `⌘E` or EXPORT (stem strip) | EXPORT (stem strip) → Files |
| Stem level (−24 … +6 dB) | `⇧Q`…`⇧I` +1 dB, `⌥Q`…`⌥I` −1 dB (LEVELS can stay hidden); or LEVELS → slider, ↺ = 0 dB | LEVELS → slider or − / +, ↺ = 0 dB |
| Key − / + (one semitone, ±6; stems included) | `⌥⌘↓` / `⌥⌘↑`, `⌥⌘0` = original, or KEY − / + | KEY − / + ; double-tap the key = original |
| Metronome on/off | `M` | CLICK |
| Count-in on/off | `C` | COUNT 4 |
| Stage Lock / Edit mode | `⌘L` | lock button |
| Import audio | `⌘O`, IMPORT → Audio Files…, or drop files | IMPORT → Audio Files… |
| Import from link | `⇧⌘O` or IMPORT → From Link… | IMPORT → From Link… |
| Auto BPM + bars | `⌘B` (edit mode) | AUTO BPM (edit mode) |
| Add cue (snaps to bar; when zoomed only if the playhead is within ~12 pt of a bar line) | `⌘K` (edit mode) | ADD CUE (edit mode) |
| Zoom waveform in / out / fit | `⌘=` / `⌘−` / `⌘0`, trackpad pinch, `⌘`/`⌥`+scroll | − / + / FIT, pinch |
| Scroll zoomed waveform | two-finger swipe, drag the overview strip | drag the overview strip (or the waveform under Stage Lock) |
| Audio output & click routing | `⇧⌘,` or click the OUTPUT footer | tap the OUTPUT footer |

Zoom goes down to a 4 s window (bars + beat lines show), works under Stage Lock (view-only), and pages to follow the playhead while playing.

## Stems (mute parts live)

A song can carry up to 8 stems that play **instead of** its full-mix file, sample-aligned, each
mutable live (also under Stage Lock); mutes are saved per song. The full mix stays for the
waveform, Auto BPM, and as the fallback if a stem file goes missing.

**In the app:** select the song → unlock (`⌘L`) → **AI SPLIT** (once per song; the stems are saved). The song is split on the device
into 6 stems (vocals, drums, bass, guitar, piano, other) by two MIT-licensed models from
[ZFTurbo](https://github.com/ZFTurbo/Music-Source-Separation-Training) converted to Core ML: MVSep Mega 53,
and SC-Former Small for the drums ([why](docs/adr/0004-stem-model.md)). A 3-minute song takes about 2 minutes on an M3 MacBook; playback is blocked
until it finishes or you press CANCEL. All stems on = the original mix.

The models (175 MB) aren't in git. Download the weights (1.4 GB and 40 MB; commands at the top of each
script), convert them once, then regenerate the project:

```bash
python3.11 -m venv ~/.venvs/coreml && ~/.venvs/coreml/bin/pip install torch coremltools pyyaml
~/.venvs/coreml/bin/python tools/coreml/convert_mega53.py     # → Models/Mega53Stems.mlpackage
~/.venvs/coreml/bin/python tools/coreml/convert_scformer.py   # → Models/SCFormerDrums.mlpackage
xcodegen generate
```

Without both the app still builds; AI SPLIT is disabled.

**Outside the app** (other models, or stems from elsewhere):

1. Make stems — Demucs CLI, runs locally (its weights are for research only: not for anything you sell):
   ```bash
   python3.11 -m venv ~/.venvs/demucs && ~/.venvs/demucs/bin/pip install demucs soundfile   # once, ~1 GB (needs ffmpeg: brew install ffmpeg)
   scripts/split-stems.sh "Night Runner.wav"              # 6 stems: vocals drums bass guitar piano other
   scripts/split-stems.sh "Night Runner.wav" htdemucs_ft  # 4 stems, cleaner, slower
   ```
   Uses the Apple GPU when available (an 89 s song: ~14 s on an M-series GPU, ~30 s on CPU).
   Demucs stems alone don't sum back to the mix exactly (≈ −16 dB residual on a real song); the
   script folds that residual into `other.wav`, so **all stems on = the original** (−72 dB).
   `RESIDUAL=0` keeps the raw model output.
   Logic Pro's Stem Splitter exports or a producer's multitrack bounce work too (same length as the song).
2. In the app: select the song → unlock (`⌘L`) → **STEMS…** → select all stem files at once.
   Names are read from file names (`vocals.wav`, `Song - Guitar.wav` → VOCALS, GUITAR).
3. **STEMS | FULL MIX** switches what plays without deleting anything (A/B with the original,
   then back, no new split). **⋯ → Delete Stems…** removes them for good. Both need playback stopped.

**Levels:** **LEVELS** (stem strip header) opens a slider under each stem; the value shows on the
stem pad. ↺ next to a slider puts that stem back to 0 dB, **0 dB ALL** resets every stem. iPad adds
− / + for exact 1 dB steps; on Mac, ⇧ + the stem's mute key raises it 1 dB and ⌥ + the key lowers
it, without opening LEVELS. Works live and under Stage Lock; saved per song. Boost tops out at
+6 dB: past that the summed mix clips, so turn the other stems down instead.

**Key change:** **KEY − / +** next to BPM moves the whole song one semitone per tap, up to ±6: the
full mix, or every stem together (they are shifted as one sum, so they stay in phase). Tempo,
cues, the bar grid and the click are unchanged. The key shows what you'll hear (`F♯m` +2 → `G♯m +2`,
in magenta so a changed key is never a surprise); double-tap it for the original. Saved per song,
and EXPORT renders it too (`Night Runner (key +2).m4a`). Under Stage Lock it works only while
stopped or paused, because a stray tap mid-song would put the band in the wrong key; in edit mode
it also works while playing, to audition. Beyond ±3 semitones time-stretch artifacts get audible,
especially on drums and vocals.

**Reading the pads:** a stem that is on is plain; a muted one turns magenta, so the exception is
what stands out. A level other than 0 dB stays on the pad even with LEVELS hidden (boost in the
accent color). Cue pads carry the accent number and fill the row.

**Export the mix:** **EXPORT** (stem strip header, Mac `⌘E` / File → Export Mix as M4A…) saves what
the stems play right now, mutes and levels included, as one M4A (AAC 256 kbit/s, 44.1–48 kHz):
mute VOCALS and you get a minus-one track for rehearsal or the band. The file is named after what
was left out (`Night Runner (no VOCALS).m4a`). If boosted stems would clip, the whole file is
turned down just enough (the status line says by how much). A song on FULL MIX exports the full
mix. Needs playback stopped; works under Stage Lock. No MP3: Apple ships no MP3 encoder.

Listen to AI-separated stems through a real PA before a show — artifacts are more audible there.

## Import from a link

Paste a link into **Import from Link** (IMPORT → From Link…, or `⇧⌘O` on Mac). The audio
is downloaded, copied into the library like a normal import (then waveform + Auto BPM), so the
show stays offline. Allowed under Stage Lock; it never cuts the song that's playing.

| Source | Mac | iPad |
|---|---|---|
| Direct link to an audio file (`.wav`, `.mp3`, `.m4a`…) | ✓ | ✓ |
| Dropbox share link | ✓ | ✓ |
| Google Drive (shared as "Anyone with the link") | ✓ | ✓ |
| YouTube video (one video, not a playlist) | ✓ when the build bundles yt-dlp | — |

Both apps also accept audio from **Open in… / Share** (Files, Mail, AirDrop, Finder's Open With).

YouTube import needs [yt-dlp](https://github.com/yt-dlp/yt-dlp) inside the Mac app. It isn't in git:

```bash
scripts/fetch-yt-dlp.sh          # latest release → Vendor/yt-dlp (SHA-256 checked); or pass a version
xcodebuild -project NeonCue.xcodeproj -scheme NeonCue -destination 'platform=macOS' build
```

Re-run it when YouTube downloads start failing (yt-dlp tracks YouTube changes). **Only import audio
you own or are licensed to use** — YouTube's terms don't allow downloading other people's videos,
and App Store builds can't include yt-dlp (guideline 5.2.3): only Debug bundles it; Release leaves it
out unless you pass `BUNDLE_YTDLP=YES` for a Developer ID build. Prefer the original
WAV via Dropbox/Drive for the show; YouTube audio is lossy AAC.

## App Store

Release builds are store-ready (privacy manifest, export compliance, no yt-dlp, model credits).
Checklist, archive commands and App Review notes: [`docs/app-store.md`](docs/app-store.md).
Privacy policy to publish: [`docs/privacy-policy.md`](docs/privacy-policy.md).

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
