# Shipping MIXZA to the App Store

Bundle ID `com.totoland.magicmusic`, team `RR4MYL494J`. **iPad first**, Mac second under the same app.
Store text: [`store/listing.md`](store/listing.md) · Privacy policy: [`privacy-policy.md`](privacy-policy.md).
Rules checked against Apple's pages on 1 January 2027.

## Which stores

| Store | Status |
|---|---|
| App Store, iPad | The 1.0 target. Code is ready to archive once the two web addresses are filled in |
| Mac App Store | Same project; ship after iPad is approved. Needs its own screenshots and the Mac checks below |
| Google Play, Microsoft Store | Not possible from this code: it is SwiftUI, AVAudioEngine and Core ML. Android or Windows means a new app |
| Direct Mac download (Developer ID) | Possible with the same membership |

## AI SPLIT is not in Release builds

The Demucs **code** is MIT, but its author wrote that the pretrained **weights** "are not covered by
the MIT license, and are provided only for scientific purposes"
([facebookresearch/demucs#327](https://github.com/facebookresearch/demucs/issues/327)); they were
trained partly on MUSDB, which is limited to research use. Review guideline 5.2.1 requires the rights
to everything in the app, and a model inside a paid app is a commercial use.

So `BUNDLE_AI_MODEL=NO` in Release, and AI SPLIT is hidden when the model is missing. Debug builds on
your own devices still include it. Users can attach stems made elsewhere (STEM FILES…).

**Trial on branch `spleeter-trial`:** Deezer's Spleeter, MIT including its weights, puts AI SPLIT back with
4 stems ([ADR 0004](adr/0004-spleeter.md)). If it ships, add AI SPLIT to `store/listing.md` and the review
notes, and run the memory check below on a real iPad.

Other ways back in, in order of effort:

1. Written permission for the weights from the author (Hugging Face `adefossez/HTDemucs` carries an
   MIT tag, but the question there about commercial use had no answer when checked).
2. Meta's [Stem Fission](https://github.com/facebookresearch/stem-fission) (December 2026): code and
   weights are MIT. 4 stems. The small model is about 0.9 GB at fp16 and peaked at about 5.3 GB of
   memory in one Mac port, so it suits recent Macs, not most iPads, and needs its own Core ML or MLX port.
3. A licensed commercial separation SDK (paid).

## What the project already handles

| Requirement | Where |
|---|---|
| Privacy manifest (UserDefaults `CA92.1`, boot time `35F9.1`, no tracking, no data collected) | `App/PrivacyInfo.xcprivacy` |
| Privacy policy inside the app (5.1.1(i)) | ⓘ on iPad, MIXZA → Privacy & Support… on Mac (`AboutSheet.swift`) |
| Something to try in an empty library (2.1) | TRY A DEMO SONG (`DemoSong.swift`, synthesized, nothing to license) |
| Export compliance (HTTPS only, exempt) | `ITSAppUsesNonExemptEncryption = NO` in `App/Info.plist` |
| No download from video sites (5.2.3) | Release sets `BUNDLE_YTDLP=NO`; store builds refuse video-site links without naming a site |
| Model weights without commercial rights (5.2.1) | Release sets `BUNDLE_AI_MODEL=NO` |
| Code credit for the Demucs port (MIT) | Mac: About MIXZA. iPad: Settings → MIXZA → Acknowledgements |
| Mac sandbox | `App/NeonCue.macOS.entitlements` |

## Before uploading

### Account

- [ ] **Apple Developer Program**, 99 USD a year. A free account can't upload. The seller name on the
      store is the member's legal name.
- [ ] Team ID: if the paid membership gets a different one, replace `RR4MYL494J` in `project.yml`.
- [ ] Accept the agreements in App Store Connect. A paid app also needs the Paid Apps Agreement, with
      bank and tax details.
- [ ] EU trader status (required to sell in the EU), or leave EU countries out at launch. A trader's
      address, phone and email are shown on the EU store page.
- [ ] Create the app in App Store Connect to reserve the name. US trademark filings for MIXZA turned up
      for medical goods and grooming tools, none for software; this was a web search, not a legal check.

### Web pages

- [ ] Replace `[SELLER NAME]` and `[CONTACT EMAIL]` in `store/web/privacy.html` and
      `store/web/support.html` (and `privacy-policy.md`), then upload both pages to your site.
- [ ] Put both `https://` addresses in `App/Info.plist` (`MIXZAPrivacyURL`, `MIXZASupportURL`) and the
      same two in App Store Connect.

### On a real iPad (TestFlight)

- [ ] Playback continues with the screen locked.
- [ ] A call during playback, then resume.
- [ ] Plug and unplug a USB audio interface: the click never moves to the PA.
- [ ] Import a 10-minute WAV from Files and AirDrop, and one Dropbox and one Drive link.
- [ ] TRY A DEMO SONG on a fresh install, then listen to it through headphones.
- [ ] EXPORT saves a file that opens in Files.

### Mac only, later

- [ ] The store-signed build opens the existing library without a "data from other apps" prompt.
- [ ] Close and reopen the window; play through built-in speakers; EXPORT through the save panel.
- [ ] Screenshots at 2880×1800 from the demo library.

## Build and upload

Apple needs Xcode 26 or later now, and the iOS 27 SDK (Xcode 27) from April 2027.

```bash
git fetch && git switch store-release-1.0
xcodegen generate                 # always: the committed .xcodeproj is older than project.yml
(cd Packages/NeonCueKit && swift test)
xcodebuild archive -project NeonCue.xcodeproj -scheme NeonCue -destination 'generic/platform=iOS' \
  -archivePath build/archives/MIXZA-iPad.xcarchive -allowProvisioningUpdates
open build/archives/MIXZA-iPad.xcarchive   # Organizer → Distribute App → App Store Connect
```

Bump `CURRENT_PROJECT_VERSION` in `project.yml` for every upload. Mac: the same with
`-destination 'generic/platform=macOS'`.

`.github/workflows/store-check.yml` builds both Release configurations without signing, runs the core
tests and takes the iPad screenshots on every push to `store-release-1.0`.

## Remaining review risks

| Risk | Mitigation |
|---|---|
| Import from Link read as media downloading (5.2.3) | Review notes say it is for the user's own files and refuses video sites. If Apple objects, remove the From Link… menu item for iPad: Files already reaches Dropbox and Drive |
| Background audio questioned (2.5.4) | The review notes explain it |
| Name taken when the app is created | The display name can stay MIXZA with a different store name |
