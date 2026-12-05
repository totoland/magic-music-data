# ADR 0003 — Import audio from a link (YouTube on Mac, cloud links everywhere)

- Status: Accepted (user choice "C", 2026-12-05)
- Related: ADR 0001 (offline by design), ADR 0002 (stems)

## Context

The user asked to import audio from YouTube. Three options were offered:

| Option | What it covers |
|---|---|
| A | Direct, Dropbox and Google Drive links, plus "Open in…" from other apps. App Store safe. |
| B | YouTube only, using yt-dlp. Mac only. Conflicts with YouTube's terms and App Store 5.2.3. |
| C | A + B, with YouTube present only in builds that bundle yt-dlp. **Chosen.** |

## Decision

| Concern | Choice |
|---|---|
| Parsing | `AudioLink.parse` (pure, tested) classifies the link. YouTube means one video (watch, youtu.be, shorts, live, embed, m., music.); playlists and channels are refused. Dropbox links are rewritten to `dl=1`, Google Drive to its direct `usercontent` download URL, anything else is a plain link. |
| Direct download | `URLSession.download` with byte progress. It refuses non-2xx responses and `text/html` (a login page or "file too large to scan" page), then validates the file with `AVAudioFile` before import. |
| YouTube | `YTDLPAudioFetcher` runs the bundled yt-dlp with `bestaudio[ext=m4a]`, so no ffmpeg is needed. Progress is read from a custom `--progress-template` and the final path from `--print after_move:filepath`. Cancel terminates the process. |
| Import | Every source ends in the normal `importFiles`: the audio is copied into `Audio/`, then peaks and Auto BPM run. The show stays offline afterwards. |
| Live rules | Import is append-only, so it is allowed under Stage Lock and while playing, like file import. The new song is loaded only when nothing is playing. |
| Platforms | Mac: all sources (YouTube when bundled). iPad: direct, Dropbox and Drive links only. The sheet says "YouTube import is only in the Mac app." |
| Entry points | Mac: `⇧⌘O`, the link button in the sidebar, and the empty state. iPad: IMPORT → From Link…, and the empty state. Both platforms also take "Open in…" / Share from Files, Mail and AirDrop (`CFBundleDocumentTypes` for `public.audio` + `onOpenURL`). |
| Rights notice | When a YouTube link is detected, the sheet shows: import only audio you own or are licensed to use. |

## yt-dlp packaging (sandbox findings)

- The **single-file** PyInstaller build (`yt-dlp_macos`) fails inside the App Sandbox. It unpacks itself and needs a SysV semaphore: "Failed to initialize sync semaphore … semctl: Operation not permitted".
- The **folder** build (`yt-dlp_macos.zip`: executable + `_internal/`) works. `scripts/fetch-yt-dlp.sh [version]` downloads it from the official GitHub release, checks it against `SHA2-256SUMS`, and unpacks it to `Vendor/yt-dlp/` (gitignored, 124 MB universal).
- A build phase runs on macOS only when `Vendor/yt-dlp/yt-dlp_macos` exists. It:
  - copies the folder to `Contents/Resources/yt-dlp/`;
  - signs every Mach-O in `_internal/` with the hardened runtime;
  - signs the executable with `App/yt-dlp.entitlements` (`app-sandbox` + `inherit` + `cs.disable-library-validation`).
  - Without the folder, the app still builds and YouTube links show "This build doesn't include YouTube import".
- The main app gained `com.apple.security.network.client`.

## Rejected alternatives

| Alternative | Why not |
|---|---|
| Re-implementing YouTube extraction in Swift (e.g. a YouTubeKit port) | YouTube changes its player and signatures often. yt-dlp ships fixes within days; a Swift port would break silently before a show. |
| A server-side fetch | Breaks offline-by-design, costs money to host, and moves legal exposure to a service we run. |
| YouTube on iPad | Can't run an external process on iOS. An in-process extractor has the same breakage problem, and App Review would reject it (5.2.3). |
| Single-file yt-dlp | Fails in the sandbox (see above). |

## Consequences / risks

| Risk | Mitigation |
|---|---|
| **Terms / legal**: YouTube's ToS forbids downloading without permission | Rights notice in the UI. The feature targets the band's own uploads and licensed tracks. It is optional at build time. |
| **App Store**: 5.2.3 rejects apps that download from YouTube | Ship Mac App Store and iPad builds **without** `Vendor/yt-dlp`. YouTube is for Developer ID / direct-distribution Mac builds only. |
| yt-dlp breaks when YouTube changes | Re-run `scripts/fetch-yt-dlp.sh` and rebuild. stderr's `ERROR:` line is shown as the failure reason. |
| App size +124 MB on Mac | Optional; arm64-only thinning could roughly halve it. |
| Lossy source (YouTube AAC ~128–160 kbps) on a PA | Prefer the original WAV via Dropbox/Drive links. YouTube is for quick rehearsal tracks. |
| Drive / Dropbox return an HTML page instead of the file | Refused as `webPage`, with a hint: share as "Anyone with the link". |
| Downloading while the show plays | Network and disk only, no audio-thread work. Import doesn't cut the current song. |

## Evolution path

1. ✅ Link import (direct, Dropbox, Drive) on Mac + iPad; YouTube on Mac with bundled yt-dlp.
2. Update yt-dlp from inside the app instead of rebuilding. This needs a design spike: a downloaded helper outside the signed bundle can't inherit the sandbox, so it would need an XPC helper or a notarized updater.
3. Batch import: a list of links or a shared folder, imported as one setlist.
4. Share Extension on iPad/Mac, so "Share → TOTOLAND MIXZA" from Safari or Drive sends the link directly.
5. Pair with AI SPLIT: "import + split" as one action for rehearsal tracks.
