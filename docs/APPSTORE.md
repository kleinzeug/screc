# Mac App Store submission kit

Everything needed for the 1.0.0 submission, prepared so the remaining work is
mechanical. **Nothing here has been submitted.** The two irreversible steps —
uploading a build and pressing *Submit for Review* — are deliberately left to
a human, after hand-QA.

Bundle id `app.screc` · SKU `screc` · category **Video** · price **tier 1**
(one-time, never a subscription) · no in-app purchases · no account required.

> **The next version brings live streaming and AI agents.** §2 to §4 are written for it
> and are **not** in App Store Connect: the listing there is still that of 1.0 and says
> "no network access of any kind", which is true for 1.0 and false afterwards. Change
> description, privacy answers and review notes together with the build, not before.
> §6 has the extra steps. [RELEASING.md](RELEASING.md) says in which order the
> website and the app go out.

---

## 1. Where the pipeline stands

Build pipeline verified end to end; build `202608091147` uploaded, processed
`VALID`, and attached to version 1.0.

| Listing item | State |
|---|---|
| Name, subtitle | ✅ `screc` · `Menu-bar screen recorder` |
| Description, keywords, promotional text | ✅ set via API |
| Support & marketing URL | ✅ `https://screc.app` |
| Privacy policy URL | ✅ `https://screc.app/privacy/` (page published) |
| Screenshots | ✅ 3 × 2560×1600 APP_DESKTOP, all `COMPLETE` |
| Build attached | ✅ 202608091147 |
| Age rating | ✅ 4+ (27 of 29 declarations answered; the two nulls are Kids-Category-only and an optional URL) |
| Pricing | ✅ set |
| App Review contact + notes | ✅ set; demo account explicitly not required |
| Privacy answers (nutrition labels) | ⛔ not exposed by the API — a short form in the UI |
| Submit for Review | ⛔ deliberately human |

**What the API can and cannot do.** Everything above marked ✅ was set through
the App Store Connect API (`tools/`-adjacent scripts under the job scratch
dir). Two things it will not do:

- **Privacy nutrition labels.** `appDataUsages`, `appDataUsageCategories` and
  `apps/{id}/dataUsages` all return "The URL path is not valid" on the current
  API version. Answered in the UI, per §3.
- **App Review details** need `contactPhone` in `+<country><number>` form; the
  API rejects empty or local formats. Note the resource is created with
  `demoAccountRequired: true` by DEFAULT — left alone, App Review would expect
  login credentials that screc does not have. It is now explicitly false.

**Two mismatches to decide on:**

- **Category.** App Store Connect says `UTILITIES`. The Mac storefront's
  video category is `PHOTO_AND_VIDEO` (there is no plain "Video"), and the
  bundle's `LSApplicationCategoryType = public.app-category.video` is a
  Launch Services hint in a different namespace — so this is a positioning
  choice, not an inconsistency to repair. Utilities suits a menu-bar tool;
  Photo & Video is topically closer and more competitive. One API call either
  way.
- **Copyright.** The listing reads `2026 Philipp Holzschneider / Kleinzeug`
  (matching LICENSE) while the bundle reads `© 2026 Philipp Holzschneider`.
  Aligning the bundle needs a new build, so the natural moment is the next one.

**Rejected 2026-08-22 — guideline 2.1, Information Needed.** Not a defect
report: Apple asked for a demo screen recording plus six written answers
(devices tested, what the app does and for whom, setup instructions, external
services, regional differences, regulated-industry material). This is the
predictable outcome for an `LSUIElement` app — the reviewer launches it and
sees nothing, because there is no Dock icon and no window. §4's advice to
attach a 30-second demo video was right and was skipped; don't skip it again.

The answer is metadata only, no new build: App Review notes rewritten to
answer all seven items in order (the field caps at **4000 characters** — the
API rejects longer with `ENTITY_ERROR.ATTRIBUTE.INVALID.TOO_LONG`), a demo
recording attached, and the same text pasted into Resolution Center. The shot
list lives in `~/Desktop/screc-demo-shotlist.md`; the key beat is holding on
the menu bar right after launch. Record with QuickTime, **not** with screc —
screc excludes its own windows from its own captures, so its menu and
Settings window would be missing from the result.

Worth stating accurately in item 5: the app has one third-party dependency,
the MIT-licensed `KeyboardShortcuts` 2.4.0 package, statically linked. It is
invisible to `otool -L`, so "no third-party code" would have been wrong. *(That was
1.0. The next version contains more: see [THIRD-PARTY.md](../THIRD-PARTY.md).)*

