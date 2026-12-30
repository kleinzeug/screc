# Changelog

All notable changes to screc. Versions follow [semantic versioning](https://semver.org).

## Unreleased

### Added

- **A new icon**: the menu bar with ● REC in it, above a desktop. On macOS 26 and
  later it has a dark version, too, for those who chose Dark under System
  Settings › Appearance › Icon & widget style. screc's own dialogs follow dark mode
  either way.
- Hold ⌥, ⌘ or ⇧ in the menu and the recordings keep their text: a symbol in
  front shows that a click deletes the recording (trash can), reveals it in
  Finder (magnifying glass), or converts it to a GIF (GIF; a film strip edits the
  frames of one).
- **Updates for copies built from source**: *Check for Update…* in the menu, and a
  look at GitHub once a day. *Update screc to version …* builds the new version on
  your Mac and puts it in place of the old one. A copy built from a branch gets
  the updates of that branch, and those of main once it is merged. The App Store
  version has no such entry: the App Store updates it.
- The menu shows the version, as in "About screc v1.1.163…". It counts up with
  every change.
- **Keep only the last…**: a recording can run for as long as you like and keep
  only its last 30 seconds to 120 minutes on disk. Settings shows how much
  space that takes, the menu-bar item how full the buffer is
  ("3:12 / 5:00"). Stop and start again with the same settings, mode and size,
  and the new recording goes on with the last one: the buffer is already
  filled, and the file is replaced by the last stretch of both. Clips saved in
  between stay. If the file was deleted, renamed or edited, a new one is begun.
- **Save and continue**: ⌥⇧-click the menu-bar item (or ⌘⌃⇧0) to save without
  stopping. With a limit set you get the last stretch, without one everything
  since the previous save, with no gap or overlap between the parts. A short
  "✓ saved" in the menu bar is all the feedback there is; nothing takes the
  focus.
- **Live streaming** (off by default): Settings › Live Streaming lets people
  watch a recording in their browser while it runs. The link button in the menu
  bar copies a link for this recording; the permanent link works for all of
  them. With either, everyone has to ask, and until you let them in they see
  no more than a blurred preview of 32 by 18 pixels, which you can switch off.
  A small card asks you, without taking the keyboard. Next to the link button
  an audience symbol shows how many are watching, waiting or at the door, with
  Allow, Deny, Kick and Stop Sharing one click away.
  Picture and sound go directly from your Mac to the viewers, encrypted; public
  relay servers and one of Cloudflare help to connect and see your internet
  address. Viewers are told when their connection is too slow.
  Nothing is connected without a recording, or while the feature is off.
- **Acknowledgements** in Settings › About.
- **AI agents** (off by default): Settings › AI Agents connects Claude Code or
  Codex on this Mac with one paste into Terminal. A connected tool can start,
  pause and stop recordings, save clips, change the output settings, wait until
  a recording is finished and work with the file. It can also look at what is
  being recorded, or follow it live; ✨ in the menu-bar item shows that, and a
  click on it names the tool and offers *Disconnect*. And it can show you cards
  with its progress, its questions and its results, designed to be left
  out of screc's recordings. What a tool reads, it sends to its provider (Anthropic or
  OpenAI).
- **Recordings survive a crash.** Footage is written in a form that is readable
  at any moment; whatever a crash leaves behind is put together at the next
  launch and listed as "recovered".
- Recording stops by itself, and keeps what it has, before the disk is full.
- **Recent settings, directly in the menu**: the last five output
  configurations you applied or recorded with, one click each, with a
  checkmark on the active one. A configuration picked during a recording
  applies to the next one.

### Changed

- **Recent Recordings** says what a recording is: length, what was recorded, size
  in pixels and on disk. The file name is below, small, as in the recent settings.
- **The privacy page** says who can see what when live streaming or AI agents are
  switched on. With both off, screc still makes no network connections.
- Building from source needs Xcode 26.2 or later.
- Finished files are put together from the encoded footage when you stop,
  without encoding again. That takes a moment for long recordings, and needs
  the size of the recording as free space once more while it lasts.
- **A region you have drawn stays put.** Clicking or dragging outside it no
  longer replaces it; hold ⇧ while dragging to draw a new one. The overlay
  says so, and the cursor shows which of the two you would get. A region on
  another screen counts too.

### Fixed

