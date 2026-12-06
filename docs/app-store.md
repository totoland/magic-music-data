# Shipping MIXZA to the App Store

Bundle ID `com.totoland.magicmusic`, team `RR4MYL494J`. Ship **iPad first**; the Mac build follows
the same steps once you're happy with it.

## What the project already handles

| Requirement | Where |
|---|---|
| Privacy manifest (UserDefaults `CA92.1`, `mach_absolute_time` `35F9.1`, no tracking, no data collected) | `App/PrivacyInfo.xcprivacy` |
| Export compliance (HTTPS only, exempt) | `ITSAppUsesNonExemptEncryption = NO` in `App/Info.plist` |
| No yt-dlp in store builds (guideline 5.2.3) | Release sets `BUNDLE_YTDLP=NO`; the build phase skips `Vendor/yt-dlp` even when it exists |
| Demucs (MIT) attribution | Mac: About MIXZA (`App/Credits.html`). iPad: Settings → MIXZA → Acknowledgements (`App/Settings.bundle`) |
| Signing | iPad: team on `iphoneos`. Mac Release: Apple Development + team (Debug stays Sign to Run Locally so the Mac library's container keeps working) |
| App icon, iPad orientations, background audio | `App/Assets.xcassets`, `project.yml`, `App/Info.plist` |

## Pre-submission checklist

### 1. Account and paperwork

- [ ] **Apple Developer Program** membership (paid). A free account can't upload.
- [ ] Accept the agreements in App Store Connect. A paid app also needs the Paid Apps Agreement
      (tax and banking), which can take days to approve: start early.
- [ ] Check that **MIXZA** is free on the App Store and doesn't clash with a trademark.
- [ ] Publish `docs/privacy-policy.md` at a public URL (fill in the contact line first).
- [ ] A **Support URL** (required): one page with a contact address is enough.

### 2. The build

- [x] Privacy manifest, export compliance, no yt-dlp in Release, Demucs credits, team signing.
- [x] iPad and Mac Release archives build.
- [ ] `Models/HTDemucs6s.mlpackage` exists on the archiving machine, or AI SPLIT ships disabled.
- [ ] Version: `MARKETING_VERSION` (now `0.1.0`, e.g. `1.0.0` for launch); bump
      `CURRENT_PROJECT_VERSION` for every upload.
- [ ] Everything committed, so the uploaded build maps to a commit.

### 3. Test on real hardware (TestFlight)

- [ ] **Oldest supported iPad.** The minimum is iPadOS 17, which includes low-RAM iPads. AI SPLIT
      loads a 146 MB model and may be killed for memory. If it is, hide AI SPLIT on those devices.
- [ ] Playback continues with the screen locked (the reason for the background audio mode).
- [ ] A call or FaceTime during playback, then resume.
- [ ] Plug and unplug an audio interface while the app runs: the click never moves to the PA.
- [ ] Import a large file (10 min WAV), from Files, AirDrop, and Dropbox/Drive links.
- [ ] **Mac:** close the window and reopen it (Window menu / Dock); works on built-in speakers with
      no interface.

### 4. Store listing

- [ ] Name, subtitle (30 characters), description, keywords.
- [ ] **App Store Connect → Apps → +**: iPadOS first (add macOS later to the same app for Universal
      Purchase), bundle ID `com.totoland.magicmusic`, SKU e.g. `mixza`.
- [ ] Category Music, age rating 4+, App Privacy **Data Not Collected**.
- [ ] Price and countries.
- [ ] **Screenshots** from the demo library (`scripts/seed-demo-library.swift`), never your real
      setlist: real song titles are someone else's content. iPad 13" (2064×2752 or 2752×2064);
      Mac 16:10 (2880×1800 or 1440×900) when you add Mac.
- [ ] Third-party content: yes (the Demucs model), used under its MIT license.

### 5. Submitting

- [ ] Paste the App Review notes below and attach a royalty-free sample (or a direct link to one).
- [ ] Submit iPad first; add Mac to the same app once iPad is approved.

### Highest risks

1. AI SPLIT running out of memory on a low-RAM iPad: a crash during review is a rejection.
2. Screenshots showing real song titles: use the demo library.
3. An empty library when the reviewer opens the app: the review notes and a sample file.

## Build and upload

```bash
xcodegen generate
xcodebuild archive -project NeonCue.xcodeproj -scheme NeonCue -destination 'generic/platform=iOS' \
  -archivePath build/archives/MIXZA-iPad.xcarchive -allowProvisioningUpdates
open build/archives/MIXZA-iPad.xcarchive   # Organizer → Distribute App → App Store Connect
```

Bump `CURRENT_PROJECT_VERSION` in `project.yml` for every upload, and `MARKETING_VERSION` for
every release. The AI split model (`Models/`) must exist on the machine that archives, or AI SPLIT
ships disabled.

Mac: the same with `-destination 'generic/platform=macOS'`. For a Developer ID build with YouTube
import (outside the App Store), add `BUNDLE_YTDLP=YES` to the archive command.

## Notes for App Review (paste into App Store Connect)

> MIXZA plays backing tracks live: one audio file per song, up to 9 cue points, and optional
> stems that can be muted live.
>
> The app starts with an empty library. To test: tap IMPORT → Audio Files… and pick any song
> (or IMPORT → From Link… with a direct audio link). Then tap the cue pads 1–3 or PLAY.
> Unlock (top right, STAGE LOCK → EDIT MODE) to add cues, detect tempo (AUTO BPM), or split the
> song into stems with AI SPLIT. AI SPLIT runs fully on the device and takes about 15–60 seconds.
>
> Background audio is used so playback continues when the screen locks during a performance.
> The app collects no data and has no accounts.

Attach a short royalty-free audio file to the review notes, or a public direct link to one, so the
reviewer doesn't need their own music.

## Review risks

| Risk | Mitigation |
|---|---|
| Empty library looks like an empty app (2.1) | Review notes above, plus a sample file |
| Background audio questioned (2.5.4) | The notes explain playback continues on a locked screen during a show |
| Name "MIXZA" taken | Pick a fallback before submitting; the display name can differ from the store name |
| ~200 MB download (Core ML model) | Fine for review; cellular downloads ask first |
