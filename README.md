# *screc*

[![Build](https://github.com/kleinzeug/screc/actions/workflows/build.yml/badge.svg)](https://github.com/kleinzeug/screc/actions/workflows/build.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Platform: macOS 15+](https://img.shields.io/badge/platform-macOS%2015%2B-lightgrey.svg)

***screc*** is a one-click menu-bar screen recorder for macOS that produces small,
share-ready MP4s (or GIFs) with zero post-processing.

A [Kleinzeug](https://github.com/kleinzeug) tool — small tools, properly made.
Home: [screc.app](https://screc.app) · Source: [github.com/kleinzeug/screc](https://github.com/kleinzeug/screc)

Click the red dot in the menu bar, do the thing, click stop — the compressed,
share-ready file already exists. No export dialog, no ffmpeg incantation, no
subscription.

| Mode | What it records |
|---|---|
| Focused window | follows focus as you switch windows |
| Selected window | one pinned window, optionally a sub-region inside it — survives the window closing and reopening |
| Screen region | drag it out, then nudge edges and corners (⇧ locks aspect, ⌥ mirrors); ⇧-drag outside it to draw a new one |
| Full screen | per display |

Global hotkeys, all rebindable in Settings:

| | |
|---|---|
| ⌘⇧8 | Selected Window |
| ⌘⌥⇧8 | Focused Window |
| ⌘⇧9 | Full Screen |
| ⌘⌥⇧9 | Screen Region |
| ⌘⌥0 | Repeat the last capture |
| ⌘⇧0 or ⌘⎋ | Stop recording |
| ⌘⌥⇧0 | Pause / resume |
| ⌘⌃⇧0 | Save and continue |

Each mode hotkey starts from what that mode last recorded, so the second
press of ⌘⌥⇧9 re-records the same region without asking. ⌘⌥0 does the same
for whichever mode ran last, without picking one — the keyboard equivalent of
right-clicking the menu-bar item. Stop has two keys bound to it, and both also
back out of an open picker or a running countdown.

The last five output configurations you applied or recorded with sit right below
**Settings…** in the menu, most recent first and with a checkmark on the active
one, so switching between (say) Medium MP4 and a GIF preset is one click rather
than a trip through the settings window.

While recording, click the menu-bar item to stop, ⌥-click it to pause or
resume, and **⌥⇧-click it to save and continue**: everything since the last save
becomes a finished file and the recording runs on, with no gap and no overlap
between the parts.

**Keep only the last…** (Settings, next to the output format) turns that into an
instant replay: leave a recording running, and only the last 30 seconds to 120
minutes stay on disk. Saving, or stopping, writes the end as a normal MP4. Clips
start on a keyframe, so they run up to one keyframe interval (4 seconds by
default) longer than asked. If screc or the Mac crashes, the footage buffered so
far turns up in Recent Recordings, marked "recovered", at the next launch.

**Live streaming** (off by default) lets people watch a recording in their browser
while it runs. The link button in the menu bar copies a link for this recording;
the permanent link works for all of them. Everyone has to ask, and sees no more than a
blurred preview until you let them in. The menu bar shows who is watching or waiting. Picture and sound go straight from your
Mac to the viewers, encrypted. Public servers help both sides find each other; they
see internet addresses, not your screen. How it works:
[plans/live-streaming.md](plans/live-streaming.md).

**AI agents** (off by default): Settings › AI Agents connects Claude Code or Codex on
this Mac with one paste into Terminal. A connected tool can start and stop
recordings, look at what is being recorded, wait until a recording is finished and
work with the file, and show you cards with its questions and results. It works
through [MCP](https://modelcontextprotocol.io), on this Mac only, and a skill tells
the tool how. What a tool reads, it sends to its provider. How it works:
[plans/agent-interface.md](plans/agent-interface.md).

With both switched off, ***screc*** makes no network connections. Who sees what when
you use them is on the [privacy page](https://screc.app/privacy).

Output is live-encoded H.264/HEVC at your target bitrate, or GIF (auto-converted
on stop, with an in-app frame editor for trimming frames). Recordings land in
`/tmp/screc` by default, so they clean themselves up on reboot.

A recording that keeps only its last minutes goes on where the last one of the same
kind stopped, in the same file; delete the file, and the footage kept for that goes
with it.

See [DESIGN.md](DESIGN.md) for the architecture and the research behind it,
and [CHANGELOG.md](CHANGELOG.md) for what each release contains.

## Getting ***screc***

**Build it yourself.** That is the primary way to get ***screc***, it is free, and it
stays free — the source here is complete, with no crippled features and no
paywalled build. Instructions below.

**Or buy it on the Mac App Store** (submission in progress): a small one-time
price for people who would rather not touch a compiler. Never a subscription.
Binaries ship exclusively through the App Store — building from source is,
and stays, the free lane. Nobody who is willing to run `xcodegen generate`
ever needs to pay for this.

## Building

Requirements: **macOS 15+**, **Xcode 26.2+** (the MCP library needs
its Swift 6.2.3; CI builds with the newest one it has).

The Xcode project is generated from `project.yml` with
[XcodeGen](https://github.com/yonaskolb/XcodeGen), so the `.xcodeproj` stays out
of version control conflicts:

```sh
git clone https://github.com/kleinzeug/screc.git
cd screc

brew install xcodegen        # once
xcodegen generate            # writes screc.xcodeproj

open screc.xcodeproj         # build & run from Xcode (⌘R)
```

Prefer the command line:

```sh
xcodebuild -project screc.xcodeproj -scheme screc \
           -configuration Debug -derivedDataPath build build

open build/Build/Products/Debug/screc.app
```

Two dependencies resolve automatically via Swift Package Manager on first build:
[KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) and the
[MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk). The WebRTC
libraries for live streaming are in the repository, under `Packages/ScrecRTC`.
[THIRD-PARTY.md](THIRD-PARTY.md) lists everything with its licence.

### Updating

A copy built from source looks for a newer version on GitHub once a day, or when you
choose *Check for Update…* in the menu. The entry then reads *Update screc to version
…*: it builds that version on your Mac (with Xcode and XcodeGen, some minutes), signs it
as your copy is signed, puts it in the same place and restarts. If the new one does not
start, the old one comes back. Nothing is replaced during a recording. The App Store
version contains none of this; there the App Store updates it.

A copy built from a branch says so in the menu (*About screc v1.1.120 (feature/x)…*) and
is offered only new commits of that branch. Once the branch is merged or deleted, updates
come from `main` again.

### First run: screen-recording permission

macOS gates screen capture behind a privacy permission that **only takes effect
after the app is relaunched** — this is macOS behavior, not a bug in ***screc***. The
welcome window walks you through it: grant access, then hit *Relaunch screc*.

If the menu-bar icon shows a hollow dot, permission is still missing. Enable
***screc*** under **System Settings → Privacy & Security → Screen & System Audio
Recording** and relaunch.

macOS also re-confirms this consent periodically for every screen-recording
app — the recurring system prompt is the OS's doing, not ***screc***'s.

### Signing

A clean clone builds **ad-hoc signed** — no Apple account needed, which is
what CI does too. `Config/signing.xcconfig` holds those defaults and
optionally includes `Config/local.xcconfig`, which is gitignored and where
your own identity goes:

```sh
cp Config/local.xcconfig.example Config/local.xcconfig
# then set DEVELOPMENT_TEAM to your team id and re-run xcodegen generate
```

Worth doing if you iterate: macOS ties the screen-recording permission to
the **code-signing identity**, so ad-hoc builds — which get a fresh identity
every rebuild — are re-prompted for permission each time, and recent macOS
versions are unreliable about granting ScreenCaptureKit access to them at all.
A stable signing identity keeps the grant.

Note that `local.xcconfig` is not sufficient on its own. It only names the
team; automatic signing then needs a development certificate **with its
private key** in that machine's keychain, and certificates never travel with
the file. On a new machine, sign in under Xcode → Settings → Accounts (then
*Manage Certificates… → + → Apple Development* if it does not happen by
itself) and build with `-allowProvisioningUpdates`. Otherwise you get:

```
No signing certificate "Mac Development" found: … matching team ID … was found.
```

(No account information is committed to this repository; releases are signed
locally — see [docs/RELEASING.md](docs/RELEASING.md).)

### Versioning

The version comes from `git describe`: tag `v1.1.0` and 163 commits since make
1.1.163. `tools/version.sh` writes it into the gitignored
`Config/version.xcconfig` before every build. Without git or its tags it is the
`MARKETING_VERSION` of `project.yml`. Release tooling passes it on the command
line, with a UTC timestamp as the build number so that it always increases:

```sh
xcodebuild … MARKETING_VERSION="$(tools/version.sh)" CURRENT_PROJECT_VERSION=$(date -u +%Y%m%d%H%M)
```

They are deliberately *not* patched into `Info.plist` by a build phase: Xcode's
plist-processing step can run after script phases, which silently discards the
edit — harmless locally, a rejected upload for a store build.

## Contributing

Pull requests are welcome and appreciated — that is the whole idea behind the
license below. Bug reports and feature ideas go in
[Issues](https://github.com/kleinzeug/screc/issues).

## License

[MIT](LICENSE) for the source: clone it, build it, change it, ship your fork.
See [LICENSING.md](LICENSING.md) for how that fits together with the paid App
Store build and with the libraries screc contains.

Binaries distributed through the Mac App Store are covered by Apple's standard
EULA and sold for a small fee. Buying one is never required — it exists purely
for people who would rather not build from source. If you improve ***screc***,
sending the change back upstream as a pull request is appreciated (a request,
not a condition).

## Support the work

If ***screc*** saves you the QuickTime → crop → ffmpeg ritual often enough to be
worth a coffee:

<a href="https://www.buymeacoffee.com/holzschneider" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me A Coffee" height="50" width="180"></a>
