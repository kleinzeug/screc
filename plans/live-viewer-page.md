# Live viewer page: ".rec"

Interviewed on 2026-12-29. Builds on [live-streaming.md](live-streaming.md); where the
two differ, this file counts.

## Request

Opening a live link lands on a full-screen page: the red dot and glowing white ".rec",
below it "connecting…" with an indeterminate progress indicator. It connects at once, without
asking the streamer. Then a very low-resolution, blurred version of the screen appears, with a
small login box on top: a name, or "Log in with Discord". The Discord login is remembered, and
only the name is retrieved. Who is logged in already asks for permission automatically. Once
allowed, the blur fades into the sharp picture. Floating: a login badge with log out,
pause/play, 10 s back, return to live, contain/cover. One tap sends the controls off to the
edges, another brings them back. Aware of rotation. A slowly moving background like the front
page's, tasteful transitions, blur, all of it cheap to run.

## Decisions

| Topic | Decision |
|---|---|
| Before approval | Tiny stills, about 32 × 18, every few seconds, encrypted through the relays. No direct connection, so the Mac's address stays hidden |
| Who gets stills | Everyone with a valid link. Switch in Settings, on by default: *Blurred preview before you allow someone*. The audience symbol counts people at the door, also those without a name |
| Asking | Everyone asks, on both links |
| Links | Both stay. A click on the link symbol copies the link of this recording, which exists only while recording; the permanent one is in the menu and in Settings |
| Audience | An audience symbol next to the link symbol opens the list of viewers, each with Kick |
| Discord | Verified by the Mac, shown with a mark |
| Remembering | *Always allow*, only for verified Discord users, on all their devices and both links. Typed names always ask |
| Telling the streamer | A small card with name, mark, Allow and Deny, designed to be left out of the recording; does not take the keyboard |
| Transition | Since 2026-12-30 a quiet one, see *Transition* below. Before: the dot opened like an aperture and flew into the LIVE badge |
| Controls | A tap toggles them; they also leave after 4 s without input while playing. They stay while paused |
| Rewind | The last 2 minutes, kept in the viewer's browser |
| Realtime/Quality | No switch: automatic |
| Publishing | Straight to `screc.app/live` once all tests pass, privacy page in the same push |

Chosen without asking:

- Always dark, whatever the system's scheme: the glow needs it.
- Reduced motion: still background, plain fades.
- Zoom starts as cover if that hides at most 12 % of the picture, otherwise as contain;
  decided again after rotation or a new picture size, until the viewer chooses. The choice
  holds for the visit.
- The code, now of eight characters, stays for typed names. A verified account does not need it.
- No Discord picture: only the name is used. The badge shows its first letter.
- Kick also ends *Always allow*, and blocks for the rest of the recording.
- Rewind is hidden where the browser cannot do it; pause and live remain.
- A visitor who is let in without a click gets the picture silently; the sound button in the bar shows that and turns it on. (A separate
  *Turn sound on* button was removed on 2026-12-30.)

## Protocol

`hello` gets a stage. No version of the app with streaming was sold, so nothing old has to
keep working; the page and the test build change together.

1. **Knock.** `hello` without a name, sent on opening the page. After the usual proof against
   replays, the visitor is *at the door*: counted, asked about by nobody, and sent stills.
2. **Ask.** `hello` with a name, or with a Discord login. Now the card appears.
3. **Offer**, after Allow, as before. Verified people on the *Always allow* list skip the card.

**Stills** are sealed for each visitor with the Mac's key, like every reply. Sealing them once
for the whole link would let anyone who has it forge a picture. The Mac scales the picture down
before it encodes; what is not sent cannot be sharpened. At most 10 visitors get them, one
every 3 s each, less often with more people. Denied, kicked: none. Nothing is captured for
stills while nobody is at the door.

**Discord** without a server of ours and without a reusable token:

- Authorization code with PKCE, scope `identify`, client type `none`. The redirect goes to
  `https://screc.app/live/`; the link's secret stays in `sessionStorage`, never in the request.
- The page does not redeem the code. It sends code and a random salt to the Mac, sealed.
- `code_verifier` = base64url(SHA-256("screc discord 1" ‖ Mac's key ‖ visitor's key ‖ salt)).
  The Mac computes it from **its own** key and the key the message came from. A dishonest
  streamer can thus neither redeem the code elsewhere nor pass it on as theirs.
- The Mac redeems it, asks `/oauth2/@me`, compares the application id, takes the account id and
  the name, and revokes the token at once. Nothing from Discord is kept but these two.