**Submitted 2026-08-21.** Version 1.0 was `WAITING_FOR_REVIEW` with build
`202608211043` (the redrawn small icons), submission
`ab8f8cc1-984a-46a0-a0f0-07aeb5c4e417`, release type `AFTER_APPROVAL` — it
will not go live on its own; releasing is a separate click once approved.

Two gates were cleared on the way, both worth remembering:

- **The installer certificate never existed.** `xcodebuild -exportArchive`
  needs `3rd Party Mac Developer Installer` to sign the `.pkg`, and the
  portal had no `MAC_INSTALLER_DISTRIBUTION` certificate at all. It does not
  require signing Xcode in: generate a key and CSR locally, POST the CSR to
  `/v1/certificates`, and import the issued certificate. See
  §7a below. Automatic signing then exported fine — the cached
  `Mac Team Store Provisioning Profile: app.screc` was enough, so the earlier
  "No Accounts" reading was a symptom of the missing certificate, not of a
  missing account.
- **`contentRightsDeclaration` was `null`**, which blocks submission and is
  easy to miss because App Store Connect only surfaces it as a
  yes/no question in App Information. Set to
  `DOES_NOT_USE_THIRD_PARTY_CONTENT`.

---

## 2. Listing copy

**Name:** `screc`
**Subtitle (30 char max):** `Menu-bar screen recorder` (24)

**Promotional text (170 max):**
> Record from the menu bar. The share-ready MP4 or GIF exists the moment you
> stop — nothing to export, nothing to convert, nothing to subscribe to.

(145 characters. This is the only listing copy that can change without a new
build, so treat it as a rotating slot.)

**Description** (3194 of 4000 characters):

```
screc records your screen from the menu bar and hands you a file you can send immediately. No export dialog, no ffmpeg incantation, no subscription.

Right-click the red dot to start, click it to stop — the compressed file is there. Recording is encoded live in H.264 or HEVC at the bitrate you choose, so there is nothing to export afterwards.

FOUR WAYS TO RECORD
• Focused window — follows focus as you switch windows
• Selected window — one pinned window, or just a region inside it. It survives the window closing and reopening: recording pauses, then resumes as a clean cut instead of frozen video.
• Screen region — drag it out, then nudge the edges and corners. Shift locks the aspect ratio, Option resizes around the centre.
• Full screen — per display

WHILE YOU RECORD
• Live statistics in the menu bar: duration, file size, frame rate, dropped frames
• A dimmed passe-partout shows exactly what is being captured, and follows the window as it moves
• Pause and resume with a modifier-click — a pause becomes a clean cut, not a frozen stretch
• An optional countdown before capture starts
• Keep only the last 30 seconds to 120 minutes, and save them as a clip while the recording goes on

LET PEOPLE WATCH LIVE (optional, off by default)
• Send a link: they see and hear the recording in their browser, without an app or an account
• You see who is watching, let people in, and can end it at any moment
• Picture and sound go from your Mac directly to the viewers, encrypted. Public servers help to connect; they and your viewers learn your internet address

WORK WITH YOUR AI AGENT (optional, off by default)
• Connect Claude Code or Codex on your Mac with one paste into Terminal
• It can start and stop recordings, look at what is being recorded, and work with the finished file
• What it reads is sent to its provider, Anthropic or OpenAI

SOUND
• System audio, a microphone, or both — mixed into a single track when you stop
• Pick the input device and its level, with a live input meter while you set it up

SHOW THE INTERACTION
• Draw a magnified cursor, click rings and a scroll indicator into the recording — they appear in the video and never on your own screen, so tutorials show what you did without cluttering your desktop

OUTPUT
• Presets from Tiny MP4 to Master HEVC, plus GIF — every one fully editable: format, resolution cap, frame rate, bitrate, keyframe interval, H.264 profile, CABAC, B-frames, audio bitrate and channels. Save your own.
• GIF conversion on stop, or from any earlier recording, with a built-in frame editor for dropping individual frames — something Preview cannot do
• Global hotkeys for every capture mode, all rebindable
• Recent recordings in the menu: open, delete, reveal in Finder, or convert them

Recordings go to temporary storage by default and clean themselves up after a restart, or choose a folder to keep them in.

Native Swift throughout — ScreenCaptureKit and AVFoundation. No bundled ffmpeg, no Electron, no telemetry, no account. With both optional features off, screc makes no network connections.

screc is open source. Building it yourself is free and always will be; this purchase exists for people who would rather not.
```

NOTE: the description deliberately does NOT mention keystroke or shortcut
visualization. Those need Input Monitoring, and whether a sandboxed App Store
build can obtain it is still unverified — advertising it would be a false claim
if it cannot. Once TestFlight settles it, add:

    • Show the keys and shortcuts you press on a translucent on-screen
      keyboard, drawn into the video