- When the system, a full disk or an error ends a recording, it ends at that
  moment. It used to go on until you dismissed the alert, adding a frozen
  picture. The alert now comes after saving and says what was really saved.
- Recovering a recording after a crash no longer deletes footage it could not
  read or had no room to write, and a damaged stretch no longer costs the rest.
- Quitting while a recording is being saved waits as long as saving makes
  progress, instead of 30 seconds at most.
- Sound that cannot be read or encoded, for instance from an unusual
  microphone, no longer ends the recording; you are told that it is incomplete.
- With mouse clicks shown, a click could reappear at the end of a recording if the
  screen did not change any more.
- GIFs no longer lose frames when the recording's frame rate equals the GIF's:
  a frame captured a moment early was skipped.

## 1.0.0

First public release.

### Recording

- **Four capture modes**: the focused window (following focus as you switch),
  one specific window (optionally a sub-region inside it), a screen region,
  or a full screen.
- **Live encoding** — H.264 or HEVC at your target bitrate while recording,
  hardware-accelerated. The share-ready file exists the moment you stop;
  there is no export step.
- **A pinned window keeps recording through its own disappearance**: close
  it and recording pauses, reopen a window of the same app and title — even
  after the app itself restarted — and it resumes, with the pause becoming a
  clean cut rather than frozen video.
- **Sub-regions track their window** through moves and resizes.
- **Recording indicator**: a click-through passe-partout dims everything
  except what is being captured, and follows the window.
- **Pause and resume** — ⌥-click the menu-bar item (or ⌘⌥⇧0) while
  recording; pauses become clean cuts, not frozen video.
- **Microphone capture** (off by default): pick a device, set its level in
  the mix, watch a live input meter — the voice is mixed with the system
  audio into a single track when the recording stops.
- **Countdown before recording** (off by default): a 3-2-1 overlay that
  never steals focus from what you are about to record.
- Accidental takes under three seconds are discarded automatically
  (configurable).

### Output

- **Presets** from Tiny MP4 to Master HEVC, plus GIF, all fully editable:
  format, max resolution (a cap — smaller content records at native size),
  frame rate, bitrate, keyframe interval, H.264 profile, CABAC, B-frames,
  audio bitrate and channels. Custom presets can be saved, updated and
  deleted.
- **Forced aspect ratio**, which the region picker then enforces while
  dragging.
- **GIF** conversion on stop, or from any recording afterwards, with an
  in-app frame editor for dropping individual frames — something Preview
  cannot do.

### Interface

- Menu-bar only. The **● REC** badge expands into live statistics while
  recording — duration, size, frame rate, dropped frames — in a fixed-width
  layout so the click target never moves.
- **Right-click records, left-click opens the menu.** Each mode entry names
  what it will record ("Screen Region — [400,800]×[200,1000]"); holding ⌥
  switches the entries to the remembered configuration.
- **Global hotkeys**: ⌘⇧8 selected window, ⌘⌥⇧8 focused window, ⌘⇧9 full
  screen, ⌘⌥⇧9 screen region, ⌘⇧0 stop. All rebindable, each clearable back
  to its default.
- **Region picker** with edge and corner handles, L-shaped corner cursors,
  ⇧ to lock the aspect ratio, ⌥ to resize around the centre, live
  coordinates, and a click to start from the whole screen.
- **Recent recordings** in the menu: click to open in QuickTime or Preview,
  ⌥-click to delete, ⌘-click to reveal in Finder, ⇧-click to convert to GIF
  or edit its frames.
  Recordings beyond the list stay reachable in an **Older Recordings**
  submenu; Clear All reports the disk space it frees, asks first on
  permanent storage locations, and moves files to the Trash there instead
  of deleting.
- **Quitting is always safe**: a quit (or logout) during a recording stops
  and finalizes the file before the app exits.
- Long GIF conversions show live progress in the menu bar and warn before
  converting very long recordings.
- Configurable storage (self-cleaning temporary storage by default —
  recordings disappear after a reboot), file-name patterns, launch at
  login, and a notification when a recording is saved.

### Under the hood

- Native Swift throughout — ScreenCaptureKit and AVFoundation, no bundled
  ffmpeg, no Electron. No telemetry, no network calls.
- Requires macOS 15; builds with Xcode 16.4 or newer.
- Distributed as source (MIT) and through the Mac App Store; the store
  build runs fully sandboxed.