- The verification belongs to the visitor's key, so a reload does not log in again. With a new
  Mac or link the page goes through Discord with `prompt=none`, which normally shows nothing.
- Since 2026-12-30 the Mac's side exists (`LiveDiscord.swift`), tested against a stand-in. To
  switch it on: the client id in `docs/live/discord.js` and `LiveDiscord.clientID` (a unit test
  compares them), what Discord learns in `docs/privacy/index.html`, and one login for real.
- Discord comes first in the box, the typed name below it.
- Whoever was never let in through a link gets the box with the name again after a reload, even
  if the Mac still has them waiting. The new name replaces the old one there.
- To be proven first: whether `none` works for a page's redirect without Discord's *Public
  Client* setting, and what `prompt=none` does for someone who has never agreed.
- Without a client id in `docs/live/discord.js` and in the app, the button is not shown.

## Requirements from the review

**Protocol**
- *Ask* is a message of its own, so that it does not run into the 3 s limit between hellos.
- Stills have their own budget, apart from replies: a global cap, unchanged pictures skipped,
  one relay the visitor was heard on instead of all. Offers always go first.
- A code is redeemed once, after a proven message, rate-limited. `LiveProtocol` stays
  synchronous: effect `verify`, a pending state, a result event, a reply for a failed login.
- Every recording link has new keys, so without more a remembered person would be sent through
  Discord at every recording. Therefore a key of the browser for Discord logins, which the Mac
  ties to the account at the first verification; later links prove that key, bound to this Mac
  and this link. To be weighed: it lets the same Mac recognise a browser across links, which is
  what *Always allow* asks for, so it is only sent by people who are logged in.
- `prompt=none` at most once per visit, never in a loop.

**Mac**
- Allow admits for this recording only, on both links; a reload does not ask again. *Always
  allow* goes by account id. The old list of remembered browsers admits nobody any more.
- Kick and Deny block key and account id.
- Stills come from a light `CaptureTap` of their own, not from the encoder; none while paused.
  Nobody gets one before the menu bar counts them.
- Stills are raw pixels of a fixed size: nothing to learn from the length, and no image URLs,
  which the page's policy blocks. They carry the size of the real picture, so contain or cover
  is right from the start.
- The audience symbol shows while streaming is on, also with nobody there.
- Request cards are limited and grouped; a button that has just appeared does not count at once.
- The Mac's setting for Realtime/Quality and its notice go away.

**Page**
- The return from Discord may land in another tab: the pending login is in IndexedDB under
  `state`, used once, and expires. `code` leaves the address at once; the fragment comes back
  with `replaceState`, since setting it would reload.
- Pause switches to the buffered player, Play goes on from there, only Live jumps. The live
  element keeps running, so that its statistics stay true.
- The melt starts with the first decoded picture, not with the connection.

**Publishing**
- The page and the matching build go out together. The privacy page's sentence that people who
  are not let in learn nothing of what is on the screen changes in the same push.
- Existing checks that expect recording links to let people straight in are changed to the new
  rule, not loosened.

## Playback

- The page keeps the encoded pictures and sound it receives, 2 minutes or 150 MB, whichever
  comes first, from keyframe to keyframe. Live playback stays WebRTC as it is; rewound playback
  is a second element that is cross-faded in. *Live* fades back.
- To be proven first, in Chrome, Safari and Firefox: encoded transforms into Media Source
  (`ManagedMediaSource` on iPhone); otherwise `MediaRecorder`. Needs regular keyframes, so
  check what a viewer asking for them costs the others.
- Automatic buffering: starts in realtime, goes to the 3 s goal after two stuck pictures within
  20 s, and comes back after 60 s without trouble, with twice the wait after each relapse.

  Stuck is a picture that arrives 200 ms later than the time since the one before allows, by
  the Mac's stamps. The browsers' own count of freezes is no use: it includes every moment the
  screen stands still, and pauses of the broadcast.

## Transition

Interviewed on 2026-12-30: the aperture and the flying dot were too much of a show.

| Topic | Decision |
|---|---|
| To the video | Comes into focus: from 26 px of blur to sharp in 0.4 s while the dark screen fades. No movement |
| Logo and words | Gone within 0.15 s, before the picture is clear |
| Flying dot | Removed; the LIVE badge comes with the other controls |
| Blurred stills at the door | Fade in, 0.4 s |
| Back to the dark, when it ends or is lost for good | Out of focus again, on the last picture; the words follow after 0.3 s |
| Waiting | The dot neither pulses nor glows. The thin line and the slow background stay |
| Reduced motion | Fades only, no blur |

A paused broadcast and a short loss of connection keep the picture and its overlay, as before.

## Looks