**Keywords (100 char max, comma-separated, no spaces):**
```
screen recorder,screen capture,record screen,gif,screencast,mp4,capture,demo,tutorial,menubar
```
(94 characters.)

**Support URL:** `https://screc.app` · **Marketing URL:** `https://screc.app`
**Copyright:** `© 2026 Philipp Holzschneider`

---

## 3. Privacy answers and encryption

**Privacy label: the developer's own declaration, and still to be decided.** What the decision
rests on:

- Apple counts data as *collected* when it is transmitted off the device "in a way that
  allows you and/or your third-party partners to access it for a period longer than what
  is necessary to service the transmitted request in real time". Partners are "analytics
  tools, advertising networks, third-party SDKs, or other external vendors whose code
  you've added to your app"
  ([definitions](https://developer.apple.com/app-store/app-privacy-details/)).
- The developer receives nothing, with or without the new features.
- **Live streaming:** relay operators see internet addresses and encrypted messages,
  and may keep them for minutes or longer. Cloudflare's STUN server sees the Mac's address.
  None of their code is in the app, and viewers are chosen by the person recording.
- **AI agents:** screc hands data to a program on the same Mac, which the person set up;
  that program sends it to its provider under the person's own agreement.
- Reading: **"Data Not Collected" still looks right.** The point one could argue about is
  that operators the developer chose see internet addresses. Declaring too much does no
  harm in review; declaring too little can.

There is no tracking, so the App Tracking Transparency questions do not apply.

**Third-party AI.** Guideline 5.1.2(i) wants it "clearly disclose[d] where personal data will
be shared with third parties, including with third-party AI", and "explicit permission before
doing so". The switch in Settings says that what connected tools read is sent to their
provider, names Anthropic and OpenAI, and is off until the person turns it on; each tool is
then connected separately.

**Privacy policy:** `https://screc.app/privacy/`. It covers both features and has to be online
before the build is submitted. Guideline 5.1.1(i) also wants a link to it **inside the app**.
There is none yet; Settings › About is the natural place.

**Encryption (export compliance).** This blocks the release, not development.

- 1.0 used only what macOS provides and said `ITSAppUsesNonExemptEncryption = NO`. The next
  version brings its own implementation of standard algorithms (Mbed TLS and libSRTP for
  the live stream; Swift Crypto comes with the MCP library). The key is therefore
  no longer in the build, and App Store Connect asks at the next upload. Answer: the app
  uses standard encryption algorithms *instead of, or in addition to,* those in Apple's
  operating system.
- Apple's table then asks for one document: "Upload your French encryption
  declaration in App Store Connect", which "is only required if you're distributing your
  app on the App Store in France"
  ([table](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption)).
  It is filed with the French agency ANSSI, by the person or company named as the seller,
  and Apple has to approve the upload before it can be attached to a build.
  So **the developer has to decide:** file it, and allow for the time that takes, or leave France out
  of the countries the new version is sold in until it is there.
- US rules may ask for a yearly self-classification report for such apps. Not looked into
  further; check it while filing.
- Once Apple has approved the document it shows a code. Set it as
  `ITSEncryptionExportComplianceCode` next to `ITSAppUsesNonExemptEncryption = YES`, and it
  stops asking.

**Age rating:** 4+, no objectionable content.

---

## 4. Review notes (paste into App Review Information)

3205 of 4000 characters; the API rejects more.

```
screc is a menu-bar-only utility (LSUIElement): no Dock icon and no main window, on purpose. Its interface is the red ● REC item on the right side of the menu bar.

GETTING STARTED
1. On first launch a welcome window asks for Screen Recording permission.
2. IMPORTANT: macOS applies it only to a freshly launched app. After granting it in System Settings, click "Relaunch screc" in the welcome window. Until then the icon shows a hollow dot.

HOW TO RECORD
• RIGHT-CLICK the item to start at once. LEFT-CLICK it for the menu with four modes: Focused Window, Selected Window, Screen Region, Full Screen.
• While recording, click the item to stop; Option-click pauses and resumes.
• The finished file appears under "Recent Recordings" in the menu.

OPTIONAL PERMISSIONS, requested only when the user turns the feature on:
• Microphone (Settings > Sound), only while recording.
• Input Monitoring (Settings > Input), only while recording, to draw the pressed keys into the video. Keystrokes are not stored or logged.

NEW: LIVE STREAMING (Settings > Live Streaming, OFF by default)
Lets people watch a recording in their browser while it runs.
To test: switch it on, start a recording, click the link symbol in the menu-bar item, and open the copied link in a browser. Enter a name, click "Ask to watch", and click Allow on the card that screc shows. It plays with sound. The audience symbol lists the viewers, with Kick and Stop Sharing. macOS may ask for Local Network access when the viewer is in the same network.
Network use, only while this is on AND a recording runs:
• Public relay servers (Nostr) pass on encrypted connection messages.
• A STUN server of Cloudflare tells the Mac its internet address.
• Picture and sound go directly to the viewers, encrypted (WebRTC). We run no server and receive nothing.
This is why the app has the network.client entitlement. The page at screc.app/live is a static viewer; the app loads no code from it.

NEW: AI AGENTS (Settings > AI Agents, OFF by default)
Lets Claude Code or Codex, if the user has them on this Mac, start and stop recordings, see the recorded area, read recordings and show small cards. The app listens on 127.0.0.1 only (network.server entitlement); every tool needs a token the user copies from Settings. The switch says that what tools read is sent to their provider, Anthropic or OpenAI. The app itself contacts no AI service. "Disconnect" ends access at once.
To test without these tools: switch it on, click "Connect…" next to Claude Code and paste into a text editor, NOT Terminal. The text contains "Bearer screc_…". Then in Terminal:
curl http://127.0.0.1:47835/mcp -H "Authorization: Bearer screc_…" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
It answers with the list of tools; without the token, with 401.

CONSENT AND INDICATION (2.5.14)
Consent is the system's permission prompt. macOS shows its recording indicator, the menu-bar item shows the running recording, everything outside the recorded area is dimmed, and the item also shows how many people are watching and when a tool is looking.

With both features off the app makes no network connections. No account, no analytics, no data collected by us.
```

Attaching a 30-second demo video is recommended: menu-bar-only apps are the
most common source of "we could not locate the app's interface" rejections.

---

## 5. Screenshots

Required: at least one, at **2880 × 1800** (16:10); 2560 × 1600, 1440 × 900 and
1280 × 800 are also accepted. Note every accepted size is 16:10 while most Macs
are 16:9, so a full-screen grab is the wrong shape.

**`tools/screenshot.sh <name> [delay] [anchor] [display] [size]`** handles that:
it captures the display and crops native pixels to an accepted size — no
scaling, no letterboxing — then flattens any alpha (App Store artwork must be
opaque). The delay leaves time to open a menu or start a recording; menus stay
open while it counts down. Anchors: `topright` (default, where the menu-bar item
is), `topleft`, `top`, `center`. Size defaults to `auto`, the largest accepted
size the display can supply — it prints which one it chose, and **every shot in
a set must use the same size**, so pass it explicitly after the first. Output
lands in `docs/appstore-screenshots/`.

**`tools/frame.sh <movie> [seconds] [anchor] [size]`** does the same job for
shot 5, lifting a still out of a recording.

The terminal running it needs Screen Recording permission.

Planned set (5):

| # | Shot | Recipe |
|---|---|---|
| 1 | **The menu open** — four capture modes with hotkeys, checkmark on the default | `screenshot.sh menu 6 topright`, then left-click the ● REC and wait |
| 2 | **Recording in progress** — passe-partout dimming everything outside the captured window, live stats in the menu bar | start a Focused Window recording of something recognizable, then `screenshot.sh recording 6 topright` |
| 3 | **Region picker mid-drag** — handles, size readout, floating REC pill | begin Screen Region, drag a rect, `screenshot.sh region 8 top` |
| 4 | **Settings** — preset picker with Format expanded (set the preset to Custom first) | `screenshot.sh settings 6 center` |
| 5 | **Input visualization** — click ring, keyboard HUD, ⌘⇧4 chips | **not a screen capture** — see below |

Shot 5 needs a still lifted **out of a recording**: the decorations are
composited into the video and deliberately never appear on screen, so a
screenshot of the desktop cannot show them. Record full screen with clicks,
scroll and keys enabled at a native-resolution preset (Master HEVC), then:

```sh
tools/frame.sh /tmp/screc/<recording>.mp4 3 center
```

Captions are optional — Apple provides no caption field for macOS, so any text
has to be baked into the image. Worth considering here precisely because the app
has no main window to speak for itself. Suggested lines: "Four ways to record.
One click each." · "See exactly what you're capturing." · "Drag a region. Nudge
it until it's right." · "Presets, or full control." · "Show clicks and keys for
tutorials."

Shoot on a clean desktop: no personal data, no other apps' content that could
read as third-party branding, and check the ● REC item is actually in frame —
it is the subject of shots 1 and 2.

---

## 6. Pre-submission checklist

- [ ] Hand-QA every feature (the reason this submission is on hold)
- [ ] macOS 26 (Tahoe) pass: menu-bar rendering of the ● REC badge, the
      System Settings deep links, the permission flow
- [ ] Create the app record in App Store Connect: platform macOS, name
      `screc`, primary language English (U.S.), bundle id `app.screc`,
      SKU `screc`. The SKU is internal-only (it appears in sales reports,
      never to customers) and can never be changed — so no version number
      or date in it.
- [ ] Fill in name, subtitle, description, keywords, URLs from §2
- [ ] Privacy answers from §3; publish `screc.app/privacy`
- [ ] Upload the five screenshots from §5
- [ ] Paste the review notes from §4; attach a demo video
- [ ] Archive, export and upload (§7)
- [ ] TestFlight: verify permission flow, sandbox storage, mic, hotkeys on a
      machine that has never run screc
- [ ] Put the real store URL into `BuildFlavor.appStoreURL`
- [ ] Swap the App Store button on screc.app from "planned" to the real link
- [ ] Tag `v1.0.0` and write the GitHub release notes (no binary attached)
- [ ] Submit for review

---

### For the version with live streaming and AI agents

- [ ] The checks in [RELEASING.md](RELEASING.md), among them `tools/exclusion-check.swift`
      with the screen on. Until it passes, no text may say that cards are never recorded
- [ ] French encryption declaration filed and approved, or France left out (§3)
- [ ] Privacy label decided (§3)
- [ ] A link to the privacy policy inside the app (§3)
- [ ] Privacy page and viewer page online, before the build is submitted
- [ ] Description (§2) and review notes (§4) replaced in App Store Connect. The answer
      about external services given to Apple for 1.0 (guideline 2.1) is out of date, too
- [ ] New demo video that shows both features
- [ ] In TestFlight: stream to a browser in another network, and connect one agent

---

## 7. Build, export, upload

Versions are passed as build settings — never patched into `Info.plist`,
which Xcode may regenerate afterwards (see the note in `project.yml`).

```sh
xcodegen generate
STAMP=$(date -u +%Y%m%d%H%M)

xcodebuild archive \
  -project screc.xcodeproj -scheme screc -configuration AppStore \
  -archivePath dist/screc-appstore.xcarchive \
  -destination 'generic/platform=macOS' \
  MARKETING_VERSION="$(tools/version.sh)" CURRENT_PROJECT_VERSION="$STAMP" \
  -allowProvisioningUpdates

xcodebuild -exportArchive \
  -archivePath dist/screc-appstore.xcarchive \
  -exportOptionsPlist Config/ExportOptionsAppStore.plist \
  -exportPath dist/appstore \
  -allowProvisioningUpdates
```

The export **signs but does not upload** — `destination` is `export` on
purpose, so no command here can publish by accident. It requires a Mac App
Store provisioning profile, so it only works once the app record exists and
Xcode is signed in to the account (Xcode → Settings → Accounts).

Uploading is a separate, explicit act — either Xcode Organizer → *Distribute
App*, or:

```sh
xcrun altool --upload-app -f dist/appstore/screc.pkg -t macos \
  --apple-id <apple-id> --password <app-specific-password>
```

### 7a. Installer certificate, without Xcode

Only needed if `security find-identity -v -p basic | grep Installer` comes up
empty. The private key never leaves this machine — Apple only ever sees the
CSR.

```sh
openssl req -new -newkey rsa:2048 -nodes \
  -keyout installer.key -out installer.csr \
  -subj "/emailAddress=<email>/CN=<name>/C=DE"

# POST the CSR text as data.attributes.csrContent to
#   https://api.appstoreconnect.apple.com/v1/certificates
# with certificateType = MAC_INSTALLER_DISTRIBUTION, then base64-decode
# data.attributes.certificateContent into installer.cer.

openssl x509 -inform DER -in installer.cer -out installer.pem
openssl pkcs12 -export -legacy -inkey installer.key -in installer.pem \
  -name "3rd Party Mac Developer Installer" -out installer.p12 -passout "pass:$PW"
security import installer.p12 -k ~/Library/Keychains/login.keychain-db \
  -f pkcs12 -P "$PW" -A
```

`security import` rejects an empty passphrase, so pass a real one. The key
backup lives outside the repo next to the API key, in
`~/Documents/App Development/App Store Connect/`.

`CURRENT_PROJECT_VERSION` must be higher than any previously uploaded build;
the UTC timestamp guarantees that without bookkeeping. The
version comes from the last tag and the commits since (`tools/version.sh`); tag
`v1.2.0` to begin the next one.
