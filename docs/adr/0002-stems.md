# ADR 0002 — Per-song stems with live mute

- Status: Accepted (user decision, 2026-12-02)
- Supersedes: the "single file per song, no stems/multitrack" rule in HANDOFF.md and ADR 0001

## Context

The original brief removed multi-track playback. The user later asked about AI stem separation
(like Logic Pro's Stem Splitter) and chose to **play stems and mute them per song during the
show**, e.g. drop the guitar part when the guitarist plays live, or the vocal guide on a
night with a singer. A pre-rendered "minus-one" file can't be changed on stage, so stems need
to be a playback feature, not only a prep step.

## Decision

| Concern | Choice |
|---|---|
| Model | `Song.stems: [Stem]?` (optional → old libraries decode). The original full-mix file stays: waveform, Auto BPM, and the **fallback** when a stem file is missing. |
| Engine | One `AVAudioPlayerNode` per stem in the music engine. All stems are scheduled from the same song time and started on **one host timestamp**, so they stay sample-aligned through cue jumps and the count-in. The longest file is the playhead/end-of-song reference. |
| Mute | Node volume 0 with a ~30 ms fade. The node keeps playing, so un-mute is instant and sync never drifts. Mutes are saved per song. |
| Live rules | Stem mute is a performance control: allowed under Stage Lock (like metronome). Attaching/replacing/removing stems is setup: edit mode **and** stopped. |
| Validation | All-or-nothing attach, max 8 stems, each within ±2 s of the song length; otherwise nothing changes. |
| Controls | Mac keys `Q W E R T Y U I` (row under cue keys 1–9); iPad stem pads fire on touch-down when locked. |
| Separation | Out of the app for now: `scripts/split-stems.sh` runs **Demucs** (`htdemucs_6s`, MIT) locally (Apple GPU, CPU fallback); Logic's Stem Splitter or a producer's multitrack export work the same way. |
| Exact sum | Measured on a real 89 s song: raw Demucs stems sum to the mix with a −16.6 dB residual (no gain/offset error — model error). The script folds mix − Σ stems into OTHER (float WAV) → −72 dB, so "all stems on" sounds like the original. Trade-off: leftovers the model missed are muted with OTHER, not with their own part. |

## Rejected alternatives

- **Minus-one render only** (stems → one file): no live control, which is the point of the request.
- **In-app separation now (Core ML Demucs)**: model conversion (STFT/iSTFT), size (tens of MB), and
  minutes of compute per song — worth it only after the stem workflow proves itself on real songs.
- **Cloud APIs (LALAL.AI, Moises, AudioShake)**: uploads the user's songs and needs a network;
  the app is offline by design.

## Consequences / risks

| Risk | Mitigation |
|---|---|
| Separation artifacts (bleed, "watery" highs) audible on a PA | Listen before the show; `htdemucs_ft` / RoFormer models for vocals; stems are optional per song |
| More disk (N files per song) | Stems are per song and removable (FULL MIX) |
| Cue-jump latency on stem songs +30 ms (shared start timestamp) | Same lead as click sync; full-mix songs keep immediate start |
| Missing stem file at the gig | Falls back to the full mix with a status warning — never silent |
| Many stems = more disk reads | Streams from disk per node; ≤ 8 stems |

## Evolution path

1. ✅ Stems attach + live mute + Demucs script.
2. Per-stem level/pan, mute groups ("band plays guitar + keys"), stems routed to separate outputs
   (e.g. guide vocal to in-ears only, reusing the click routing).
3. Auto BPM / downbeat from the drums stem when present.
4. In-app separation on Mac (Core ML / MLX Demucs), then iPad.
