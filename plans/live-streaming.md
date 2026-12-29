# Live streaming over WebRTC

**Changed since:** who may watch, the messages before the offer, remembered visitors, the first
kick on a recording link and Realtime/Quality are now as in [live-viewer-page.md](live-viewer-page.md).

Status: decisions made (interview 2026-12-29); design, spikes and implementation
plan done the same night (below). The user approved implementation on 2026-12-29: directly after the design,
on branch `feature/streaming-and-agents`, not merged to `main` until they reviewed it.

## Original request
Live-stream the recorded screen portion over WebRTC, entirely serverless, to
anybody with a link that opens a static web page and uses some broker to connect
directly. Persistent copy-link row in the menu below Start Recording and above
Recent Recordings. While recording, a link button in the status item copies a
direct link without stopping the recording. Next to it, an indicator with the
number of connected viewers; clicking opens a menu to kick viewers individually
or stop sharing. No processing or streaming until a peer actually connects; mild
connection and setup cost is acceptable. Own Settings section, including whether
real-time delivery or quality takes priority.

## Decisions
Entries marked **(override)** went against the interviewer's recommendation.

| Topic | Decision |
|---|---|
| Signaling | Several public relays at once (e.g. Nostr, MQTT), end-to-end encrypted messages. No service run by the developer |
| No direct path | Clear explanation on the page; optional TURN server field in Settings. No developer-paid relay |
| Permanent link | **(override)** Each new visitor waits for approval. Works for every future recording. Can be reset |
| Per-recording link | No approval, any number of people, dead once that recording stops |
| Remembering | Approved browsers are remembered on the permanent link until removed or the link is reset. Kicked ones are blocked for the current recording, then need approval again |
| Kick on the per-recording link | After the first kick, new visitors on it need approval; connected viewers stay |
| Approval UI | Status item badge with waiting count; click lists visitors with Allow/Deny. No floating prompt |
| Encoding | **(override)** Separate encoder for the stream, running only while someone watches. The recording keeps its exact settings, B-frames included. This supersedes the request's "one pipeline, intercept the encoded slices" |
| Stream quality | One H.264 stream shared by all viewers. Starts at the recording's resolution, fps and bitrate, lowers bitrate when connections are too slow. The file is never affected |
| Slow viewers | They drop frames. Realtime skips to the newest picture; Quality buffers a few seconds |
| Audio | Same as the recording, mic level applied, encoded only while watched |
| Viewer limit | Setting, default 5; then "stream is full". Settings shows required upload |
| Pause / idle | Status page, video starts by itself. Nothing captured during a pause is ever sent |
| Viewer page | Static, at screc.app/live (GitHub Pages from `docs/`). Key material only in the URL fragment |
| Default | Off. While off: no menu row, no link button, no network traffic |
| Page features | Enter a name, connection details, realtime/quality switch per viewer. No picture-in-picture |

"Stop sharing" disconnects everyone and invalidates the per-recording link; the
recording continues.

---

# Design