- One WebGL canvas for background and blurred stills; at half resolution, 30 fps, and
  stopped once the sharp picture is on and nothing moves. CSS fallback without WebGL.
- Controls only animate `transform` and `opacity`. `backdrop-filter` only on small surfaces.
- States without a picture (offline, denied, ended, …) use the same screen and wording as now.

## Milestones

1. Spikes: stills over the real relays, rewind in three browsers, Discord once there is a client id.
2. Mac: everyone asks, knock, stills, switch; unit tests, `core` suite.
3. Mac: audience symbol, request card, *Always allow*; menu bar smoke test.
4. Page: .rec screen, aperture, login box, melt, badge.
5. Page: controls, zoom, rotation, pause, rewind, automatic buffering; `page` suite.
6. Discord on both sides; tests against a stand-in, then for real.
7. Privacy page, README, CHANGELOG, content security policy; security review of the diff; push.

## Only the user can do

- Register a Discord application, add the redirects `https://screc.app/live/` and
  `http://localhost:8899/live/`, and pass on its
  client id. It is public; the client secret is not needed and must not be shared.
- Try it on an iPhone, in Safari and from another network.

## Open questions

| # | Question | Assumed |
|---|---|---|
| 1 | May denied people see stills again in the next recording on the permanent link? | Yes, unless the switch is off |
| 2 | Should agents hear about requests to watch? | No |

# Messages

Sealed and carried as before. `sid`, `hn`, `sdp`, `ice` as in live-streaming.md.

| From the page | Fields | Meaning |
|---|---|---|
| `hello` | `sid`, `v`, `hn`? | Knock: no name. Who was admitted before gets an `offer` |
| `ask` | `sid`, `hn`, and `name` or `discord: { code, salt }` | May I watch? Needs a valid proof. Has its own 3 s limit |
| `answer` | as before | |

| From the Mac | Fields | Meaning |
|---|---|---|
| `prove` | `sid`, `hn` | Say hello again with this |
| `door` | `sid`, `hn`, `stills` (bool) | You are at the door and may ask |
| `still` | `sid`, `n`, `w`, `h`, `p` | `n` rises; `w`, `h`: size of the real picture; `p`: base64url of 32 × 18 pixels, RGB565 big-endian, row by row from the top, always 1152 bytes, squeezed to that shape |
| `wait` | `sid`, `hn`, `name`? | The user has been asked. `name`: the verified one |
| `login` | `sid`, `hn` | The Discord login did not work; ask again |
| `offer`, `full`, `denied`, `slowdown` | as before | |

Data channel: as before, without `quality`. Stills: one per second for all visitors together,
at most one per 3 s for each, only changed ones, through the relay a visitor was heard on last;
people at the door and those waiting get them. While anybody watches, a keyframe comes at least
every 10 s, for rewinding.

# Implementation log

## Spikes (2026-12-29)
- **Stills over the relays.** Random messages of 1300 bytes, one per second to each of the six
  relays for 40 s: all accepted and delivered, median 19–207 ms, 95 % within 1.3 s, no notices.
  So the global cap is one still per second; ten people at the door get one every 10 s.
- **Rewind** without encoding again: `RTCRtpScriptTransform` hands over the received pictures
  and sound, `docs/live/mp4.js` packs them for Media Source. In Chrome 162 and Safari's engine
  (WKWebView, macOS 27) five seconds back shows the right picture, with sound accepted and the
  live element undisturbed. Safari wants the codec spelled `Opus`, Chrome takes `opus`. A
  picture of another size needs a new header. Not tried: Firefox (not installed), iPhone.
- Trimming needs keyframes, and the Mac only sends them on request. It has to send one every
  10 s while somebody watches.
- Discord: open, needs the client id.

## Mac side: asking, stills, audience, card (milestones 2 and 3, 2026-12-29)

- `LiveProtocol` has three groups instead of two: at the door (`knocking`), `waiting`, `viewers`.
  The kick that closed a recording link and the list of remembered browsers are gone. *Allow*
  counts for one visitor on one link until the recording ends. The link matters: whoever was let
  in through one has to ask on the other.
- At the door: at most 50, the one who was quiet for longest makes room; dropped after 90 s
  without a `hello`. Asking does not depend on being listed there, only on a valid proof.
- `hello` from someone who already waits is answered with `wait`, not `door`. `ask` has a 3 s
  limit of its own, also answered with `slowdown`. With a proof that has expired it gets `prove`.
