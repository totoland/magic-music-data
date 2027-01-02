#!/usr/bin/env bash
# AI stem separation for NEON//CUE with Demucs (Meta), run locally on the Mac.
# Demucs' code is MIT, but its author says the trained weights are for research only: use this for
# your own tests, never for stems or builds you sell. The app itself uses other models (ADR 0004).
#
#   scripts/split-stems.sh "<song.wav|mp3|m4a|flac>" [model] [output dir]
#
# model (default htdemucs_6s):
#   htdemucs_6s  vocals, drums, bass, guitar, piano, other (6 stems)
#   htdemucs     vocals, drums, bass, other                 (4 stems)
#   htdemucs_ft  same 4 stems, fine-tuned: cleaner, ~4x slower
#
# Then in NEON//CUE: select the song → unlock (⌘L) → STEMS… → select all the files in the
# folder this prints. Stems come out the same length as the input, so they line up exactly.
#
# One-time setup (downloads PyTorch, roughly 1–2 GB; the model weights download on first run):
#   python3.11 -m venv ~/.venvs/demucs && ~/.venvs/demucs/bin/pip install demucs soundfile
# This script uses ~/.venvs/demucs if it exists, else the system python3.
# Uses the Apple GPU (mps) when available, falling back to cpu if it fails; force with
# DEMUCS_DEVICE=cpu|mps. (89 s song: ~14 s on mps, ~30 s on cpu, M-series Mac.)
# Set NO_OPEN=1 to skip revealing the stems folder in Finder.
set -euo pipefail

input="${1:?usage: $0 <audio file> [model] [output dir]}"
model="${2:-htdemucs_6s}"
out="${3:-$HOME/Music/NeonCue Stems}"
device="${DEMUCS_DEVICE:-auto}"

[[ -f "$input" ]] || { echo "✘ No such file: $input" >&2; exit 1; }

python="python3"
[[ -x "$HOME/.venvs/demucs/bin/python" ]] && python="$HOME/.venvs/demucs/bin/python"

if ! "$python" -c "import demucs" 2>/dev/null; then
    cat >&2 <<'EOF'
✘ Demucs is not installed. One-time setup (downloads PyTorch, roughly 1–2 GB):
    python3.11 -m venv ~/.venvs/demucs && ~/.venvs/demucs/bin/pip install demucs soundfile
EOF
    exit 1
fi

if [[ "$device" == "auto" ]]; then
    device=cpu
    "$python" -c "import sys, torch; sys.exit(0 if torch.backends.mps.is_available() else 1)" 2>/dev/null && device=mps
fi

echo "Separating with $model on $device → $out"
if ! "$python" -m demucs -n "$model" -d "$device" -o "$out" "$input"; then
    [[ "$device" == "cpu" ]] && exit 1
    echo "GPU ($device) failed — retrying on cpu"
    "$python" -m demucs -n "$model" -d cpu -o "$out" "$input"
fi

name="$(basename "${input%.*}")"
folder="$out/$model/$name"

# Demucs stems don't sum back to the mix exactly (≈ -16 dB residual on a real song), so with
# every stem on the band would hear a slightly different track. Fold the residual
# (mix − Σ stems) into other.wav, written as float so it can't clip: all stems on = the
# original. The cost: whatever the model missed (e.g. a bit of vocal) lives in OTHER, so it
# is muted with OTHER rather than with its own part. RESIDUAL=0 keeps the raw model output.
if [[ "${RESIDUAL:-1}" == "1" && -f "$folder/other.wav" ]]; then
    if command -v ffmpeg >/dev/null; then
        tmp="$(mktemp -d)"
        ffmpeg -loglevel error -y -i "$input" -ar 44100 -ac 2 -c:a pcm_f32le "$tmp/mix.wav"
        "$python" -I - "$folder" "$tmp/mix.wav" <<'PY'
import glob, os, sys
import numpy as np
import soundfile as sf

folder, mix_path = sys.argv[1], sys.argv[2]
mix, _ = sf.read(mix_path, dtype="float32", always_2d=True)
stems = {p: sf.read(p, dtype="float32", always_2d=True) for p in sorted(glob.glob(os.path.join(folder, "*.wav")))}
n = min([len(mix)] + [len(y) for y, _ in stems.values()])
residual = mix[:n] - sum(y[:n] for y, _ in stems.values())
other_path = os.path.join(folder, "other.wav")
other, rate = stems[other_path]
other = other.copy()
other[:n] += residual
sf.write(other_path, other, rate, subtype="FLOAT")
rms = lambda a: float(np.sqrt(np.mean(np.square(a)))) + 1e-12
print(f"Residual {20 * np.log10(rms(residual) / rms(mix[:n])):+.1f} dB folded into other.wav → stems sum to the original.")
PY
        rm -rf "$tmp"
    else
        echo "(ffmpeg not found: stems left as the model produced them)"
    fi
fi

echo
echo "✔ Stems: $folder"
ls -1 "$folder"
echo "Next: NEON//CUE → unlock (⌘L) → STEMS… → select all files above."
[[ -z "${NO_OPEN:-}" ]] && command -v open >/dev/null && open "$folder" || true