Everything below was designed on 2026-12-29. "Spiked" means it was run that
night (see [Spike results](#spike-results)); "assumed" means a reversible default
picked without the user, listed again under [Open questions](#open-questions).

**No settled decision turned out to be unworkable.** Four meet limits the user
should know about:

1. *Remembering approved browsers.* Safari deletes a site's stored data after
   seven days of Safari use without a visit
   ([WebKit](https://webkit.org/blog/10218/full-third-party-cookie-blocking-and-more/)).
   Such a visitor, and anyone in a private window, has to be approved again.
2. *"No direct path" and TURN.* The chosen stack speaks TURN over UDP only. The
   Settings field therefore accepts UDP TURN servers for the Mac; TCP/TLS TURN
   works only from the browser side, which means handing viewers the credentials.
3. *Relays such as MQTT.* The public MQTT brokers all describe themselves as test
   services, so the relays are several independent Nostr servers. MQTT stays a
   documented fallback, not part of version 1.
4. *Kicking.* A browser is recognised by a key it stores. Clearing site data makes
   a kicked visitor a new one, who then waits for approval. That holds on the
   permanent link, and on the per-recording link after the first kick, as decided.

## Architecture

```
ScreenRecorderEngine (sampleQueue)
  ingestFrame / ingestAudio ──► CaptureTap (shared with the agent interface)
                                   │ only attached while someone watches
                    ┌──────────────┴───────────────┐
              LiveVideoEncoder               LiveAudioMixer ► Opus encoder
              (own VTCompressionSession)     (system + mic, gain applied)
                    └──────────────┬───────────────┘
                              LiveSession (owner: LiveController, @MainActor)
                               │ per viewer: RTCPeer (libdatachannel shim)
                               └ RelayPool ► Nostr relays ◄ viewer page
```

| Unit (new, in `screc/Live/` unless noted) | Responsibility |
|---|---|
| `Packages/ScrecRTC` | Vendored C/C++ sources and a small C shim. The only thing Swift sees is `shim.h` |
| `CaptureTap` (`screc/Core/`) | Protocol plus registration on the engine. **Shared with the agent interface** |
| `LiveLink`, `LiveCrypto` | Link encoding, key derivation, HPKE envelope. Pure |
| `LiveProtocol` | Message types, per-visitor state machine, approval/kick rules, limits. Pure |
| `NostrEvent`, `RelayPool` | Event signing, sockets, pacing, failover |
| `LiveRateController` | REMB/loss in, shared target and per-viewer tier out. Pure |
| `LiveVideoEncoder`, `LiveAudioMixer`, `OpusEncoder` | Media |
| `LiveSession`, `LiveController` | Lifecycle; publishes a `LiveStatus` value the UI derives from |
| `LiveStore` | Permanent link, remembered visitors, TURN credentials |
| `docs/live/` | Viewer page, static, no build step |

`LiveController` is the only type `AppState` and the UI talk to. `AppState` tells
it: recording started (with engine), paused/resumed, ended.

### Where it meets the ring buffer work
Designed against `ScreenRecorderEngine` as rewritten in that branch. The recording
owns its encoder there (`VideoLane`), and the stream has its own, so chunk cutting,
forced keyframes and B-frames never interact with streaming.

- Video tap: in `ingestFrame`, **after** overlay compositing and before
  `record(…)`; and in the heartbeat path that re-composites overlays on an idle
  screen. Being ahead of `record` means encoder backpressure in the recording
  never drops stream frames.
- Audio tap: in `ingestAudio`, before `recorder.appendAudio`, for both tracks.
- Time: taps receive the **capture (host clock) time**, never the recording's
  timeline. Pauses do not shorten the stream.
- Pause gate: `isRecorded(time)` already decides by the buffer's own time. The tap
  sits behind the same check, so nothing captured during a pause can reach it.
- `SyntheticSource` (numbered frames, tones, DEBUG only) is the automated test
  input. If names differ after the merge, keep these five rules and adapt.

```swift
protocol CaptureTap: AnyObject, Sendable {   // all called on sampleQueue
    func frame(_ pixels: CVPixelBuffer, capturedAt: CMTime)
    func audio(_ sample: CMSampleBuffer, track: FootageTrack, capturedAt: CMTime)
    func paused(); func resumed(); func ended()
}
// engine: func attach(_ tap: CaptureTap); func detach(_ tap: CaptureTap)
```
`attach` immediately delivers the last frame, stamped now, unless paused: this is
what gives a joiner a picture on an idle screen, and what gives the agent interface
its single still. After `resumed()` the engine delivers its own last frame the same way;
it was captured before the pause, so the pause decision holds. Without this, viewers would
see nothing after a pause until something on the screen changes. A tap may hold at most one frame beyond the call:
ScreenCaptureKit's pool has only five buffers.

## Media

**Stack: libdatachannel 0.25.0 with libjuice and Mbed TLS 3.6.8**, compiled from
vendored source as a local SwiftPM package. See [Alternatives](#alternatives-rejected).

**Video encoder.** Own `VTCompressionSession`, H.264 **Constrained Baseline**, auto
level, no frame reordering, `RealTime`, low-latency rate control enabled.
- Baseline because one stream serves everyone and Firefox offers nothing else
  (spiked: its list has only `42e01f`/`42001f`).
- Low-latency rate control because without it the encoder overshot 4 Mbit/s by more
  than 2× (spiked). With it the target holds; on overload it drops frames.
- `MaxKeyFrameInterval` effectively infinite: keyframes only on demand.
- Half-rate base layer (`BaseLayerFrameRateFraction` 0.5), so a slow viewer can be
  sent every other frame without breaking decoding.
- At most two frames in flight; further frames are dropped, not queued.
- Size, fps and bitrate from the recording. Longest side capped at 4096 px and the
  area at 4096×2304 (H.264 level 5.2) by scaling down; only a 5K+ HEVC recording
  hits this.
- HEVC and GIF recordings stream as H.264 from the same raw frames. A GIF recording
  has no audio, so neither does its stream; its bitrate is the 1.5 Mbit/s master.
- Overlays are already drawn into the frame when the tap sees it.
- Window resizing and follow-focus never change the output size (ScreenCaptureKit
  letterboxes), so the stream's size is constant for a recording.

**Keyframes.** On join, on PLI/FIR, after resume, after a tier change. Coalesced to
one per 500 ms. *Spiked trap:* in low-latency mode the rate controller may drop the
very frame a keyframe was requested for. The request stays pending until a sync
sample actually comes out, and is retried with the last frame.

**Idle screens.** The session re-sends the last frame once a second. *Spiked trap:*
Chrome requests a keyframe after three seconds without a frame, forever, so staying
silent on a static screen costs more than a tiny repeated frame.

**Pause.** Encoding stops, the last frame is dropped, viewers get `paused` on the
data channel and see a status page. Someone joining during a pause connects and sees
the same. On resuming, the
engine re-delivers its last pre-pause frame, which goes out as a keyframe.

**Audio.** `LiveAudioMixer` converts both tracks to 48 kHz stereo float, places them
in a ring by capture time, applies the same mic gain as `AudioMixdown`, and emits
20 ms blocks 60 ms behind real time (missing input is silence, overshoot is
clamped). `AVAudioConverter` encodes Opus natively (spiked, no libopus needed),
128 kbit/s, or 64 for mono.

**A/V sync.** Both RTP clocks derive from the host clock, and both tracks share one
`msid`. libdatachannel's own sender report pairs "now" with the last frame's
timestamp, which bakes each track's pipeline delay into the sync; the shim sends its
own reports, computed from the host clock.

**Bitrate.** One shared target, from the recording's bitrate down to 300 kbit/s.
libdatachannel has no transport-wide congestion control, so the signal is the
browser's REMB. This was the weakest part of the stack and was spiked three ways:
- REMB's absolute value follows what is being sent, not what the link could carry.
  Two controllers that trusted it never recovered after a slowdown.
- What works: **only a fall counts.** If REMB drops by more than 7 %, target = that
  REMB. After 2 s without a fall, +10 % per second, or +3 % near the last ceiling.
  A simulated 1.5 Mbit/s bottleneck was followed within about a second, and the full
  4 Mbit/s were back roughly 7 s after it ended, without a freeze.
- Receiver-report loss above 10 % for 2 s also counts as a fall (×0.85).
- The page also sends loss, freezes and delay from `getStats` every second over the data
  channel, together with a plain `congested` flag that counts as a fall (at most one per 2 s).
  That covers browsers that send no REMB, and the page can be improved later while sold apps
  cannot.

Several viewers: each has its own limit, computed as above. The shared target is the
lowest limit, but a viewer below 40 % of the median is left out and drops to tier 2
(base layer only), then tier 3 (keyframes only, every 5 s, page says "your connection
is too slow"). Back up a tier after 10 s of room. With one viewer the target simply
follows them. The file is never affected.

**Realtime and Quality** are the same stream; the difference is receive buffering, so
each viewer can switch. The Setting is only the default.
- Realtime: `jitterBufferTarget = 0`; late frames are skipped.
- Quality: 3 s buffer. *Spiked trap:* setting 3000 ms at once puts audio 1–2 s out of
  sync with the picture for half a minute, because browsers stretch audio slowly.
  The page sets the audio target and raises the video target along with the audio
  delay actually reached; the offset then stayed constant at 0.05 s (WebKit) to
  0.24 s (Chrome).
- `jitterBufferTarget`: Chrome 124, Firefox 115, Safari 27
  ([MDN data](https://github.com/mdn/browser-compat-data)). Where it is missing the
  switch is hidden and playback is Realtime.
- The retransmission store holds 4 s: `bitrate × 4 s / 1100 bytes`, 512–8192 packets
  (the library's default of 512 is far too short for Quality).

**Cost when nobody watches.** Off: nothing exists. On but not recording: no sockets.
Recording: up to six idle WebSockets with a 25 s ping. No tap, no encoder, no mixer,
no ICE until a peer is connected; all torn down 5 s after the last viewer leaves.

## Protocol

### Relays
Nostr ([NIP-01](https://github.com/nostr-protocol/nips/blob/master/01.md)) over
`wss`, ephemeral kind **24817**, one tag `["x", topic]`, each event signed with a
throwaway key made per connection. Sixteen relays were measured with random content:

| Relay (default table, assumed) | Median round trip | Kept after 1.5 s | Notes |
|---|---|---|---|
| 0 `relay.primal.net` | 20 ms | yes | |
| 1 `relay.snort.social` | 40 ms | no | |
| 2 `nos.lol` | 91 ms | yes | [terms](https://nos.lol/terms.txt): pro bono, as is, bots allowed, no heavy traffic |
| 3 `relay.nostr.net` | 120 ms | yes | |
| 4 `relay.ditto.pub` | 184 ms | no | |
| 5 `offchain.pub` | 229 ms | yes | |

- **Not used:** `relay.damus.io` (rate-limited after 5 events in about a second, then
  a temporary ban), `nostr.oxtr.dev` (blocks), `nostr.mom` (same operator as nos.lol).
- Apart from nos.lol's page, none of these publishes terms in its NIP-11 document.
  Nobody owes us service; the redundancy is the availability plan.
- "Ephemeral" does not mean unstored: relays running strfry keep such events for up
  to 300 s by default and refuse ones older than 60 s
  ([config](https://github.com/hoytech/strfry/blob/master/strfry.conf)). So replies
  must be replay-safe, and a **wrong clock** breaks signaling. On an `OK false`
  mentioning time, take the offset for this relay from the relay's HTTP `Date` header (app) or from
  a same-origin request (page) and retry once.
- Subscriptions use `limit: 0`; duplicates are dropped by event id.
- Pacing per relay: burst 4, then 1 event/s. Signaling is not trickled: each side
  gathers candidates (2 s at most) and sends one description, so a join is 3 events. The 2 s limit is
  essential: with an unreachable STUN or TURN server gathering may not finish at all (spiked).
- Failover: publish to all connected relays, reconnect with backoff 1 s → 60 s. One
  working common relay is enough. After 3 failures in a row a relay rests 10 min.

**Keeping the lists in step.** The page can be updated, sold apps cannot. The relay
table is append-only and numbered, identical in `RelayTable.swift` and
`docs/live/relays.js` (a test compares them). A link carries a bitmap of the relays it
was created with; both sides use *those plus their own current defaults*. New relays
go onto the page before an app that uses them ships. Dead numbers are never reused.
The page must keep understanding every protocol version ever shipped.

### Link
`https://screc.app/live/#` + base64url of 52 bytes (70 characters):

| Bytes | Content |
|---|---|
| 1 | version (high nibble, 1) and kind (low nibble, 0 permanent, 1 recording) |
| 2 | relay bitmap, big endian |
| 16 | secret `S`, random |
| 33 | the Mac's public key `H`, P-256, compressed |

The public key is in the link because a shared secret alone would let anyone holding
the link impersonate the Mac to other viewers. `kind` only selects the page's wording;
the Mac decides by which key the message arrived on.

| | Permanent | Per recording |
|---|---|---|
| `S` and `H` | Created once, stored in `LiveStore` | Created on the first click on the link button, in memory only |
| Valid | During any recording until reset | Until that recording ends or "Stop sharing" |
| New visitor | Waits for approval | Let in; after the first kick, waits |
| End | Reset makes new `S` and `H`, forgets all visitors | Keys erased; the link can never work again |

After "Stop sharing" the next click on the link button creates a fresh per-recording
link. The permanent link is off for the rest of that recording (assumed).

### Encryption
Only primitives both CryptoKit and WebCrypto ship, so no crypto of our own beyond
assembling the standard [HPKE](https://www.rfc-editor.org/rfc/rfc9180) steps in JS.

- `K(label, x) = HKDF-SHA256(ikm = S, salt = "screc-live-v1", info = label ‖ x)`
- Topics: `up = hex K("up")` (to the Mac), `down = hex K("down", V)` (to one visitor),
  `all = hex K("all")` (hint to everyone waiting)
- `V`: the visitor's P-256 key pair, made by the page **per link**, private key
  non-extractable, kept in IndexedDB. It is the visitor's identity.
- Wire = base64url( AES-256-GCM( `K("env")`, random nonce, aad = topic,
  `sender public key (65) ‖ HPKE enc (65) ‖ HPKE ciphertext` ) )
- Inner layer: HPKE **auth mode**, P-256 / HKDF-SHA256 / AES-256-GCM, info
  `screc-live-v1`, aad = topic, plaintext JSON padded to a multiple of 512 bytes

The outer layer hides visitor keys from relays and proves knowledge of the link. The
inner one proves who sent it and keeps names and network addresses from other link
holders. The media's DTLS fingerprint travels inside the inner layer, so neither a
relay nor another viewer can sit in the middle. Media keys are ephemeral (DTLS), so a
leaked link does not decrypt past streams.

### Messages
| Direction | `t` | Fields |
|---|---|---|
| → Mac | `hello` | `sid` (16 random bytes), `name` ≤ 40, `v`, `hn?` (the last proof from the Mac) |
| → Mac | `answer` | `sid`, `hn`, `sdp` |
| → visitor | `prove`, `wait` | `sid`, `hn` (a proof for the next `hello`) |
| → visitor | `full`, `denied`, `slowdown` | `sid` |
| → visitor | `offer` | `sid`, `hn` (16 random bytes), `sdp`, `ice?` |
| → `all` | `live` | none; outer layer only, a hint that is never trusted |

- The Mac offers. Everything after connecting (paused, resumed, ended, kicked, name
  change, viewer count, statistics) goes over the data channel, not over relays.
- **Replay:** the visitor accepts only messages with its current `sid`; the Mac accepts an
  `answer` only once and only for the `hn` it just issued. **A `hello` alone proves nothing**:
  whoever has the link can store those of others and send them again, also during a later
  recording. So it changes nothing anybody can see. A visitor who may enter gets an offer
  next to the connection they have, which ends only when the new one is connected. One who has
  to ask first gets `prove` and says `hello` again with its `hn`; only then the user is asked.
- **Proof:** the time and an HMAC over time, link, key and `sid`, made with a key that lives as
  long as the recording. Good for 150 s, nothing to remember. Of two sessions of a waiting
  visitor the one with the later proof counts.
- **Finding each other:** the page subscribes first, then sends `hello`; it repeats on
  `live`, when its tab becomes visible, and every 60 s (jittered). The Mac sends `live`
  when recording starts. So a page opened early starts by itself.
- **Repeats and reconnects:** the same `sid` again makes the Mac resend its current reply
  (`wait`, `offer`, …), never create a second peer, so a lost message heals itself. A new `sid`
  from a known key (reload, or `reconnecting` after ICE failed) replaces that key's old peer
  once it is connected, and does not count twice against the limit. An offer is void after 15 s
  without an answer, or 20 s after it without a connection.
- **Places:** only viewers the menu bar shows take one. Connections being made are limited
  separately, to 10 per link and 3 per visitor; after that a proof is needed and the oldest
  makes room. If the last place is taken meanwhile, the page is told `full`.
- **Shown first, then served:** no picture and no sound before the viewer is in the status the
  menu bar gets. The tracks are usable earlier, once DTLS is done, and a changed client could stop there.
- **Limits:** one `hello` per key and `sid` per 3 s; one new name per second and 20 messages per second and viewer on the data channel; 20 waiting visitors, further ones get `full`;
  names stripped of control and direction characters; messages over 32 KB dropped.
- **No address before approval:** the Mac's addresses are only in `offer`.

### ICE
- STUN: `stun.cloudflare.com:3478`, documented as
  ["free and unlimited"](https://developers.cloudflare.com/realtime/turn/faq/). Google's
  servers have no published terms and are not used. Without STUN, same-network and IPv6
  viewers still work.
- TURN: optional `host:port`, user, password; UDP only. "Let viewers use this server
  too" is off by default (assumed), because it hands the credentials to every viewer let
  in; the text says so. It is what helps viewers whose network blocks UDP.
- Browsers send `.local` names instead of LAN addresses. The Mac drops these: looking
  them up would trigger the Local Network prompt and the viewer reaches the Mac's own
  address anyway.
- *Local Network permission* ([TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)):
  receiving UDP is free, replying to a LAN address needs consent. So macOS asks when the
  first viewer **on the same network** connects. Needs `NSLocalNetworkUsageDescription`.
  If denied, that viewer fails or falls back to the router; Settings shows a hint.
- libjuice does not enforce relay-only mode (spiked), so there is no "hide my address"
  option to offer.

## UI

### Status item
One `NSStatusItem` is enough (spiked): the button's action reads the event's location
and modifiers. Two items would have a gap, no guaranteed order, and could be separated
by ⌘-dragging or hidden by the notch. New zones go on the **left**; the stop icon stays
rightmost and never moves.

```
[ 👁 2 ⑴ ] [ 🔗 ]  0:42 · 3.1 MB · 30fps  ◉
 viewers    link    everything here stops / ⌥ pauses / ⌥⇧ saves
```

| State | Shown |
|---|---|
| Streaming off, or not recording | Exactly as today |
| Recording, nobody there | Link only |
| Viewers connected | Eye with count, fixed width for two digits |
| Someone waiting | Orange badge with the count, also with no viewers |
| Link clicked | Checkmark for 1.5 s; the link is on the clipboard |
| Relays unreachable | Link dimmed, tooltip says why; clicking still copies |

- `StatusZones.zone(at:layout:)` is pure and tested: `.viewers`, `.link`, `.agent`
  (reserved for the agent interface), `.main`. Modifiers only matter in `.main`. Zones
  use the full height and meet without dead space between them.
- Accessibility: each zone is an accessibility child with its own press action. Every
  action also exists in a menu.
- Viewers menu: waiting visitors first (name, code, Allow/Deny buttons in the row, so
  several can be handled in one go), then connected ones (name, code, duration, Kick),
  then **Stop Sharing**. No floating prompt, as decided.
- Idle menu: **Copy Live Streaming Link** (permanent) below Start Recording, above Recent
  Recordings. During recording the same row, plus Copy Link for This Recording.
- The **code** is four characters derived from the visitor's key and also shown on their
  page, so a name can be checked over the phone. Names are self-chosen.

### Settings → Live
Enable (off; text says that viewers learn your internet address) · Realtime/Quality
default · viewer limit (5, 1–20) with the upload it needs, e.g. "about 21 Mbit/s" = limit × (video +
audio) × 1.05 · permanent link: copy, reset · remembered visitors with Remove · TURN.
Turning it off during a recording equals Stop Sharing.

### Viewer page
Vanilla ES modules, no build step, nothing third-party loaded; the one library
(noble-secp256k1, MIT) is vendored next to it.

States: `invalid link` → `ready` (name field, **Watch** button) → `connecting` →
`waiting for approval` / `not live yet, starts by itself` / `full` → `playing` →
`paused` / `reconnecting` / `too slow` → `ended` / `removed` / `denied` /
`no direct connection` (after 20 s of ICE; explains it in plain words and suggests
another network or asking the host to add a TURN server) / `browser not supported`.

- The Watch click is what permits sound. A remembered visitor on the permanent link who
  comes back connects at once; if the browser then refuses sound, playback starts muted
  with a large "Turn sound on".
- `not live yet` cannot be told from "link was reset", so its text mentions both.
- Details panel: resolution, fps, bitrate, delay, loss, direct/relay.
- Needs WebRTC H.264, WebCrypto P-256 and IndexedDB, detected at runtime. Expected: Safari
  15+, Chrome and Firefox of the last two years; only current engines were tested. Without IndexedDB (some private windows) the key lives in memory.
- Policy in a `<meta>` tag, since GitHub Pages sends no custom headers:
  `default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; media-src
  blob: mediastream:; connect-src 'self' wss://<each relay>; base-uri 'none';
  form-action 'none'`. `frame-ancestors` does not work in a meta tag, so the page refuses
  to run when framed. `<meta name="referrer" content="no-referrer">`, `noindex`.

## Threat model

| Who | Can | Cannot |
|---|---|---|
| Relay operator | See both sides' IP addresses and that they exchange messages; recognise them as screc users (browsers send `Origin: https://screc.app`, and the event kind is distinctive); times and sizes; follow a permanent link over time by its topic; drop or delay messages | Read names, addresses inside messages or media; impersonate anyone; learn the link |
| Anyone else subscribed to a relay | See random-looking topics, times and sizes of all screc events | See IP addresses, or anything above |
| Holder of either link | Ask for approval; see that something is being recorded, and stills of at most 32 × 18 pixels, unless switched off; flood up to the limits, fill the waiting list with keys of their own; send other visitors' messages again; with much computing, ask under another visitor's code | Watch or learn the Mac's address before Allow, impersonate the Mac or another visitor, read their messages, disconnect anybody or change a name by replaying |
| Allowed viewer | Record what they see; learn the Mac's IP; learn TURN credentials if shared | See other viewers' names or addresses |
| STUN / TURN operator | See IP addresses; TURN also sees encrypted traffic | Decrypt media |
| Whoever controls screc.app (GitHub, DNS, repo access) | Serve a changed page that steals keys from the links opened on it | Decrypt streams opened before |
| Another program of the same macOS user | Read `LiveStore` and thus the permanent link; it can read the recordings too | |

The app sets a generic User-Agent on relay connections; URLSession's default would name the
app and system version.

The page host is the real trust anchor, as with any browser-based encryption. Mitigation:
no third-party scripts, tiny readable source, public repository.

`LiveStore` is a JSON file with mode 0600 in Application Support (assumed). The Keychain
would ask for permission again after every ad-hoc rebuild from source.

**Parsing hostile input:** SDP, STUN, DTLS and RTCP from approved viewers reach C/C++ code.
Limit SDP to 16 KB, accept it only after approval, build the package with
`_FORTIFY_SOURCE`, and follow upstream security releases.

## Privacy, App Store, licences

**These sentences become false and must change in the same release:**
- `docs/privacy/index.html`: "transmits nothing, and makes no network requests at all",
  "screc never uploads them", "Third parties: None", and the date.
- `docs/APPSTORE.md` and the live listing: "no network access of any kind" (§2),
  §3 *Privacy answers*, and "The app makes no network requests" in the review notes (§4).

New privacy text says: off by default; when on and recording, encrypted connection
messages pass through public relays, which see the IP addresses of both sides, can tell that
screc is being used, and may keep the messages for minutes;
video and sound go directly to people let in, who learn the IP address; Cloudflare's STUN
server sees the address; the developer receives nothing; a TURN server only if entered.

**Privacy label.** Apple defines collecting as transmitting data so that "you and/or your
third-party partners" can access it "for a period longer than what is necessary to service
the transmitted request in real time", and partners as vendors "whose code you've added"
([details](https://developer.apple.com/app-store/app-privacy-details/)). Relay operators
receive only ciphertext and are not such partners, so *Data Not Collected* looks right.
That is the user's declaration to make.

**Export compliance, blocks shipping, not development.** The app will contain Mbed TLS and
libSRTP. Apple's table lists "an industry standard algorithm, not provided within the Apple
operating system" as requiring a **French encryption declaration** when distributed in
France ([reference](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption)).
`ITSAppUsesNonExemptEncryption: NO` can therefore not simply stay. On the branch the key is
**removed** (assumed), so App Store Connect asks at the next upload instead of the build
carrying a wrong answer. Apple also mentions a possible year-end self-classification report
to the US government.

**Entitlements** for the store build: `com.apple.security.network.client` and
`com.apple.security.network.server`. Both are needed (spiked): without `server` even an
outgoing-only UDP socket fails to bind.

**Licences:** libdatachannel and libjuice MPL-2.0 (file-level: changes to *their* files
must be published, which the public repository does; the app stays under its own terms),
libSRTP and usrsctp BSD-3, Mbed TLS Apache-2.0, plog, libsecp256k1 and noble MIT. All fit
the App Store. Needs `THIRD-PARTY.md`, a note in LICENSING.md, and an Acknowledgements
view in the app, since the binary licences ask for it. OpenSSL is avoided: it is on Apple's
[list](https://developer.apple.com/support/third-party-SDK-requirements/) of SDKs that need
a privacy manifest.

## Alternatives rejected

| Alternative | Why not |
|---|---|
| **libwebrtc** (prebuilt M159, stasel/WebRTC; webrtc-sdk) | Best bandwidth estimation and TURN over TCP/TLS. But 12.7 MB arm64 / 16.6 MB x86_64 against 3.5 MB for our whole test app; one encoder per connection by design, so sharing one H.264 stream means faking an encoder factory; third-party binaries in a project that promises to build from source. **The fallback if REMB proves inadequate on real networks** |
| **WebKit's WebRTC in a hidden web view** | No third-party crypto and no Local Network prompt. But it cannot take our encoded H.264: decode plus one encode per viewer, against the shared-stream decision, in a hidden view macOS may throttle |
| **str0m** (Rust), **Pion** (Go) | Good estimators, but a second toolchain for everyone building from source |
| libdatachannel with OpenSSL or GnuTLS | Larger, privacy-manifest duty, LGPL for GnuTLS |
| libdatachannel as a binary or via CMake | Breaks "two commands build a clean clone" |
| libnice instead of libjuice | Would add TURN over TCP/TLS, but brings GLib, LGPL |
| **MQTT brokers** | [EMQX](https://www.emqx.com/en/mqtt/public-mqtt5-broker) "Prototype, learn, and test"; [HiveMQ](https://www.hivemq.com/mqtt/public-mqtt-broker/) "not intended for private or production data"; [Mosquitto](https://test.mosquitto.org/) "do not abuse or rely upon it". Would avoid the secp256k1 dependency |
| WebTorrent trackers | Fixed message shape made for swarms, few operators |
| Trystero | JavaScript only; its relay list and pacing informed ours |
| Shared secret only, no key in the link | Any link holder could pose as the Mac |
| Two status items | See Status item |

---

# Spike results

Run 2026-12-29 on macOS 27.2.1 (M3 Max), Xcode 27.3, outside the repo, with generated
pictures, a sine tone and random keys.

**What left this Mac:** the relays received random-looking events only, but the encrypted
offers and answers inside them contained this Mac's network addresses, as WebRTC requires.
The keys were random and lived only in the test (the link was printed to a local log). Relays
and Cloudflare's STUN server saw the public IP address, as any server does.

| # | Question | Result |
|---|---|---|
| 1 | Does the stack build? | **Yes.** All C/C++ from source as a SwiftPM package, used by a Swift 6 language mode app through XcodeGen and `xcodebuild`, target macOS 15, universal. Stripped test app 3.5 MB arm64, 3.7 MB x86_64. About 25 s for the package with 2 jobs. Upstream sources unmodified; one Mbed TLS config switch |
| 2 | x86_64 | The x86_64 slice **ran under Rosetta** and streamed to Chrome. Not run on an Intel Mac |
| 3 | Own H.264 → browser via public relays | **Yes**, 2560×1440 at 30 fps, colours checked by reading pixels back. Chrome Canary 162 (first run playing 1.1 s after load, later 0.3–0.6 s), Firefox 162.0.2, and a WKWebView (WebKit, not Safari itself) |
| 4 | Encrypted signaling | CryptoKit's HPKE and the ~40-line WebCrypto version interoperate; the JS also reproduces the official RFC 9180 test vector (P-256, AES-256-GCM, auth) |
| 5 | Content policy | Page ran under the meta policy above, unchanged |
| 6 | Late join on a static screen | Playing 0.33 s after load |
| 7 | Bitrate adaptation | Worked with the third controller, see *Bitrate*. The bottleneck was simulated in-process and retransmissions bypassed it, so real links will be harsher |
| 8 | 5 % simulated loss | 0 lost after retransmission, no freeze. Here too the retransmitted packets themselves were never dropped |
| 9 | Opus and sync | Native encoder works; tone found in the browser at the right pitch |
| 10 | App Sandbox | A sandboxed, ad-hoc signed `.app` started by LaunchServices streamed with both network entitlements, failed without `server` |
| 11 | One status item | Zones and modifiers read correctly from synthetic events in-process |
| 12 | TURN | Mostly unproven. Against a local TURN server on 127.0.0.1 libjuice allocated a relay address, but ICE then chose the direct path, so no media went **through** it. Twice, with the server on the LAN address, allocation got no answer (cause unknown, the macOS firewall is on), and no offer was ever sent because the spike waited for gathering to complete |
| 13 | Relays | Table above. 12 random messages each to 16 relays; `relay.damus.io` temporarily banned this address for it |

**Not tested:**
- Any second machine or network: no NAT traversal, no real Wi-Fi or mobile link. Everything
  ran on one Mac, partly looping through the router's public address.
- Safari itself, iOS, Android, Windows, Intel hardware.
- The Local Network prompt and the macOS firewall prompt. LAN candidates were removed in the
  sandbox test on purpose, to leave no dialog on the user's screen.
- Real clicks on the status item, VoiceOver.
- Dropping the enhancement layer for one viewer (the encoder accepts the setting and browsers
  decode the stream; nothing was dropped).
- ScreenCaptureKit as source, CPU and energy cost, long runs, App Store upload.

The spike code is in the session scratchpad under `livestream/`
(`/private/tmp/claude-501/s/896286711170/scratchpad/livestream`), which a reboot clears.
What matters is in [Appendix](#appendix-vendored-package).

---

# Implementation plan

Branch `feature/streaming-and-agents`, from `main` **after** the ring buffer work is merged.
One commit per milestone. **[S]** marks files shared with the agent interface: whoever comes
first builds the shared part exactly as described, the other extends it.

## Rules for the unattended session
- Reserve memory with oomph before every build; `-jobs 2`. Release your own reservation by
  id, never `all`. Never build libwebrtc.
- Never start, stop or signal the user's running screc, never touch its preferences
  (`app.screc`) or `/tmp/screc`. Test through `LiveHarness` (L0), which has its own identity.
- Automated tests use the local mock relay. Public relays only in L5's smoke test: at most
  10 events, random content.
- Start browsers headless with a profile in the scratchpad. Do not change Safari's settings.
- Do not push, merge, upload, or edit the live App Store listing.
- **General stop condition:** a check still failing after three different fixes. Commit what
  is green, write what failed into this file under "Implementation log", and continue with the
  next milestone that does not depend on it. The dependency is given with each one.
- The feature must stay invisible while the switch is off. If a milestone after L6 cannot be
  finished, leave the switch out of Settings rather than ship half a feature.

Standard check **T** after every milestone (must pass, no new warnings in our own files):
```bash
xcodegen generate
xcodebuild -project screc.xcodeproj -scheme screc -configuration Debug -derivedDataPath build-tests -jobs 2 test
```

## L0 · Vendored package and harness
*Needs: nothing.* `Packages/ScrecRTC/**`, `tools/vendor-rtc.sh`, `project.yml`,
`tools/live-harness/main.swift`, `THIRD-PARTY.md`, `.github/workflows/build.yml` (unchanged,
must still pass).
- Vendor per the appendix, with commit ids and licence files. Shim target `CScrecRTC` with a
  plain C header; Swift imports nothing else.
- `LiveHarness`: command line target, bundle id `app.screc.liveharness`, not embedded in the
  app and not part of the `screc` scheme's archive.

Checks: T; then
```bash
C="$SCRATCH/clean"; rm -rf "$C"; git clone -q . "$C" && cd "$C" && xcodegen generate && \
xcodebuild -project screc.xcodeproj -scheme screc -configuration Release -derivedDataPath build -jobs 2 \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO build
lipo -archs build/Build/Products/Release/screc.app/Contents/MacOS/screc      # both
codesign --verify --deep --strict build/Build/Products/Release/screc.app
```
and `tools/vendor-rtc.sh` run into a temp folder reproduces `Packages/ScrecRTC` (`diff -r`).
**Stop:** if the clean clone does not build, stop the whole feature; everything needs this.

## L1 · Crypto, link, relay table
*Needs: L0 (libsecp256k1).* `screc/Live/{LiveLink,LiveCrypto,NostrEvent,RelayTable}.swift`,
`docs/live/{hpke,link,nostr,relays}.js`, `docs/live/vendor/noble-secp256k1.js` + licence,
`screcTests/Live*Tests.swift`, `screcTests/Fixtures/live-vectors.json`,
`tools/live-e2e/vectors.mjs`.
- The fixture holds the RFC 9180 vector (kem 16, kdf 1, aead 2, mode 2 from the
  [CFRG file](https://github.com/cfrg/draft-irtf-cfrg-hpke/blob/master/test-vectors.json)),
  BIP-340 vectors, and envelopes and links made by each side for the other.

Checks: T; `node tools/live-e2e/vectors.mjs` opens Swift's envelopes, Swift tests open JS's;
wrong topic, wrong sender, flipped bit, truncated link and unknown version are all rejected;
relay tables match. **Stop:** if the vectors fail, stop here: L2–L9 depend on it.

## L2 · Protocol logic and rate controller
*Needs: L1 for types.* `screc/Live/{LiveProtocol,LiveRateController}.swift`, tests. No I/O,
time injected.

Checks (unit tests): approval, deny, remember, kick, block for the recording, first kick on a
per-recording link, viewer limit, reset, stop sharing; replayed `hello` and `answer`; 1000
`hello`s stay within the limits. Repeated `hello` with the same
`sid` resends without a second peer; a new `sid` replaces the old peer without using a second
place; the 30 s timeout frees one. Controller, against a small closed-loop link model (REMB
depends on what is sent, so a recorded trace proves nothing): capacity 4 M → 1.5 M → 4 M
reaches ≤ 1.6 M within 2 s and ≥ 3.8 M within 20 s; steady REMB just above the sent rate never lowers
the target; one very slow of three viewers does not drag the others down.
**Stop:** general.

## L3 · Shared capture tap [S]
*Needs: ring buffer merged.* `screc/Core/CaptureTap.swift`, `screc/Core/ScreenRecorderEngine.swift`,
`screc/Core/SyntheticSource.swift` (new option: freeze after N frames; it moves forever
otherwise), harness, always built in Debug because the synthetic source is `#if DEBUG`.
Interface and five rules as in *Where it meets the ring buffer work*. Build this first
if the agent interface is worked on in parallel.

Checks: T; harness with `.synthetic` and two taps: both see every frame number once, times
strictly increasing; none carries a capture time inside a pause; attaching while running
delivers a frame within 50 ms, attaching while paused none
until the resume, then one within 50 ms; the same for an attached tap after pause and resume on a
**frozen** source; the MP4 made with and without taps
passes the ring buffer plan's `ffprobe` checks and has the same frame count (±1).
**Stop:** if recording output changes in any way, revert; L4 can continue against
`SyntheticSource` directly.

## L4 · Live media
*Needs: L0, L3.* `screc/Live/{LiveVideoEncoder,LiveAudioMixer,OpusEncoder}.swift`, tests.

Checks: harness writes the H.264 to a file: `ffprobe` shows Constrained Baseline, no B-frames;
`ffmpeg -v error -f null -` is clean; clean as well with every enhancement frame removed; a
requested keyframe appears within 3 frames even at 300 kbit/s with noise; rate within 15 % of
4 and 1 Mbit/s over 10 s. Mixer: tones on both inputs at different start times come out at the
right times (±5 ms) with the right gain; a gap becomes silence.
**Stop:** if frames without the enhancement layer do not decode, drop tier 2 (go straight to
tier 3), note it, continue.

## L5 · Relays and peers
*Needs: L1, L2, L4.* `screc/Live/{RelayPool,RTCPeer,LiveSession}.swift`, shim (sender reports,
send-time extension, loss, REMB, simulated bottleneck for tests only),
`tools/live-e2e/{relay,run,cdp}.mjs`.
- `relay.mjs`: mock Nostr relay without npm packages; can drop, delay, duplicate, store,
  reject for clock, go down. It also serves the page with its relay list and policy replaced.

Checks: `node tools/live-e2e/run.mjs --suite core` (Chrome Canary headless, harness as host):
picture within 3 s with frame numbers advancing;
a join with a black-holed STUN/TURN address still connects directly within 6 s; picture returns
after pause and resume on a frozen source; reload while watching leaves one viewer; second viewer on a static source; 3 viewers;
one relay down; duplicated and replayed events; host clock off by 10 min; wrong answer
fingerprint does not connect; tone pitch right; |A/V offset| < 150 ms in Realtime; bottleneck
scenario of L2 live. After the last viewer leaves, no encoder and no tap after 6 s. 20 joins
and leaves leave thread count and memory flat (`leaks` reports none of ours).
Then once `--suite public-smoke`: one join through the real relays.
**Stop:** if Chrome does not play, stop the feature and report. If only the public smoke test
fails, note it and continue.

## L6 · Controller, store, app wiring [S]
*Needs: L5.* `screc/Live/{LiveController,LiveStore}.swift`, `screc/Core/{AppState,DefaultsKey}.swift`,
`screc/App/AppDelegate.swift`, `Config/screc-mas.entitlements`, `project.yml` (local network text,
encryption key removed).

Checks: T; store tests in a temp folder (mode 0600, survives a corrupt file); harness as a
sandboxed, ad-hoc signed `.app` with the store entitlements streams through the mock relay on
127.0.0.1, with `typ host` candidates removed on both sides and Cloudflare STUN, as in the spike,
so that no Local Network dialog appears (if a dialog or the network prevents it, log that and
continue); with the switch off
`lsof -nP -i -a -p <pid>` lists nothing, also while recording; on and idle likewise; on, recording,
unwatched: only relay sockets. `plutil -lint` the entitlements file; an unsigned store
build does not embed it, so the sandboxed harness is the actual proof.
**Stop:** general.

## L7 · Status item and menus [S]
*Needs: L6.* `screc/UI/{StatusZones,StatusItemController,ViewersMenu}.swift`, tests.
Shared: `StatusZones` including `.agent`.

Checks: zone tests for every state, edge pixels, 0/9/10/99 viewers; `.main` with none, ⌥, ⌥⇧ maps
to stop, pause, save; modifiers elsewhere do nothing; the item's width stays constant while numbers
change; with streaming off a rendered image of the item is identical to the one before this
milestone; every zone has an accessibility child with label and press action. Render all states to
PNG in the scratchpad and look at them, light and dark.
**Stop:** if the click on stop is not certain in every state, leave the zones out and put link and
viewers in the menu only.

## L8 · Settings [S]
*Needs: L6.* `screc/UI/Views/{LiveSettingsView,AcknowledgementsView}.swift`, `SettingsView.swift`
(one added section; the agent interface adds its own next to it).

Checks: T; view-model tests for upload estimate, TURN field parsing (accepts `turn:`, rejects
`turns:` and `transport=tcp` with the reason), reset with confirmation, remove visitor; screenshots
through `tools/rendershot.swift` or `ImageRenderer`, reviewed.
**Stop:** general.

## L9 · Viewer page
*Needs: L5.* `docs/live/{index.html,live.css,app.js,session.js,quality.js}`, `tools/live-e2e` suite
`page`.

Checks: every state listed under *Viewer page* reached against harness and mock relay, screenshot of
each at 390×844 and 1440×900, light and dark; no console errors, no policy violations; no request
leaves localhost; reload keeps the identity, a second link gets a different one; Quality reaches 3 s
with |A/V offset| < 300 ms throughout; the page refuses to run in a frame; Firefox from a scratch
download if available. **Stop:** general; the page must at least play, pause and end properly.

## L10 · Documents
*Needs: whatever got finished.* `docs/privacy/index.html`, `docs/index.html` (feature mention),
`docs/APPSTORE.md`, `README.md`, `CHANGELOG.md`, `LICENSING.md`, `DESIGN.md`, `docs/RELEASING.md`
(publish the page before the app). Texts as in *Privacy, App Store, licences*.

Checks: `grep -rniE "no network|transmits nothing|never uploads" README.md docs` finds only
sentences that are still true; links resolve; HTML validates. Pushing `main` publishes `docs/`, so
none of this may reach `main` before the user has reviewed it. **Stop:** none.

## L11 · Final pass
T; release and store configurations build; L0's clean clone again; all e2e suites; then a review
of the whole diff for: anything sent while paused, off or unapproved; retained buffers; main-thread
work. Fill in the implementation log: done, not done, differences from this plan.

# Only the user can do this

1. **Two real networks:** a viewer on mobile data, one behind a company firewall, one on the same
   Wi-Fi. This is the biggest open risk: how often a direct connection works, and how REMB behaves.
2. Real browsers: Safari on Mac and iPhone, Chrome on Android and Windows, sound included.
3. The Local Network prompt (allow and deny) and the macOS firewall prompt, with a properly signed
   build. Ad-hoc builds lose the permission whenever they are rebuilt.
4. Click the status item for real, with the notch and a crowded menu bar; VoiceOver.
5. One long real recording with viewers: heat, battery, and that the recording drops no more
   frames than unwatched. ScreenCaptureKit's five buffers are then shared by the recorder, the
   stream and perhaps an agent, which the synthetic source cannot test.
6. App Store Connect: encryption questions and, if selling in France, the French declaration;
   privacy label; new description and review notes (with a demo video); TestFlight.
7. Read the privacy page, then merge and push: that publishes `screc.app/live`.

# Open questions

All have an assumed default that the implementation uses; none blocks it.

| # | Question | Assumed |
|---|---|---|
| 1 | Export: file the French declaration, or not sell in France? | Undecided; key removed from Info.plist so App Store Connect asks |
| 2 | Relays: only Nostr, no MQTT? | Yes, six relays |
| 3 | "Stop sharing" also silences the permanent link until the next recording? | Yes |
| 4 | Pass TURN credentials to viewers? | Off, with an explained checkbox |
| 5 | HEVC presets have low bitrates; H.264 looks worse at the same rate. Raise the stream's? | No, use the recording's bitrate as decided |
| 6 | One very slow viewer among several: leave them behind rather than lower everyone's quality? | Yes, below 40 % of the median |
| 7 | Show the four-character code next to names? | Yes |
| 8 | Keep the permanent link in a private file instead of the Keychain? | Yes |
| 9 | Remembered visitors join without any notice beyond the viewer count? | Yes |
| 10 | Privacy label stays "Data Not Collected"? | Drafted that way; the user declares it |
| 11 | Quality buffer length | 3 s |

# Appendix: vendored package

| Component | Version | Commit |
|---|---|---|
| libdatachannel | v0.25.0 | `af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc` |
| libjuice | submodule | `9924b454794e00237192c799b7d07d9c7b00af2e` |
| libSRTP | submodule | `d33b8ffb1491a0b4b58a206889f09800cf7310ab` |
| usrsctp | submodule | `6a768c4618ca2442cfda21064075f84ff94c1863` |
| plog | submodule | `94899e0b926ac1b0f4750bfbd495167b4a6ae9ef` |
| Mbed TLS | mbedtls-3.6.8 | `82e69999f91126589a28b70dd75b69fbcabe2711` |
| libsecp256k1 | v0.7.1 | `1a53f4961f337b4d166c25fce72ef0dc88806618` |
| noble-secp256k1 (page) | 3.3.0 | npm |

Mbed TLS must be 3.6.6 or later: Firefox splits its DTLS ClientHello and older versions refuse
that ([libdatachannel #1520](https://github.com/paullouisageneau/libdatachannel/issues/1520)).
The 4.x series was not tried. Sources total about 17 MB, 4.3 MB compressed; Mbed TLS (8 MB) can be
trimmed.

What made it build (every target needs an explicit `module.modulemap` naming one header):

| Target | Sources | Settings |
|---|---|---|
| `CMbedTLS` | `library`, `3rdparty/{everest,p256-m}` without `everest/library/{legacy,kremlib,Hacl_Curve25519.c}` | define `MBEDTLS_SSL_DTLS_SRTP` in `mbedtls_config.h`; search paths `library`, `3rdparty/everest/include{,/everest,/everest/kremlib}`, `3rdparty/p256-m/p256-m{,/include}` |
| `CSRTP` | `srtp/srtp.c`, `crypto/{kernel,math,replay}`, `cipher/{cipher,cipher_test_cases,null_cipher,aes_icm_mbedtls,aes_gcm_mbedtls}.c`, `hash/{auth,auth_test_cases,null_auth,hmac_mbedtls}.c` | `HAVE_CONFIG_H` and a handwritten `crypto/include/config.h`: `MBEDTLS`, `GCM`, `CPU_CISC`, `HAVE_*` for the POSIX headers, integer types, `inet_aton`, `inet_pton`, `sigaction`, `usleep`, `HAVE_INLINE`, `SIZEOF_UNSIGNED_LONG(_LONG) 8`, `PACKAGE_VERSION/STRING` |
| `CUSRSCTP` | `usrsctplib` | `__Userspace__`, `SCTP_SIMPLE_ALLOCATOR`, `SCTP_PROCESS_LEVEL_LOCKS`, `HAVE_{SYS_QUEUE_H,NETINET_IP_ICMP_H,NET_ROUTE_H,STDATOMIC_H,SA_LEN,SIN_LEN,SIN6_LEN,SCONN_LEN}`, `__APPLE_USE_RFC_2292`; unsafe flags `-w -fno-modules` (clashes with the SDK's `netinet` module otherwise) |
| `CJuice` | `src` | `JUICE_STATIC`, `NO_SERVER` (leave it out in a test build to get a local TURN server) |
| `CDataChannel` | `src`; plog headers | C++17; `RTC_STATIC`, `RTC_EXPORTS`, `RTC_ENABLE_WEBSOCKET=0`, `RTC_ENABLE_MEDIA=1`, `RTC_SYSTEM_SRTP=0`, `USE_MBEDTLS=1`, `JUICE_STATIC`; search paths `include/rtc`, `src` |
| `CSecp` | `src/{secp256k1,precomputed_ecmult,precomputed_ecmult_gen}.c` | `ENABLE_MODULE_{EXTRAKEYS,SCHNORRSIG}`, `ECMULT_WINDOW_SIZE=15`, `COMB_BLOCKS=11`, `COMB_TEETH=6` |

Unsafe flags are fine for a local package, not for a remote one.

Shim notes: the Mac offers `H264/90000` with `level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e034`
and Opus; feed length-prefixed NAL units (`NalUnit::Separator::Length`) with SPS and PPS before
each keyframe; handler chain packetizer → sender reports → NACK responder → PLI → REMB → loss →
abs-send-time, which has to be written by us (REMB's delay estimate needs it) and registered with
`addExtMap`; `disableAutoNegotiation`, then `setLocalDescription(Offer)` and send the
current local description when gathering completes **or after 2 s, whichever is first**. The
spike waited for completion only, and an unreachable TURN server then stalled the join for good.

# Implementation log

2026-12-29, first session: L0 to L2, before the ring buffer work was merged.

## L0
Done. Checks, on macOS 27.2.1 with Xcode 27.3:
- T: 33 tests pass, no warnings in our files.
- Clean clone: builds universal in 77 s, `lipo` shows `x86_64 arm64`, `codesign --verify` passes.
- `tools/vendor-rtc.sh` into an empty folder gives the committed package byte for byte. After a build,
  `diff` needs `-x .swiftpm`, an empty folder Xcode creates.
- Extra: `LiveHarness selftest` connects the shim to a second peer in the same process on 127.0.0.1
  (ICE, DTLS, SRTP, data channel, keyframe request, 20 connections in a row). Passes in Debug, and in
  Release on arm64 and on x86_64 under Rosetta.
- Not checked: CI itself (Xcode 16.4), since nothing was pushed.

Choices:
- `Vendor/` holds upstream files only and is rebuilt by the script; `Package.swift` and `Sources/` are
  ours. Of the upstream trees only C/C++ files and licences are copied, without tests and benchmarks.
- Swift sees libsecp256k1 only through `shim.h` as well. The peer that answers in the self-test is a
  separate product, `ScrecRTCLoopback`, that only the harness links.
- Vendored targets are compiled with `-w`, so that T can show warnings of our own.
- The linker keeps the package in the app although nothing uses it yet: about 4.7 MB (arm64), stripped.
- The shim has what the self-test needs. Its own sender reports, send-time extension, REMB, loss, TURN and
  the test bottleneck come with L5.
- `build-tests/`, the folder check T builds in, is now ignored by git.

## L1
Done. Checks:
- T: 50 tests pass (17 new), no warnings in our files.
- `node tools/live-e2e/vectors.mjs`: 89 of 89 checks pass, among them the RFC 9180 vector sealed and
  opened, all 19 BIP-340 vectors, and Swift's link, envelopes, hint and event.
- The Swift tests read the same things made by the page's code. CryptoKit cannot be given an ephemeral
  key, so Swift only opens the RFC vector, and signs only the BIP-340 rows with 32-byte messages.
- Rejected on both sides: wrong topic, wrong sender, flipped bit, truncated link, unknown version. The
  tests also re-seal tampered contents with a correct outer layer, so that the inner layer is really tested.
- Relay tables match (Swift test and `vectors.mjs`).

Choices:
- Relay `n` is the bit of value `1 << n` in the bitmap.
- Padding is spaces after the JSON. Base64url is decoded strictly, so a link has one spelling.
- A retired relay stays in the table with `current: false` and is used only when a link names it.
- The visitor's four-character code is `K("code", V)`: the low 5 bits of the first 4 bytes, in an alphabet
  without 0/O and 1/I. That is 20 bits, enough to tell people apart but not a security boundary.
- Incoming events are dropped unless their id is the hash of their contents, so that a relay cannot use a
  forged copy to make us discard the real one as a duplicate. Their signatures are not checked.
- The fixture is written by `vectors.mjs --build` from the official files and `LiveHarness vectors`.

## L2
Done. T: 90 tests pass (40 new), no warnings in our files. Every case in the list of checks has a test.
The controller against the link model, with the slowdown lasting 5 to 20 s in steps of 0.5 s, for a link of
exactly 4 Mbit/s and again for one of 6 Mbit/s (same figures):

| | Required | Measured, worst of 31 |
|---|---|---|
| 4 → 1.5 Mbit/s: target ≤ 1.6 M | 2 s | 0.7 s |
| Back to 4 Mbit/s: target ≥ 3.8 M | 20 s | 16.0 s (best 8.5 s) |
| A viewer with 0.3, 0.5, 0.8, 1.2 or 1.5 Mbit/s joins two fast ones, first 120 s | others unaffected | target stays at 4 M; left behind after 3.8 s |
| Link slows to 1 Mbit/s while the screen is still, then things move | none given | target below 1.1 M after 3.6 s |

These figures are from a model written for the test. How real browsers and networks behave is still open.

Differences from the design, all in the controller:
- A REMB fall counts only if the new value is **below what is being sent**. Otherwise a still screen, or a
  target lowered for somebody else, looked like congestion. The session therefore passes in the video bitrate
  sent to that viewer over the last 0.3 s.
- REMB that **stays** below 90 % of what is sent for 1.5 s without climbing counts as well, and at most halves
  the limit each time. A link that is too slow from the start never shows a fall.
- Falls are measured from the highest value since the last fall, so that a slide in small steps counts.
- "Near the last ceiling" is 0.9 to 1.15 times the ceiling.
- For its first 5 s a new viewer does not lower the shared target, unless nobody has been there longer. It
  takes about 4 s to tell that a link is too slow; without this, each slow newcomer cost everyone a moment
  at half the bitrate. A viewer coming back to tier 1 is treated the same.
- A viewer left behind goes from tier 2 to 3 if it is still congested 2 s later. Coming back to tier 1 it
  starts at the shared target, so that trying again lowers nobody's quality.

Choices in the protocol:
- Deny lasts for the recording, like a kick; otherwise the visitor could ask again at once.
- Only a kick on the per-recording link makes that link ask for approval. Whoever had been connected on it may
  still reload.
- An approval given while the stream is full is kept: `full` now, let in at the next `hello`.
- Resetting the permanent link disconnects its viewers. Removing a remembered visitor does not; they have to
  ask at their next `hello`.
- Waiting visitors who send no `hello` for 150 s are dropped, so that closed tabs do not fill the 20 places.
- Replies other than offers are limited to a burst of 20, then one per second. Beyond that they are dropped
  silently, and the page's next `hello` gets one.
- Messages have their own file, `LiveMessages.swift`.

For L4 and L5: tier 2 may rarely help. A viewer is left behind below 40 % of the median, while the model
assumes that every other frame still needs 60 % of the bitrate. When the encoder uses its full target, such a
viewer cannot keep up in tier 2 either and alternates between tiers 2 and 3. Measure the real share of the
base layer in L4, then choose the thresholds.

For L9: after Stop Sharing, visitors still waiting are not told anything, since no reply is sent once the
links are closed. The page needs to fall back to "not live yet" when its repeated `hello` stays unanswered.

In `project.yml` the test sources of this feature are listed before the others, so that merging that branch
does not conflict.

2026-12-29, second session: L3 to L5, with the ring buffer work merged.

## L3
Done, for both features: `CaptureTap`, `attach`, `detach`, `currentFrame()`, `syntheticFrameLimit`. T: 138 tests
pass (7 new), no new warnings. `LiveHarness tap <folder>` records the synthetic screen with the real engine
(1280×720, 30 fps, both audio tracks). All its checks pass:

| Check | Result |
|---|---|
| Two taps see every number once, times strictly increase | 153 frames each, identical; the one repeat is the picture sent on resuming |
| Nothing captured in a pause, picture or sound | none |
| Attached while running, moving source | 28.9 ms, most of it waiting for the test source, which draws on the same queue |
| Attached while paused | nothing before the resume, then 0.5 ms |
| Frozen source: attached / after pause and resume | 0.2 ms / 0.4 ms; `currentFrame()` keeps its number |
| Click on a still screen | number rises 30 → 42 → 43; drawn for the taps, then gone |
| Recording with and without taps | 150 and 150 frames; 1800 and 1800 over 60 s with one tap blocked for 0.5 s per frame; no number missing |
| `ffprobe`, `ffmpeg` | start 0, times unique, AAC present, no decode errors, also across a pause |

Choices:
- What taps see is decided in `CaptureTaps`, a value of its own that the unit tests cover. The engine only
  reports to it, in the ingest, heartbeat, pause, resume and stop paths. Nothing flows back into the recording.
- A repeat stamped "now" can overtake a frame captured a moment earlier. That frame is moved 1/90000 s behind the
  repeat instead of being dropped, because it may be the last one for a long time.
- A frame from just before a pause that arrives after it is recorded as before; taps get it on resuming.
- Attaching during a pause calls `paused()` at once, after the end `ended()`.
- The comparison stops the source after a fixed number of frames. By wall clock the counts differed by up to 2
  because the source's timer ran late, with and without taps.
- `ffmpeg` needs `-fps_mode passthrough`: otherwise it rounds times to whole frame intervals and complains about
  two frames the timer put close together.

**Existing bug confirmed, not fixed:** as suspected in the agent plan, a recording repeats a click that is long
over. With the mouse button held while the screen stops changing, the footage ends with the ring still drawn
(`stale-click.mp4`). Setting `lastFrame = fresh` in the heartbeat's overlay branch would fix it. Left alone because
this milestone must not change recordings. Taps and `currentFrame()` are not affected.
*Fixed since, see “Two bugs before L7”.*

The harness lists the engine's sources one by one. When the agent branch is merged, `CaptureAnchorWindow.swift`,
which its engine uses, has to be added there.

## L4
Done. T: 148 tests pass (10 new); the one warning, in `ClipJoiner.swift`, is older and fixed on the agent branch.
`LiveHarness media <folder>` encodes the synthetic screen in real time and has ffprobe and ffmpeg inspect the files.

| Check | Result |
|---|---|
| Profile | Constrained Baseline, `has_b_frames` 0, no B pictures |
| Decoding, whole stream and without the enhancement layer | clean; as many pictures out as in, numbers in order |
| Rate over 10 s, 1280×720 at 30 fps, a tenth of the usual noise | 3969 kbit/s for 4000, 993 for 1000, no frame dropped |
| Same with the full noise band | 3678 kbit/s for 4000. For 1000 only 848 and 850 in two runs, on the edge of 15 %: at 5 fps, since single frames of pure noise do not get smaller. Not a check any more |
| Keyframe on request at 300 kbit/s with noise | after 0 or 1 frames, 8 times |
| 40 keyframe requests in 2 s | 5 keyframes, the closest 512 ms apart |
| Still screen | one small picture a second, keyframe on request after 2 ms, nothing while paused |
| 5120×2880 in | 4096×2304 out; the encoder scales by itself |
| Mixer | both tones start at the right sample (tolerance ±5 ms) and at the right level, gaps are exactly silent |
| Opus | a tone is heard within 5 ms of its capture time |

**Base layer.** Its real share is 42 % to 51 % of the bitrate (scrolling text and noise, 1 and 4 Mbit/s).
`BaseLayerBitRateFraction` hardly changes that: asked for 40, 60 and 80 % the encoder gave 32–49, 38–51 and 42–50 %,
so it is not set. The L2 suspicion holds: below 40 % of the median, half the frames usually do not fit either.
- The 40 % stay, being the documented assumption. New: a viewer left behind gets every other frame only if their
  limit is at least half the shared target, otherwise keyframes at once. Both have a test.
- In practice tier 2 is therefore rare: it needs a third viewer who keeps the shared target below 80 % of the
  median. It also serves as the step for trying again after 10 s in tier 3.

Choices:
- While two frames are being encoded the newest one waits, replaced by any that follow, instead of being dropped.
  Otherwise the last change before the screen falls still could be missing for a second.
- A dropped newest frame is repeated after 0.1 s instead of with the next idle repeat.
- Up to two capture buffers are inside the encoder for some milliseconds, besides the newest one, which the engine
  holds anyway.
- Opus sounds 312 samples (6.5 ms) late in any decoder; the packet positions account for it.
- Audio buffers up to 4 ms off the end of the previous one are joined to it, or rounded times would click.

## L5
Done. T: 155 tests pass (7 new), and the app builds
universal in Release. `node tools/live-e2e/run.mjs --suite core` passed twice in full: `LiveHarness host` records with
the real engine and streams with the real session, headless Chrome Canary watches, all on 127.0.0.1.

| Check | Result |
|---|---|
| Picture after opening the page | 0.7 s; frame numbers advance, 1280×720, no loss, no freeze |
| STUN and TURN that never answer | 2.5 s |
| Tones | 439.5 and 999 Hz (analyser steps of 2.9 Hz), microphone 6.3 dB below as set |
| Sound against picture, Realtime | **on the limit of 150 ms:** sound is 133 to 153 ms late in the first two seconds, 60 to 80 ms after ten. With every beep counted, one of the last four runs had a single beep at 153 ms and failed |
| Still picture: first viewer, second viewer, after pause and resume | 0.5 s, 0.5 s, 0.2 s with a new keyframe |
| Paused | not one packet; who joins then is told so, and sees the picture on resuming |
| Three quick reloads | one viewer, same code, never counted twice |
| Three viewers | all keep moving, one tap |
| One relay down, the other slow and sending everything three times | 1.0 s, one offer, one viewer; the lost relay is found again |
| All events replayed, also under new ids, also after the viewer left | nothing happens |
| Clock 10 min fast or slow, relay refusing events off by over 60 s | 0.5 and 0.8 s, one refusal each |
| Wrong certificate in the answer | never connects, nothing captured |
| 4 → 1.5 Mbit/s live | target ≤ 1.6 M after 1.5 s; it then moves between 1.1 and 1.6 M. 4 to 7 short freezes while the queue drains |
| Back to 4 Mbit/s | ≥ 3.8 M after 14.4 to 19.5 s in five runs, no freeze. The slowest is close to the 20 s allowed |
| 5 % of packets lost | 239 of 240 frame numbers in 8 s, 0 or 1 packet missing for good |
| Last viewer gone | no encoder and no tap after 6 s |
| 5, 15, 25 viewers come and gone | threads 27, 26, 27; heap 4.2, 4.3, 4.4 MB; footprint 31.4, 31.1, 31.5 MB |
| Public relays, once (primal, nos.lol; about 8 events, going by 4 per relay on the mock) | picture after 0.8 s |

Not checked: `leaks`, because developer mode is off on this Mac and running it could raise a dialog. Thread count,
heap and footprint stand in for it. The slow link with the
full noise band did not pass: one to five pictures a second, and no recovery in time. Real networks, a real TURN server, and a browser that is not on the same Mac.

What the live tests found, all fixed:
- **The library's packet store crashed the app** (`RtcpNackResponder`): a linked list, destroyed recursively, which
  overflows the stack from about 2000 packets on. A viewer leaving after a few seconds was enough. `media.cpp` has
  its own store; the self-test covers it with 4000 frames.
- **Repeats kept a slow link full.** Browsers ask again while the first repeat is still in the router's queue, and
  every request was answered: with 0.5 Mbit/s of video a 1.5 Mbit/s link stayed congested for as long as the test
  ran. (Measured while the test link was still slower than it said, at roughly 1.2 Mbit/s, and not repeated since.)
  Now a packet is repeated again only after a round trip, and repeats get at most a quarter of what is sent,
  plus 50 KB.
- **Sound started 0.3 s late.** Chrome buffers what arrives before its audio output runs and needs 4 s to catch up.
  Sound is now held back for the first 0.5 s of a connection. A full second did not help more.
- The first version of the test link lost about 1 ms per packet and was slower than it said.

Choices:
- The rate checks stream a tenth of the synthetic noise. All of it needs several Mbit/s even at the worst quality,
  so below that the encoder sends one to five large pictures a second. Full-screen video on a slow link will look
  like that, too; a smaller picture size would be the remedy and is not planned.
- The page used is a small one in `tools/live-e2e/page`, sharing `docs/live`'s modules. The real page is L9.
- Of an answer only candidates with literal addresses are used, not just those without `.local`: no name is looked up.
- Sender reports take the same way as packets, which is what makes the round trip measurable.
- Over the data channel: `paused`, `resumed`, `slow` (`on`), `viewers` (`n`), `ended`, `kicked`, `replaced` to the
  page; `name`, `stats` (`congested`) and `bye` from it.
- A relay that failed three times rests for 10 min only while another works, and is woken when none does.

- The rest of the sound's delay is mostly the mixer's 60 ms, which Chrome evens out only slowly. Tried: holding the
  sound back by 0.5 s and by 1 s, and `jitterBufferTarget = 0`. A shorter mixer delay needs real microphones to test.

For the page (L9): set `jitterBufferTarget = 0` for Realtime, as planned. After `slowdown` it has to repeat its `hello` 3 s later, or a quick second reload never gets in.
It should send `bye` on `pagehide`; without it a viewer is counted until ICE gives up.

## L5, afterwards: sound against picture
The first version was at the limit of 150 ms. Measured on absolute clocks, from capture to display and to ear: sound
took a steady 180 ms, the picture 33 ms at first and 99 ms after ten seconds. Of the sound's 180, at most 53 are the
synthetic source's buffers, 45 Chrome's jitter buffer, and the rest its audio output, where we cannot reach. Chrome
does hold the picture back to match, but by 17 ms a second.
- **Fix:** the video packets carry the `playout-delay` header with a minimum of 100 ms, so Chrome starts where it
  would end up. Not when the recording has no sound. There is no maximum, or Quality could not buffer.
- The mixer sends a block as soon as every track has reached its end instead of always after 60 ms. That is the wait
  for a late track only.
- **Result, 11 runs:** sound 40 to 91 ms late in the first second, 29 to 74 ms from the fourth on. The check now
  requires 100 ms.
- Cost: the first pictures come 65 ms later than before. After ten seconds the picture is about 35 ms later than
  Chrome alone would have it. Other browsers may ignore the header.

2026-12-29, third session: L6 and L9, with the agent interface (0 to 6, 9 to 11) merged.

## L6
Done. T: 213 tests pass (6 new). `LIVE_APP=$(tools/live-e2e/testapp.sh <scratch>) node tools/live-e2e/run.mjs --suite app`
runs the real app, sandboxed with the store entitlements, as `app.screc.livetest`, recording the synthetic screen:

| Check | Result |
|---|---|
| Switched off, agent interface off, idle and recording | `lsof -i` lists nothing |
| Switched off, agent interface on | its port on 127.0.0.1 and nothing else |
| Switched on, idle | nothing |
| Recording, unwatched | one connection, to the relay |
| Permanent link opened before the recording | waits, is allowed, sees and hears it; pause and resume arrive |
| Recording stopped | the viewer is told at once; no connection a second later |
| Started by an agent | the same; who was approved gets in without asking |
| Switched off and on during a recording | everyone out, the recording goes on without a connection; then streams again |
| App restarted | same link, same visitors; Reset gives another link |
| Store file | mode 0600, nothing temporary left, a damaged one is set aside |
| `plutil -lint` on the entitlements | OK |
| Release build, not launched | succeeds for both architectures, `LiveDebug` is not in it; `NSLocalNetworkUsageDescription` is, `ITSAppUsesNonExemptEncryption` is not |

Choices:
- `LiveController` starts a session on the `started` event and ends it when `AppState.phase` leaves `.recording`,
  because `finished` comes only once the files are complete. It gives no commands to the recording.
- **The switch cannot be turned on in Release** until L8 removes that line from `Prefs.liveStreamingEnabled`. Debug
  builds take the launch argument `-liveStreamingEnabled YES`.
- The app itself is the sandbox test, not the harness. All peers are bound to 127.0.0.1 instead of removing `host`
  candidates and using Cloudflare, so nothing leaves the Mac and no dialog can come. Not tested in the sandbox: STUN
  and the Local Network question.
- The viewer limit is a preference; link, approved visitors and TURN are in `live.json`. TURN applies from the next
  recording on.
- `LiveDebug` (Debug builds only) lets the suite play the user through launch arguments, also without the agent
  interface.

## L9
Done. T: 214 tests pass (1 new: the page's policy names exactly the relays of the table).
`LIVE_SHOTS=<folder> node tools/live-e2e/run.mjs --suite page` drives `docs/live` itself in headless Chrome and takes
a screenshot of every state, on phone and desktop, light and dark. `tools/live-e2e/firefox.mjs` is a short run in Firefox.

| Check | Result |
|---|---|
| Every state of the plan, plus "no relay reachable", "opened again elsewhere", "link newer than the page" | reached, against the harness or with the fault injected into the page |
| Permanent link | opened before the recording, asks by itself once it starts, plays after approval, survives a reload and a lost connection |
| After Stop Sharing | who watched: `ended`, then `not live yet` after 6 s. Who waited: `not live yet` after 36 to 41 s, when a reminder stays unanswered |
| The page's answer gets lost | sent again, plays after 5 s |
| Recording without sound | plays; Quality reaches 3 s there, too |
| Identity | same code after a reload, another one on another link; works without IndexedDB |
| Sound | the Watch click permits it; coming back without a click plays silently with "Turn sound on" |
| Realtime | `jitterBufferTarget` 0 on both |
| Quality | 3 s of buffer after 50 to 56 s; sound against picture at most 146 ms measured from beeps |
| Back to Realtime | under 200 ms of buffer after 34 to 59 s, the test allows 60; at most 222 ms measured, 249 by the browser's own reckoning |
| Errors, policy violations, requests beyond 127.0.0.1 | none |
| In a frame | refuses, opens no connection |
| Widths | nothing sticks out at 320, 390 and 1440 |
| Firefox 162 | plays with sound, moves, pauses, resumes, reloads, ends; Quality was not measured there |

Choices:
- **Back from Quality** needs more care than the way there. Below about 1 s Chrome holds the picture longer than asked
  and lets go by only 80 ms a second, so the sound got 400 ms ahead. The sound now waits while the picture is more
  than 170 ms behind. At 80 it waits forever: Chrome takes 100 for in step.
- "Too slow" also comes for a single viewer: see "One viewer, far too slow".
- After a kick on the recording's link, whoever waits for a place has to be allowed, as for new visitors.
- The page's `stats` also carry loss, freezes and delay, which the Mac ignores so far.

Open:
- Not tested: Safari and iPhone (their full screen is a separate path), a real slow network, a real TURN server.

## Realtime/Quality default
`Prefs.liveStartsInQuality` (off) is read whenever a viewer connects and sent as `{"t":"quality","on":…}`. The page
follows it until the viewer uses the switch; that choice is stored with the visitor's key for the link and wins from then on.
Suite `page`: starts in Quality; choosing Realtime lasts across a reload; without the notice, as from an older app,
the page plays in Realtime; a page that ignores the notice plays, too. The picker in Settings is L8.

## One viewer, far too slow
A viewer who cannot even take 300 kbit/s now moves to the keyframes tier, also when alone, and the page says so. It counts
only if the estimate or the loss keeps falling for 4 s while nothing lower can be asked for; one burst after a still
picture or a pause does not. T: 218 tests pass (4 new).

| Check (real encoder and Chrome, bandwidth limited by the test proxy) | Result |
|---|---|
| One viewer at 200 kbit/s | told after 5.7 to 15.1 s (4 runs), then without interruption (0 gaps in 60 looks over 30 s) |
| Fast again | notice gone and moving after 12 to 32 s |
| Still picture, and moving picture at 700 kbit/s, two pauses each | never told |

- "Too slow" comes at once and goes only after 10 s on a better tier. With 6 s it flickered once, because trying more
  pictures again often fails within seconds.
- The text no longer promises a picture "every few seconds": at 150 kbit/s keyframes did not get through at all.
  Spreading out keyframes would help there; not built.
- Whole suites afterwards: `core` 53 of 53; `page` 67 of 68. The one failure is Chrome's way back from Quality, 60 s allowed, still
  387 ms of buffer. Alone it passed twice, after 49 and 56 s: the limit is close. Probably unrelated to this change.

## L10, and milestone 12 of the agent interface
Done, as one text for both features: privacy page, home page, APPSTORE, RELEASING, README, CHANGELOG, LICENSING, DESIGN.
Nothing is published, and the App Store listing is untouched.

| Check | Result |
|---|---|
| "no network", "never uploads" and the like in README, docs, DESIGN, LICENSING, CHANGELOG | only true sentences: with both features off, about 1.0, or quoted as outdated |
| Links | local paths and anchors exist, 36 web links answer 200 |
| HTML (Nu validator, run locally; before that the three pages were also sent to validator.w3.org, which gave no output, so whether they arrived is unknown) | home and privacy page without findings. The home page had no doctype, no language and a label without a role; fixed. The viewer page has one: `disablepictureinpicture`, which browsers know and the validator does not |
| Lengths | description 3194 and review notes 3205 of 4000 characters, promotional text 148 of 170 |
| Home and privacy page, 1280 light and dark, 390 light | looked at |
| Suite `app` | 16 of 16 |
| Milestone 12 | T: 218 pass. The skill's front matter and tool names are covered by `AgentSetupTextTests`. No "no network" claim is left outside the history |

- No text says that agents' cards are never recorded. They are "designed to be left out"; `tools/exclusion-check.swift` is
  a step before the release.
- The texts describe the menu bar, Settings and Acknowledgements of L7 and L8, which are on `wip/agent-interface`: true
  only once both are merged.
- For the user to decide: privacy label, French encryption declaration, the date and wording of the privacy page.
- Missing in the app: a link to the privacy policy (guideline 5.1.1(i)); Settings links only to screc.app.
## Two bugs before L7
- **The test for torn footage** failed because of the test. Reproduced with 600 tears: about half of them leave a
  gap in presentation order, because frames are stored in decode order (`… 53 51 50 52 …`). In every tear that was
  decoded, exactly the frames before the tear came back, each at its time. So a crash loses what is behind the tear in the file and nothing
  else. The test now tears each of the last nine frames of one snapshot and compares with exactly what is left.
- **The old click at the end** had two causes, both confirmed by tests that failed before the fix
  (`ClickRingTests`, the real engine on the synthetic screen): the heartbeat did not keep the cleared picture as `lastFrame`,
  and a click that ended before the first heartbeat was never cleared, neither in the file nor for the stream.

## L7
Done. T: 237 tests pass (7 new). `tools/agent-smoke.py <app> --only live`: 106 of 106, group `item` unchanged.

| Check | Result |
|---|---|
| Streaming off | 10 states, light and dark: pixel-identical to before the zones; menu unchanged |
| Click, right click, ⌥, ⌥⇧ on stop in 10 situations (nobody, waiting, crowd, popover open, its zone gone, just copied, no relay, sharing stopped, agent, all) | one click each always does it. **The stop condition was not reached** |
| Link zone with every click and modifier | copies the recording's link, never stops |
| Zones as accessibility children | label, press; *show menu* on link and viewers |
| Real app, mock relay, Chrome | wait → Allow in the popover → picture → second viewer through the copied link → Kick → Stop Sharing; the recording goes on |

Choices:
- **A popover, not a menu** (`ViewersPopover.swift` instead of `ViewersMenu.swift`), as for the agents: a menu swallows the
  click on stop. Both share `StatusPopover`.
- **Rows never move while it is open** (`LiveVisitorList`): newcomers come last, and who has gone or been handled stays as “Denied”,
  “Kicked” or “Gone”. Buttons that have just appeared ignore clicks for 0.7 s, so that a double click on Allow
  does not kick, and nobody is let in by a click meant for something else.
- With nobody there only the link zone exists. **A right click on it opens the popover**, which has both links and
  Stop Sharing; its tooltip says so. While recording no menu can be opened, so this is the only place for them.
- “No relay” is shown after 5 s without one. Connecting at the start of each recording is not a fault.
- After Stop Sharing the permanent link's button is disabled, with the reason.
- Small changes in `screc/Live`: `LiveStatus.openLinks` and `Viewer.visitor`; `LiveController.onChange`;
  `recordingLink()` reports the new status.
- All copying goes through `Clipboard`. A Debug build whose identity is not `app.screc` uses a pasteboard of its own.
  The smoke test always starts the app with streaming off, a dead local relay and peers bound to 127.0.0.1.

Not verified: a real mouse, VoiceOver, a crowded menu bar (locked screen).

## L8
Done. T: 244 tests pass (7 new). Settings › Live Streaming (`LiveSettingsView.swift`), Settings › About ›
Acknowledgements (`AcknowledgementsView.swift`). **Release builds can now switch streaming on**: the texts listed
under “Privacy” have to change before the next release (L10).

| Check | Result |
|---|---|
| Upload estimate, TURN parsing with reasons | unit tests |
| Reset, Remove | through `LiveController` in the smoke test. The question before Reset is a standard alert, only read, not clicked |
| Streaming off, agents off, idle and recording | `lsof -i` lists nothing |
| Acknowledgements | unit test: licence texts of the seven vendored components, versions of KeyboardShortcuts and the MCP SDK |
| Rendered light and dark, off, on and everything opened | looked at |
| The whole smoke test | 487 of 487 |
| Status item with streaming off | still pixel-identical |
| `tools/live-e2e`, suite `core` | 52 of 53 while the Mac was also building: back to 3.8 Mbit/s after 20.4 s instead of 20 s, a limit L5 already called close. Alone 18.5 and 19.5 s |

Choices:
- “Viewers start with: Realtime / Quality” is stored as `liveStartsInQuality` (default Realtime). Sending it to the page
  belongs to the streaming branch; until that is merged the picker has no effect.
- Everything applies at once and the section says so. Only the TURN server has a Save button, because half of one
  is of no use; it counts from the next recording on.
- **Bug fixed:** Reset without a recording kept the people who had been let in, against the plan. They had to ask again anyway,
  because a browser has another key on another link, but stayed in the list.
- The people who were let in are listed with their codes, since names are self-chosen.
- TURN: IPv6 addresses are rejected too; the address given to viewers would be malformed.
- The acknowledgements are one generated file (`tools/acknowledgements.py`), with the packages of the MCP SDK that are
  linked: Swift Crypto, SwiftLog, Swift System, Yams and LibYAML. They were missing from THIRD-PARTY.md. noble is
  only in the page. Of Mbed TLS's two licences only the chosen one is shown.
- **Before each release run `tools/acknowledgements.py` again.** Swift Crypto, SwiftLog, Swift System and Yams come with the
  MCP SDK and are pinned nowhere (`Package.resolved` is not in the repository), so a clean clone may link other
  versions than the list says, and no test notices.
- Changes in `screc/Live`: `LiveStore.resetLink` and `LiveController.resetPermanentLink` forget the people who were let in;
  new `LiveController.rememberedVisitors` and, in Debug builds, `debugRemember`.

Not verified: the sheet and the alert in a real window, and typing in the fields.

## Security review
2026-12-29. A review of the merged branch by reading; its findings about streaming, each checked before the fix.

| # | Finding | Seen before the fix | Now |
|---|---|---|---|
| 1 | Media for a viewer who is not shown | yes: 1738 packets in 4 s, 0 shown | none, and nothing is captured |
| 2 | A pause undone while a window returns | by reading | state is checked after the lookup, a failed lookup is repeated (`WindowReturn`). Until the engine shows the window again the recording is paused and says so, to agents too |
| 3 | Old `hello` throws out approved viewers | yes (unit test) | see *Replay* |
| 6 | Back unapproved after a kick, with a second browser | yes, both ways | the first kick voids open offers; only who is watching then may return |
| 7 | Flood of names | yes: 3000 updates | 2 updates; the last name counts |
| 9 | Unanswered offers take all places | yes | only shown viewers take places |
| 10 | A kick in the last moment is not saved | by reading | approvals are decided and saved in `LiveController`, not reported back |
| 11 | A kick misses somebody who is reconnecting | by reading | kicks are for the visitor, not the connection |
| 12 | Tabs hide a name from the filter | yes | lines are rebuilt from checked fields |
| 13 | One relay shifts the clock for all | by reading | one offset per relay |
| 14 | Unauthenticated contents fill memory | by reading | digests on the Mac; the page remembers 500 it could open |
| 15 | Crash at the end of a session | not reproduced | `flush` checks first |
| 16 | The page does not correct its clock | by reading | asks its own server, one retry |
| – | Microphone with 4 channels without a layout | yes: crash | all channels are heard on both sides; what cannot be converted is silent |
| – | Voice only on the right channel | **no**: it is heard, on the right, and in mono | test added |

- Chrome Canary 162.0.8246.0 (installed during this work) catches up 11 to 13 frames in the first 2 s, 6 or 7 before. An older
  build of the harness shows the same, and after that it is 60 frames in 2 s. The test measures the rate after the start now.
- **A reload at the very moment of the first kick** on a per-recording link counts as "not watching": that visitor has to ask.
  Otherwise a second browser could get in the same way.
- "Connecting" visitors are still not shown. They take no place and get nothing.
- Names go to disk on the main thread, but at most once a second per viewer, in a file of a few KB. Decisions are saved at once there on purpose.
- Not tried with a real window: the screen is locked. The logic is tested with a stand-in for the lookup.
- Somebody with a per-recording link and many keys can still delay others who are connecting. Kick or Stop Sharing and a new link end that.
