#!/usr/bin/env bash
# Fetches the official yt-dlp macOS build into Vendor/yt-dlp/ (gitignored) for YouTube import.
# Uses the folder build (yt-dlp_macos.zip): the single-file yt-dlp_macos can't start inside the
# App Sandbox (its PyInstaller loader needs SysV semaphores). Mac builds bundle the folder into
# Contents/Resources/yt-dlp when present; without it YouTube import is hidden
# and link import (Dropbox, Google Drive, direct files) still works. Leave it out of App Store
# builds: Apple rejects apps that download from YouTube.
#
#   scripts/fetch-yt-dlp.sh            # latest release
#   scripts/fetch-yt-dlp.sh 2025.11.12 # a specific release
#
# Re-run every few weeks: YouTube changes break old yt-dlp versions.
set -euo pipefail

version="${1:-latest}"
root="$(cd "$(dirname "$0")/.." && pwd)"
dest="$root/Vendor/yt-dlp"
asset="yt-dlp_macos.zip"
base="https://github.com/yt-dlp/yt-dlp/releases"
[[ "$version" == "latest" ]] && url="$base/latest/download" || url="$base/download/$version"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo "Downloading $asset ($version)…"
curl -fL --progress-bar -o "$tmp/$asset" "$url/$asset"
curl -fsL -o "$tmp/SHA2-256SUMS" "$url/SHA2-256SUMS"

expected="$(awk -v f="$asset" '$2 == f { print $1 }' "$tmp/SHA2-256SUMS")"
actual="$(shasum -a 256 "$tmp/$asset" | awk '{ print $1 }')"
if [[ -z "$expected" || "$expected" != "$actual" ]]; then
    echo "✘ Checksum mismatch (expected ${expected:-none}, got $actual)" >&2
    exit 1
fi

mkdir -p "$tmp/unpacked"
ditto -x -k "$tmp/$asset" "$tmp/unpacked"
exe="$(find "$tmp/unpacked" -maxdepth 2 -type f -name yt-dlp_macos | head -1)"
[[ -n "$exe" ]] || { echo "✘ yt-dlp_macos not found in $asset" >&2; exit 1; }
rm -rf "$dest"
mkdir -p "$(dirname "$dest")"
mv "$(dirname "$exe")" "$dest"
chmod +x "$dest/yt-dlp_macos"
xattr -cr "$dest" 2>/dev/null || true
echo "✔ $("$dest/yt-dlp_macos" --version) → Vendor/yt-dlp/ (checksum verified). Rebuild the Mac app to bundle it."
