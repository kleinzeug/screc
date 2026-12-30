# Releasing screc

Binaries ship **exclusively through the Mac App Store** (decision of
2026-07-28): source on GitHub for anyone who builds it themselves, the store
build for anyone who would rather pay a small one-time price than compile.
No binaries are attached to GitHub Releases — a free download would defeat
the two-lane model. Updates are handled by the App Store; there is no
in-app updater, deliberately.

Account information never lives in the repository: the team id sits in the
gitignored `Config/local.xcconfig` (copy `Config/local.xcconfig.example`),
and both signing xcconfigs include it optionally.

## App Store release (the release path)

The `AppStore` build configuration carries the sandbox entitlements
(`Config/screc-mas.entitlements`) and Apple Distribution signing
(`Config/appstore.xcconfig`). Store builds sanitize the version to `x.y.z`
and stamp a UTC-timestamp `CFBundleVersion`, so every upload has a strictly
increasing build number with zero bookkeeping.

One-time: an **Apple Distribution** certificate (Xcode → Settings →
Accounts → Manage Certificates), and the app record on App Store Connect
(bundle id `app.screc`).

The full command sequence, the listing copy, the review notes and the
submission checklist live in **[docs/APPSTORE.md](APPSTORE.md)**. In short:

```sh
xcodegen generate
STAMP=$(date -u +%Y%m%d%H%M)
xcodebuild archive -project screc.xcodeproj -scheme screc -configuration AppStore \
  -archivePath dist/screc-appstore.xcarchive -destination 'generic/platform=macOS' \
  MARKETING_VERSION="$(tools/version.sh)" CURRENT_PROJECT_VERSION="$STAMP" -allowProvisioningUpdates
xcodebuild -exportArchive -archivePath dist/screc-appstore.xcarchive \
  -exportOptionsPlist Config/ExportOptionsAppStore.plist \
  -exportPath dist/appstore -allowProvisioningUpdates
```

Export **signs but never uploads** (`destination` is `export` on purpose).
Uploading is a separate act: Xcode Organizer → *Distribute App*, or
`xcrun altool --upload-app`. Then TestFlight, then submit for review. A GitHub
*release* (tag + notes, **no binary attached**) records which commit each
store version corresponds to.

Versions are passed as build settings, never patched into `Info.plist` after
the fact — Xcode's plist-processing step can run after script phases and
would discard the edit, which for a store build means a wrong
`CFBundleVersion` and a rejected upload.

### A release with live streaming or AI agents

The website and the app depend on each other, so the order matters. Pushing `main`
publishes everything in `docs/` at once: the privacy page and the viewer page always
go live together.

1. **Check first**, with the screen on and unlocked:
   - `tools/exclusion-check.swift` (how to run it is at the top of the file) prints
     `PASS` for all four modes. This is still open. Until it does, nothing may
     claim that agents' cards are never recorded; the texts, the app's own
     included, say "designed to be left out".
   - With two displays and *Displays have separate Spaces* switched on (System Settings ›
     Desktop & Dock): start a recording with live streaming on, and click the link symbol
     in the menu bar of the display you are **not** working on, then of the other one. Each
     time ✓ appears and the recording goes on. The same with a right click (opens the
     viewers) and with the ✨ of an agent. A click on the numbers stops, on both.
   - A real recording streamed to a second machine in another network, and to Safari
     and an iPhone. The tests cover Chrome and Firefox on one Mac.
   - `tools/live-e2e/run.mjs`, suites `core`, `page` and `app`, and `tools/agent-smoke.py`.
2. **Set the date** on `docs/privacy/index.html` to the day it is published, and have the
   developer approve its text.
3. **Push `main`: privacy page and viewer page, before the app.** The permanent link
   in a new app points to `screc.app/live`, and the store's privacy link to a page that
   must already describe the new features. Never the other way round: an app without
   the page shows its users a dead link. Then open `https://screc.app/privacy/` and
   `https://screc.app/live/` (without a link it says "This link is incomplete").
4. **Relays:** new ones go into `docs/live/relays.js` and the page's policy, and online,
   before an app that uses them ships. Never remove or reorder one.
5. **Then the app**, with the points in [APPSTORE.md](APPSTORE.md) §3 (privacy label,
   encryption) settled, and its new description and review notes.

If something is wrong with the page later, it can be corrected with a push. It must go on
working with every app version already sold.

## Developer ID builds (internal / test builds only)

`tools/release.sh` still produces a signed, notarized, stapled zip — useful
for handing a build to a tester without TestFlight. It is not a
distribution channel.

Prerequisites: a **Developer ID Application** certificate, and a notarytool
keychain profile named `notarization`.

The profile name is deliberately generic rather than per-app: one
app-specific password covers notarization for every Kleinzeug app on this
machine, so revoking or rotating it is a single operation. Create it once:

```sh
xcrun notarytool store-credentials notarization \
  --apple-id you@example.com --team-id YOURTEAMID \
  --password <app-specific password from appleid.apple.com>
```

The password itself is never stored in the repository — it lives in the
login keychain, and only the profile *name* is referenced by
`tools/release.sh`. Generate app-specific passwords at
[appleid.apple.com](https://appleid.apple.com) → Sign-In and Security →
App-Specific Passwords; revoking one there immediately invalidates it, after
which re-running the command above with a fresh password is all that is
needed.

```sh
tools/release.sh                  # archive → export → notarize → staple → zip
tools/release.sh --skip-notarize  # local dry run, no Apple round-trip
```

## Why keep a stable dev identity (Config/local.xcconfig)

macOS ties the screen-recording permission to the code-signing identity: an
ad-hoc build gets a fresh identity every rebuild and is re-prompted every
time, while a consistent **Apple Development** identity keeps the grant.
Contributors without any Apple account still build ad-hoc out of the box —
that path is what CI exercises.

## Troubleshooting

**"No Developer ID Application certificate found"** — the certificate is
missing or in a different keychain. `security find-identity -v -p codesigning`
should list it.

**Notarization rejected** — ask Apple why:

```sh
xcrun notarytool log <submission-id> --keychain-profile notarization
```

**Gatekeeper still warns after stapling** — the quarantine attribute on your
local copy is stale. Test the way a downloader would: unzip a fresh copy in
a different directory, or `xattr -d com.apple.quarantine`.

## Copies built from source

They update themselves (`screc/Core/Updater.swift`) to the last commit on `main` that
touches `screc`, `Packages`, `Config` or `project.yml`. So **a push of such a change is a
release** for everybody with such a copy: they are offered it within a day. Bigger
features are therefore made on a branch (below). They run
`tools/build-app.sh` of the new version, whose result must stay at
`DERIVED/Build/Products/Release/screc.app`. The App Store configuration is built without
`SELF_UPDATE` and contains no trace of it:

```sh
find screc.app/Contents/MacOS -type f -exec strings -a {} + | grep -c update.noindex   # 0
```

### Feature branches

A copy built from a branch follows that branch on GitHub, and `main` again once the branch
is gone from GitHub or contained in `main`. A branch that was never pushed gets no updates.

```sh
git switch -c feature/x main                # build and install it from here
git push -u origin feature/x                # every push is offered to copies of the branch
git switch main && git merge --squash feature/x && git commit
git push --atomic origin main :feature/x    # copies of the branch move to main
```

`main` stays linear, one commit per change worth reading about. Deleting the branch
matters: a squashed one is not contained in `main`, so its copies would wait for it.