- Logins: the effect `verify` and the event `verified`. A code is used once, whoever sends it;
  at most 5 per visitor and recording, 4 at once and then one per 5 s for all; over that
  `slowdown`, and the same code can be sent again. No answer within 20 s counts as a failure.
  Until milestone 6 the app has no verifier, so every login is answered with `login`. The tests
  have one that takes `test-<id>-<name>-<anything>`.
- *Always allow*, *Kick* and *Deny* go by account id. Removing somebody from the list in Settings
  leaves them watching, but their next reload asks. *Reset* makes a new link and keeps the list.
- `live.json` keeps link and TURN from before; `remembered` in it is ignored and goes with the
  next change.
- Stills: `LiveStills` holds the newest frame and averages 144 points for each of the 32 × 18
  pixels when a still is due, on the session's queue; nothing is computed on the capture queue.
  A relay gets one only if nothing else waits for it and its allowance is nearly full, so that a
  burst of replies always fits. An offer now overtakes other replies and drops those to the same
  visitor that were still waiting.
- An unchanged picture is sent once per page. If a relay loses exactly that one, the page has
  none until the picture changes or it is loaded again.
- Keyframes: 8.5 s after the last one the Mac asks for the next, looked at once a second.
- The audience symbol is `person.2`, the number behind it the viewers, the badge everybody who
  waits or is at the door: orange if somebody waits, grey if they are only at the door.
- The request card uses the agents' panel, is left of their cards if there are any, shows three
  people and how many more, and counts a click only 0.7 s after the button got where it is.
  Closing it keeps it away for a minute, and for good from those who were on it. It is hidden
  while the audience popover is open.
- Checks: 315 unit tests, `core` 83, `app` 18, menu bar and cards 209. With the screen locked, so
  not seen: that the card is on screen. The `page` suite still expects the old rules and the old
  page; it was not run.
- Not as asked for: the panel has no `sharingType`. macOS ignores `.none` for ScreenCaptureKit, as
  noted in `CaptureAnchorWindow`. Like the agents' cards it relies on screc's own windows being
  excluded from the capture, and is not shown if they are not.

## Page: .rec screen, player, rewinding (milestones 4 and 5, 2026-12-29)

- Files in `docs/live`: `app.js` (states and transitions), `player.js` (controls, zoom, pause),
  `scene.js` (the canvas), `session.js` (messages), `discord.js`, `tape.js` (worker that keeps the
  last minutes) and `replay.js` (second player), `mp4.js`, `quality.js`. No new origins in the
  policy, only `worker-src 'self'`.
- While waiting the page says `hello` every 30 s, at the door every 45 s. A Discord code is
  forgotten as soon as the Mac answers `wait`; the next recording takes another login, without a
  click if the one before worked.
- The visitor's key is stored before the page goes to Discord. Without that they came back as
  somebody else and the Mac's verifier did not match; the suite found it.
- Rewinding: the source gets a finite duration (1e6 s). With an infinite one nothing is seekable
  before there is data, and Chrome forgets the place. Lost pictures show in `frame_num`; from there
  the tape has a hole up to the next keyframe, and the picture before it stays.
- Automatic buffering: two freezes within 20 s, then 3 s of buffer. It takes about 50 s to get
  there, because the sound must not run away from the picture.
- Resources (M3 Max, 1440 × 900 at 2x, whole browser, in % of one core; a blank page takes 2):
  .rec 18, stills 7, live 16, rewound with live underneath 20. The melt ran at the full 60 fps.
- Tests: `page` and `webkit` run against `tools/live-e2e/page/mac.js`, a mock Mac in a tab, and need
  no build. `joint` runs the page with `LiveHarness`. `--part 1/4` splits a suite.
- `webkit` gives the page no IndexedDB: Safari's engine wraps stored keys with one from the user's
  keychain, and macOS then asks for access. It is muted. Its web audio hears nothing of a Media
  Source player, so sound against picture is measured in Chrome only.
- A player told to drop what is past throws away everything up to the next keyframe, the place it
  plays included. So it is told to only at keyframes, which the tape knows.
- With Chrome as the sender, pictures can stop for 3 s at the start of a connection if a worker
  sees them. Not with the app's own sender: at most 250 ms in seven connections (`joint`).
- With the Mac side merged: rewinding what the app encodes shows the right picture, 360 pictures
  over 12 s without a hole, sound within 54 ms; login with the harness's verifier. 315 unit tests,
  `app` 18, `core` 85 of 86. The one that fails, *picture and sound are in step* (about 190 ms
  instead of 100), fails the same on the Mac branch alone; a game was running. To be repeated.
- Open: Discord for real (client id), iPhone, Firefox (without `RTCRtpScriptTransform` or a
  usable Media Source the button for going back is hidden), a real remote network.
