# ADR 0004 — Spleeter for AI SPLIT in store builds

- Status: Trial (branch `spleeter-trial`, 2027-01-01). Not decided: waits for a listening test.
- Related: ADR 0002 (stems, Demucs), `docs/app-store.md` (why the Demucs weights can't ship)

## Context

The Demucs weights are limited to scientific use, so Release builds have no AI SPLIT. Deezer's
Spleeter is MIT licensed, and its paper in the repository says the license covers the pretrained
models too. Deezer trained it on its own catalogue and doesn't publish which songs or on what terms.

## What the trial does

| Concern | Choice |
|---|---|
| Model | 4 stems (vocals, drums, bass, other) from Deezer's v1.4.0 release, SHA-256 checked. No guitar or piano stem. |
| Conversion | `tools/coreml/convert_spleeter.py`: four U-Nets, fp16, masks only. Reads the TensorFlow checkpoint itself. |
| Transform | `SpleeterSeparator`: Hann 4096/1024 STFT in Accelerate, ratio masks with exponent 2. |
| Seams | Blocks of 11.9 s overlap by 1.5 s on each side; the reference has hard seams. |
| Above 11 kHz | The network doesn't see it. Each stem keeps its average share of 8–11 kHz; the reference drops the range. |
| Sum | Masks sum to 1 in every bin, so all stems on = the original. |
| Compute | CPU only: two runs give identical files. |

## Measured

On GitHub's Apple M1 virtual machine (3 cores, 7 GB), release build, CPU only:

| | Spleeter | Demucs (ADR 0002 and `StemSeparator.swift`, other Macs) |
|---|---|---|
| Model in the app | 75 MB | 146 MB |
| 4-minute song | 18–19 s | about 1/6 of the song's length |
| Peak memory | 0.29 GB | about 0.6 GB + 1 MB per second of audio |
| Agreement with the original implementation | 45–51 dB per stem | 84–106 dB per stem |

Published quality (average SDR on MUSDB, Demucs README): Spleeter 5.9 dB, HT Demucs fine-tuned 9.0 dB.
Higher is cleaner, and the gap is easy to hear. Not measured: any real iPad, and Demucs side by side on the
same songs.

## Listen before deciding

`scripts/compare-stems.sh song.wav` splits a song with both models on a Mac that has them. In the app,
a Debug build with both uses Spleeter; launch it with `-useDemucs YES` for Demucs.
