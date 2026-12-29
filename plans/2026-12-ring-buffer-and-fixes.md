# REC panel, recent settings, ring buffer

Decisions from the interview on 2026-12-29. Entries marked **(override)** went
against the interviewer's recommendation; do not "correct" them.

Order: 1 → 2 → 3, one commit each (all three touch `StatusItemController` and
`SettingsView`). Update README (hotkeys, features) and CHANGELOG with each.

## 1. REC button and crop safety

State: `8823004` raised `RecPanel` one window level above the overlays and
swallows clicks landing on the panel. That was reasoned from the code, never
reproduced. The user is unsure whether it recurred since.

- An existing crop is never changed by a click outside it.
- **(override)** Drawing a new crop by dragging outside an existing one needs ⇧
  held at mouse-down. Without ⇧, clicks and drags outside do nothing, and the
  REC panel stays up. Once a new-crop drag has begun, ⇧ has no further meaning
  for it (it does not lock the aspect).
- Click-for-full-screen and plain dragging still work when no crop exists on
  any screen. A crop on another screen counts as existing.
- Tell the user: the overlay needs a short hint for ⇧-drag; cursor outside the
  crop is the arrow without ⇧ and the crosshair with it.
- Check the window picker for the same class of problem.

Acceptance: with the picker up, `CGWindowListCopyWindowInfo` reports the panel
on a higher layer than every overlay, including after app deactivation and
reactivation, and with a crop near the bottom of the screen (where the panel
parks inside the crop). The click/drag decision is a pure, unit-tested function.

## 2. Recent settings

State: a submenu exists, but is hidden below two entries and only Apply feeds
it. The user's history is empty, so they have never seen it.

- Five checkable rows directly in the main menu under `Settings…`, no submenu.
  Name plus small grey summary, as today. Checkmark on the active one.
- Always visible; with no history it shows the current settings.
- Entries come from Apply (outgoing and new config, as today) **and** from every
  recording that successfully starts.
- Selecting an entry makes it current and moves it to the top.
- Selecting during a recording affects the next recording only. An open
  Settings window must not later overwrite the selection with a stale draft.

## 3. Ring buffer and save-and-continue

### Behaviour
- "Keep only the last …" is part of `RecordingConfig`, so recent settings switch
  it too. Off by default. Presets 30 s, 1, 2, 5, 10, 15, 30 min, plus a custom
  value up to 120 min. Settings shows estimated disk use.
- **Save and continue** writes a clip while recording continues without a gap:
  - ring mode: the last X; the buffer is *not* emptied, so clips may overlap
  - normal mode: consecutive parts, no gap or overlap; stop writes the remainder
- **(override)** ⌥-click on the status item still pauses/resumes. **⌥⇧-click**
  saves and continues. Also a menu row while recording, and an editable global
  hotkey, default ⌘⌃⇧0 (check system conflicts).
- Pause/resume appends to the buffer with a clean cut. Buffer length counts
  recorded time, not paused time.
- **(override)** Normal stop in ring mode saves the last X and clears the buffer.
  Every new start begins empty.
- The result is always one continuous, ordinary MP4. No re-encoding.
- Saves run in the background and may overlap; keep them ordered. Feedback is a
  short checkmark/"saved" in the status item, then live stats again. No
  notification banner on this path.
- Status item in ring mode: buffered / maximum ("3:12 / 5:00"). Fixed width.
- GIF: a clip within the existing 600-frame limit converts to GIF in the
  background; above it the clip stays MP4, with no question asked.
- Leftover chunks after a crash are joined into one MP4 marked "recovered" in
  Recent Recordings at next launch. Unreadable leftovers are logged and removed.
- Failure to save leaves the recording running and is reported without
  activating the app or opening a modal alert.

### Constraints
- One encoder session; audio and video seamless across chunk boundaries. Spike
  the mechanism first. Try AVAssetWriter's segmented (fMP4) output plus a
  passthrough remux before rotating writers.
- Clips can only start on a keyframe: chunk/keyframe spacing decides the
  overshoot. A clip contains at least X once that much is buffered.
- Keep chunk writing behind a narrow interface: live streaming, designed next,
  will probably need to own the encoder and tap the encoded frames.
- Disk use stays bounded at about X plus one chunk, plus chunks pinned by a save
  in progress. Handle a full disk by keeping what is saved.
- Chunks must be invisible to `olderRecordings()`, Clear All, and the pre-boot
  purge (all scan for `.mp4`/`.gif`), and still get purged by boot in the
  sandboxed build. The stats byte count reads a single file today.
- `RecordingConfig.init(from:)` is hand-written: add the field there too.
- The field joins `==`. "Medium MP4 + ring 5 min" must still be named Medium MP4,
  with the ring length in the summary, not "Custom". Applies to Settings too.
- Short-take discard, mic mix-down and GIF conversion live in
  `AppState.stopRecording()` and use modals plus `NSApp.activate()`. None of
  that may fire on the save path. A save never discards short takes; the final
  remainder after a normal-mode save is not discarded either if it has frames.
- Must work under the App Store sandbox and in /tmp, Movies and custom folders.

### Acceptance
- `ffprobe` on saved clips: starts at 0, monotonic timestamps, expected duration,
  audio present, and `ffmpeg -v error -f null` decodes cleanly.
- Two saves in quick succession, a save during pause, a save before X is
  reached, stop right after a save, and kill -9 followed by a relaunch.
- Normal mode: part durations add up to the recorded time.
- A long synthetic ring run shows chunk count and disk use staying bounded.
- Unit tests for config round-trip, naming, eviction and part boundaries.
- `.synthetic` has no audio, and the engine is not in the test target: add a
  synthetic tone or another automated route so audio continuity gets tested.
