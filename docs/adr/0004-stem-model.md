# ADR 0004 — AI SPLIT models we may sell

- Status: Accepted (user decision, 2027-01-02)
- Supersedes: the Demucs choice in [ADR 0002](0002-stems.md)

## Context

AI SPLIT is meant to earn money (ads or a paid unlock). Demucs' **code** is MIT, but its author says
the trained **weights** are not covered and are for research only, so no build that earns money may
carry them.

## Decision

| Stem | Model | Why |
|---|---|---|
| Vocals, bass, guitar, piano | **MVSep Mega 53** (ZFTurbo), 4 of its 53 stems | Blind test by the user against Demucs, 4 songs each: piano 4 wins; guitar 4 ties; vocals 3 ties, 1 loss; bass (later round) 1 win, 1 tie, 2 losses |
| Drums | **SC-Former Small**, MUSDB18-only variant (ZFTurbo) | Mega 53 loses the drums in dense rock mixes (4 of 7 songs, 22–32 dB too quiet), with the original code too; longer segments and lower input level don't help. Blind test on those 4 songs: 2 wins, 2 losses |
| Other | mix − Σ stems | All stems on = the original. Blind test: 4 ties, both bleed |

Both networks get the same 5 s segments (50 % overlap, Hann blend), so they share one loop.

| Concern | Measured (MacBook, M3) |
|---|---|
| Drums vs Demucs, 7 songs | Level within 2 dB, correlation 0.95–0.99 |
| App vs original PyTorch code, 40 s | vocals 90, drums 111, bass 101, guitar 68, piano 78 dB SDR |
| Size | 147 + 28 MB (fp16 storage, fp32 arithmetic) |
| Speed, memory | 3:00 song: 2 min 6 s and 1.22 GB peak on the GPU, with other work running on the Mac. The whole app peaked at 1.35 GB while splitting a 3:44 song. 40 s clip: GPU 26–29 s, 1.16 GB; CPU 67 s, 0.73 GB. GPU repeats are bit-identical, and the CPU matches the GPU to 103+ dB |
| Not measured yet | iPad speed and memory; whether SC-Former's bass beats Mega 53's |

## License notes (not legal advice)

- Mega 53: MIT. The author [confirmed](https://github.com/ZFTurbo/Music-Source-Separation-Training/issues/245)
  that bundling in a paid app, converting and redistributing are allowed, but does not own all the
  training audio and gives no warranty.
- SC-Former Small: MIT on [release v1.0.24](https://github.com/ZFTurbo/Music-Source-Separation-Training/releases/tag/v1.0.24).
  Trained on MUSDB18-HQ, which is offered for education. The other variant adds MoisesDB (non-commercial): not used.
- Duty: ship the MIT notice and credit ZFTurbo (`App/Credits.html`, `App/Settings.bundle`).
- **Open question:** may a model trained on such songs be used commercially? It doesn't depend on ads
  vs paid. Settle it before launch.

## Rejected

| Option | Reason |
|---|---|
| Demucs | Weights are research-only |
| Mega 53 alone | Missing drums |
| SCNet XL, SCNet Masked Small | 4.8–8.9 GB of memory; license of that file not confirmed |
| BS-Roformer-SW, DeFormer | No license; CC BY-NC |
| Training our own | Fewer than 50 songs available; last resort |

## Risks and next steps

| Risk | Mitigation |
|---|---|
| Training-data claim | `StemSeparating` is the seam: a licensed SDK (LALAL.AI) can replace both models |
| Slower than Demucs | One split per song, saved; next: split on a background queue, or offer a fast 4-stem mode |
| Memory on small iPads | Measure on a real iPad before release; hide AI SPLIT below 3 GB of RAM if needed |
