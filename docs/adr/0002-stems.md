# ADR 0002 — Per-song stems with live mute

- Status: Accepted (user decision, 2026-12-02). The separation model below (Demucs) was replaced on
  2027-01-02 by [ADR 0004](0004-stem-model.md): its weights can't be used commercially.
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
| Key change (added 2026-12-14) | `Song.transposeSemitones` (optional, ±6). All tracks → song bus → one `AVAudioUnitTimePitch` → main mixer, so stems are shifted as one sum (phase-coherent, one unit of CPU) rather than per stem. Measured offline: 0 ms latency, 440 Hz → 493.5 (+2) / 370.0 (−3). Under Stage Lock only while stopped or paused; in edit mode also while playing. Export renders it. |
| Level (added 2026-12-05) | Per stem −24…+6 dB on a bypassed 1-band `AVAudioUnitEQ` (`globalGain`) after each player, since node volume can't exceed 1. Live, allowed under Stage Lock, saved per song (`Stem.gainDB`, optional). Measured exact (+6.00 / −24.00 dB) in an offline render. |
| Full mix (changed 2026-12-05) | STEMS / FULL MIX is a switch (`Song.playsFullMix`, optional) that keeps the stem files, mutes and levels. It used to delete the stems, so A/B against the original meant splitting again (user report). Deleting is now a separate, confirmed action. |
| Live rules | Stem mute and level are performance controls: allowed under Stage Lock (like metronome). Attaching/replacing/deleting stems and the STEMS / FULL MIX switch are setup: edit mode **and** stopped. |
| Validation | All-or-nothing attach, max 8 stems, each within ±2 s of the song length; otherwise nothing changes. |
| Controls | Mac keys `Q W E R T Y U I` (row under cue keys 1–9) mute; `⇧` + key raises that stem 1 dB, `⌥` + key lowers it 1 dB (added 2026-12-05); iPad stem pads fire on touch-down when locked. |
| Separation | **In the app (AI SPLIT, edit mode, stopped)** on Mac and iPad: two models converted to Core ML, see [ADR 0004](0004-stem-model.md). Alternatives that attach the same way: `scripts/split-stems.sh` (Demucs CLI), Logic's Stem Splitter, a producer's multitrack export. |
| Exact sum | Measured on a real 89 s song: raw Demucs stems sum to the mix with a −16.6 dB residual (no gain/offset error — model error). The script folds mix − Σ stems into OTHER (float WAV) → −72 dB, so "all stems on" sounds like the original. Trade-off: leftovers the model missed are muted with OTHER, not with their own part. |

## In-app separation (added 2026-12-02, user choice "B"; model superseded by ADR 0004)

The user expected STEMS to split the song itself, so the model ships inside the app.

| Concern | Choice |
|---|---|
| Model split | Only the neural network is Core ML (`tools/coreml/convert_htdemucs.py`). STFT/iSTFT, 7.8 s chunking with 25 % overlap, triangular blending and track normalization are Swift + Accelerate (`DemucsSpectrogram`, `DemucsSeparator`), a line-by-line port of `demucs.apply.apply_model(shifts=0)`. torch.stft and complex tensors don't convert cleanly. |
| Accuracy | Swift pipeline vs PyTorch on a real song: **84–106 dB SDR per stem** (numerically identical). All stems sum to the mix at −146 dB after the residual fold. |
| Precision | **fp32, 146 MB.** fp16 measured ~53 dB vs PyTorch on GPU but ~16 dB on the Neural Engine (piano −4 dB); int8 weights 5–34 dB. |
| Compute | **CPU only.** On the GPU about 1 prediction in 10 returned a different time-branch output for the same input (20–45 dB vs other runs, Core ML/MPS on macOS 26), so a song would split differently each time. CPU is deterministic; ~2× slower. |
| Speed | 89 s song: **15 s** on an M-series Mac CPU. |
| Live rules | Setup work: edit mode + stopped. Play and cue pads are refused while it runs (CPU saturation would risk dropouts); CANCEL stops between segments. Results attach by song ID through the normal stem import, so switching songs meanwhile can't misattach. |
| Packaging | `Models/` is gitignored. A build phase compiles `Models/HTDemucs6s.mlpackage` into the app when present; without it the app builds and AI SPLIT is disabled with a hint. |

## Rejected alternatives

- **Minus-one render only** (stems → one file): no live control, which is the point of the request.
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
| App size +146 MB (model) | Gitignored + optional at build time; download-on-demand is the next step |
| Long songs on iPad: decoded mix held in memory (~100 MB per 5 min) | Outputs stream to disk per segment; only the input is held |

## Evolution path

1. ✅ Stems attach + live mute + Demucs script.
2. ✅ Per-stem level (−24…+6 dB). Next: pan, mute groups ("band plays guitar + keys"), stems routed to separate outputs
   (e.g. guide vocal to in-ears only, reusing the click routing).
3. Auto BPM / downbeat from the drums stem when present.
4. ✅ In-app separation on Mac + iPad (Core ML Demucs, CPU).
5. Smaller/faster model: fix or work around the GPU nondeterminism (then ~2× faster), try
   `htdemucs_ft` (4 stems, cleaner) or a RoFormer vocal model; download-on-demand instead of
   bundling 146 MB.
