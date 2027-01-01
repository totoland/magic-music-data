#!/usr/bin/env bash
# Splits one song with Spleeter and with Demucs, so you can compare them by ear on this Mac.
#
#   scripts/compare-stems.sh "song.wav"     → build/compare/<song>/{spleeter,demucs}/*.wav
#
# Each folder also gets no-vocals.wav (the song minus its vocal stem). Needs both models in Models/:
# tools/coreml/convert_spleeter.py and tools/coreml/convert_htdemucs.py. Demucs is for listening
# only: its weights can't ship in a product (docs/app-store.md).
set -euo pipefail
input="$(cd "$(dirname "${1:?usage: $0 <audio file>}")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")/.."
name="$(basename "${input%.*}")"
out="$PWD/build/compare/$name"
mkdir -p "$out"

(cd Packages/NeonCueKit && swift build -c release --product NeonCueStemSplit >/dev/null)
split=Packages/NeonCueKit/.build/release/NeonCueStemSplit
for pair in Spleeter4:spleeter HTDemucs6s:demucs; do
  model="Models/${pair%%:*}.mlpackage" folder="$out/${pair##*:}"
  if [[ ! -d "$model" ]]; then echo "✘ $model is missing, skipped" >&2; continue; fi
  "$split" "$model" "$input" "$folder" --no-vocals
done
command -v open >/dev/null && open "$out"
