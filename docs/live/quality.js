// How the picture and sound are played: how much is buffered, and what the details say.

const goal = 3000;        // on a shaky connection; browsers take up to 4000
const interval = 250;
const tolerance = 170;    // Chrome takes about 100 for in step, and would not let go below

// Decides when. Live is worth more than smooth, until the picture keeps getting stuck; and it
// is not tried again right away on a line that has just failed.
export class Patience {
  isShaky = false;
  #freezes = [];
  #calm = 60_000;
  #changed = -Infinity;

  // Once a second. The change itself makes pictures stop, which does not count.
  note(freezes, time = performance.now()) {
    if (time - this.#changed < 8000) return this.isShaky;
    for (let n = 0; n < Math.min(freezes, 2); n++) this.#freezes.push(time);
    const last = this.#freezes.at(-1) ?? -Infinity;
    if (!this.isShaky) {
      this.#freezes = this.#freezes.filter(freeze => time - freeze < 20_000);
      if (this.#freezes.length >= 2) this.#change(true, time);
    } else if (time - Math.max(last, this.#changed) >= this.#calm) {
      this.#calm = Math.min(2 * this.#calm, 16 * 60_000);
      this.#change(false, time);
    }
    return this.isShaky;
  }

  #change(isShaky, time) {
    this.isShaky = isShaky;
    this.#changed = time;
    this.#freezes = [];
  }
}

// Browsers cannot be told to buffer more all at once: they stretch sound slowly but hold
// the picture back at once, which puts them seconds apart. So the sound leads, and the
// picture gets the delay the sound has actually reached, up as well as down.
export class Playback {
  wantsQuality = false;
  delay = null;           // of the sound, measured
  #timer = 0;
  #started = performance.now();
  #last = {};

  static isAdjustable = 'jitterBufferTarget' in (globalThis.RTCRtpReceiver?.prototype ?? {});

  constructor(peer) {
    this.peer = peer;
    this.#timer = setInterval(() => this.#adjust(), interval);
    this.#adjust();
  }

  stop() { clearInterval(this.#timer); }

  async #adjust() {
    if (!Playback.isAdjustable) return;
    if (this.peer.connectionState === 'closed') { this.stop(); return; }
    const target = this.wantsQuality ? goal : 0;
    const receivers = this.peer.getReceivers();
    const [sound, picture] = ['audio', 'video'].map(type => receivers.find(({ track }) => track.kind === type));
    if (sound) {
      const [heard, seen] = await Promise.all([inbound(sound), picture && inbound(picture)]);
      if (heard) {
        const count = heard.jitterBufferEmittedCount - (this.#last.count ?? 0);
        if (count > 0) this.delay = 1000 * (heard.jitterBufferDelay - (this.#last.delay ?? 0)) / count;
        this.#last = { count: heard.jitterBufferEmittedCount, delay: heard.jitterBufferDelay };
      }
      // On the way back the browser itself may hold the picture longer than asked, and lets
      // go of it slowly. The sound then waits. Unknown in some browsers, which is not true.
      const isPictureBehind = heard?.estimatedPlayoutTimestamp - seen?.estimatedPlayoutTimestamp > tolerance;
      set(sound, !this.wantsQuality && this.delay > 120 && isPictureBehind ? Math.min(goal, this.delay) : target);
    }
    if (!picture) return;
    // Without sound there is nothing to keep in step with. Back in Realtime, the picture
    // follows until the sound has caught up; from then on late pictures are skipped.
    // The Mac offers a sound track either way, so it shows only by nothing coming.
    const isSilent = this.delay === null && performance.now() - this.#started > 2000;
    if (!sound || isSilent) set(picture, target);
    else set(picture, this.wantsQuality || this.delay > 200 ? Math.min(goal, this.delay ?? 0) : 0);
  }
}

async function inbound(receiver) {
  return [...(await receiver.getStats()).values()].find(({ type }) => type === 'inbound-rtp');
}

function set(receiver, target) {
  if (receiver.jitterBufferTarget !== target) receiver.jitterBufferTarget = target;
}

// Counts pictures that got stuck on their way. Browsers count every pause between pictures as
// a freeze, but the Mac sends few of them while the screen stands still, and none while the
// broadcast is paused. So the time between two arriving is compared with that between the
// moments they show.
export class Arrivals {
  #last = null;
  #late = 0;

  note({ rtpTimestamp, receiveTime }) {
    if (rtpTimestamp === undefined || receiveTime === undefined) return;  // unknown in some browsers
    const last = this.#last;
    this.#last = { rtpTimestamp, receiveTime };
    if (!last) return;
    const captured = ((rtpTimestamp - last.rtpTimestamp) >>> 0) / 90;
    // After a longer pause nothing was moving that could have got stuck.
    if (captured < 500 && receiveTime - last.receiveTime - captured > 200) this.#late++;
  }

  // Since the last call.
  take() {
    const late = this.#late;
    this.#late = 0;
    return late;
  }
}

// What happened since the last call, for the details and for the Mac.
export class Meter {
  #last = null;
  #lossy = 0;
  #quickest = Infinity;

  // `late`: how many pictures were, see `Arrivals`.
  async read(peer, late = 0) {
    const now = { time: performance.now(), video: {}, pair: {}, types: {} };
    const stats = await peer.getStats();
    for (const stat of stats.values()) {
      if (stat.type === 'inbound-rtp' && stat.kind === 'video') now.video = stat;
      if (stat.type === 'candidate-pair' && (stat.selected || (stat.nominated && stat.state === 'succeeded'))) now.pair = stat;
      if (stat.type.endsWith('-candidate')) now.types[stat.id] = stat.candidateType;
    }
    const last = this.#last;
    this.#last = now;
    if (!last) return null;
    const time = (now.time - last.time) / 1000;
    const since = name => Math.max(0, (now.video[name] ?? 0) - (last.video[name] ?? 0));
    const received = since('packetsReceived'), lost = since('packetsLost');
    const shown = since('jitterBufferEmittedCount');
    const roundTrip = 1000 * (now.pair.currentRoundTripTime ?? 0);
    const buffered = shown ? 1000 * since('jitterBufferDelay') / shown : null;
    const loss = received + lost ? lost / (received + lost) : 0;
    const freezes = since('freezeCount');
    // Pictures that never arrived are not late. What was sent again in time does not count as lost.
    const stalls = late + (lost ? freezes : 0);
    if (roundTrip) this.#quickest = Math.min(this.#quickest, roundTrip);
    this.#lossy = loss > 0.1 ? this.#lossy + 1 : 0;
    // For browsers that do not estimate bandwidth themselves. A freeze alone can have
    // many reasons, so it has to come with a sign of a full line.
    const congested = this.#lossy >= 2 || (freezes > 0 && (loss > 0.02 || roundTrip > 2 * this.#quickest + 100));
    return {
      width: now.video.frameWidth, height: now.video.frameHeight,
      frames: Math.round(since('framesDecoded') / time),
      bitrate: 8 * since('bytesReceived') / time,
      delay: buffered === null ? null : Math.round(roundTrip / 2 + buffered),
      loss, freezes, stalls, roundTrip: Math.round(roundTrip), congested,
      isRelayed: [now.types[now.pair.localCandidateId], now.types[now.pair.remoteCandidateId]].includes('relay'),
    };
  }
}
