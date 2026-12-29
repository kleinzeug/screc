// The worker that keeps the last minutes as they were received, for rewinding. Pictures and
// sound pass through on their way to the live player and are copied, never changed.
import { clocks, codec, fragment, header, numberLength, numberOf, picture, silence } from './mp4.js';

export const limits = { seconds: 120, bytes: 150e6 };
const packet = 960;             // samples of sound in 20 ms
const patience = clocks.audio / 2;
const same = (a, b) => a?.length === b?.length && a.every((byte, n) => byte === b[n]);

// Times are seconds since the first picture. They come from the sender's clocks; how those of
// picture and sound are related shows in when things arrive: the quickest of each kind.
export class Tape {
  pictures = [];                // { time, data, isKey, format }, `time` in clock ticks
  sounds = [];                  // { time, data }, with a clock and a start of their own
  bytes = 0;
  #clock = { video: {}, audio: {} };
  #format = null;               // { sps, pps, width, height }
  #number = null;               // of the last picture others refer to
  #isBroken = true;             // until a picture that stands on its own

  // `at`: when it arrived, in milliseconds. `stamp`: 32 bits, so it starts over now and then.
  #time(kind, stamp, at) {
    const clock = this.#clock[kind];
    if (clock.last === undefined) Object.assign(clock, { first: stamp, last: stamp, turns: 0, lead: Infinity });
    if (stamp < clock.last - 2 ** 31) clock.turns++;
    else if (stamp > clock.last + 2 ** 31) clock.turns--;
    clock.last = stamp;
    const time = stamp + clock.turns * 2 ** 32 - clock.first;
    clock.lead = Math.min(clock.lead, at - 1000 * time / clocks[kind]);
    return time;
  }

  // What has to be added to the time of a sound to have it on the pictures' clock.
  get #shift() {
    const { video, audio } = this.#clock;
    return audio.lead === undefined ? 0 : Math.round((audio.lead - video.lead) * clocks.audio / 1000);
  }

  // The time of a live picture, by its stamp.
  timeOf(stamp) {
    const { first, turns, last } = this.#clock.video;
    if (first === undefined) return null;
    const turn = stamp - last > 2 ** 31 ? turns - 1 : last - stamp > 2 ** 31 ? turns + 1 : turns;
    return (stamp + turn * 2 ** 32 - first) / clocks.video;
  }

  addPicture(bytes, stamp, at, size) {
    const time = this.#time('video', stamp, at);
    const { data, isKey, sps, pps, slice, isReference } = picture(bytes);
    if (!slice) return;
    if (isKey && sps && pps && !(same(sps, this.#format?.sps) && same(pps, this.#format?.pps))) {
      this.#format = { sps, pps, ...size, digits: numberLength(sps) };
    }
    if (!this.#format) return;
    const { digits } = this.#format;
    if (isKey) this.#isBroken = false;
    else if (digits !== null && this.#number !== null) {
      // The next number, whether or not others will refer to this one.
      if (numberOf(slice, digits) !== (this.#number + 1) % 2 ** digits) this.#isBroken = true;
    }
    if (digits !== null && isReference) this.#number = isKey ? 0 : numberOf(slice, digits);
    // Would be shown as rubble. The picture before stays until one that stands on its own.
    if (this.#isBroken) return;
    if (this.pictures.length && time <= this.pictures.at(-1).time) return;
    this.pictures.push({ time, data, isKey, format: this.#format });
    this.bytes += data.length;
    this.#trim();
  }

  addSound(data, stamp, at) {
    const time = this.#time('audio', stamp, at);
    if (this.sounds.length && time <= this.sounds.at(-1).time) return;
    this.sounds.push({ time, data });
    this.bytes += data.length;
    // Pictures decide what goes. Without any, only what may belong to the first is kept.
    const most = this.pictures.length ? 2 * limits.seconds * clocks.audio / packet : 100;
    while (this.sounds.length > most || (this.bytes > limits.bytes * 1.2 && this.sounds.length)) {
      this.bytes -= this.sounds.shift().data.length;
    }
  }

  // Always begins with a picture that stands on its own.
  #trim() {
    const oldest = this.pictures.at(-1).time - limits.seconds * clocks.video;
    if (this.pictures[0].time >= oldest && this.bytes <= limits.bytes) return;
    let cut = 0, freed = 0;
    for (let n = 1, passed = this.pictures[0].data.length; n < this.pictures.length; n++) {
      const isLate = this.pictures[n].time <= oldest || this.bytes - freed > limits.bytes;
      if (!isLate) break;
      if (this.pictures[n].isKey) { cut = n; freed = passed; }
      passed += this.pictures[n].data.length;
    }
    if (cut) {
      this.bytes -= freed;
      this.pictures.splice(0, cut);
    } else if (this.bytes > limits.bytes * 1.2) {
      this.pictures = [];       // no other start in sight
      this.sounds = [];
      this.bytes = 0;
      this.#isBroken = true;
      return;
    }
    const start = this.pictures[0].time / clocks.video * clocks.audio - this.#shift - clocks.audio;
    const kept = this.sounds.findIndex(sound => sound.time >= start);
    if (kept > 0) for (const { data } of this.sounds.splice(0, kept)) this.bytes -= data.length;
  }

  get start() { return this.pictures.length ? this.pictures[0].time / clocks.video : null; }
  get end() { return this.pictures.length ? this.pictures.at(-1).time / clocks.video : null; }

  // When the last picture before `time` begins that stands on its own. A player can only be
  // relieved of what comes before one: it throws away the rest up to the next as well.
  keyBefore(time) {
    const key = this.pictures.findLast(picture => picture.isKey && picture.time <= time * clocks.video);
    return key ? key.time / clocks.video : null;
  }

  // Reads it from `time` on, or from the start if that is later.
  read(time) { return this.pictures.length ? new Reader(this, time, this.#shift) : null; }
}

// Hands out pieces of a file, one after the other.
class Reader {
  #tape; #shift; #format = null; #number = 0;
  #picture;                     // time of the next one
  #sound;                       // the same, on the pictures' clock

  constructor(tape, time, shift) {
    this.#tape = tape;
    this.#shift = shift;
    const wanted = time * clocks.video;
    const key = tape.pictures.findLast(picture => picture.isKey && picture.time <= wanted) ?? tape.pictures[0];
    this.#picture = key.time;
    this.#sound = Math.round(key.time / clocks.video * clocks.audio);
    this.start = Math.max(time, key.time / clocks.video);
    this.codec = codec(key.format.sps);
  }

  // Everything up to `limit` seconds that has not been handed out. Null if the tape does not
  // go back that far any more.
  next(limit) {
    const { pictures, sounds } = this.#tape;
    if (!pictures.length || pictures[0].time > this.#picture) return null;
    const first = lowest(pictures, this.#picture);
    // The last one has to wait: how long it stays is not known before the next.
    let end = first;
    while (end < pictures.length - 1 && pictures[end].time < limit * clocks.video) end++;
    const parts = [];
    for (let n = first; n < end;) {
      const { format } = pictures[n], run = [];
      while (n < end && pictures[n].format === format) {
        run.push({ ...pictures[n], duration: pictures[n + 1].time - pictures[n].time });
        n++;
      }
      if (format !== this.#format) parts.push(header({ ...format, sound: true }));
      this.#format = format;
      parts.push(fragment('video', ++this.#number, run));
    }
    if (end === first) return parts;
    this.#picture = pictures[end].time;
    const heard = this.#listen(sounds, Math.round(this.#picture / clocks.video * clocks.audio));
    if (heard.length) parts.push(fragment('audio', ++this.#number, heard));
    return parts;
  }

  // The sound without gaps: a player would stop at every one.
  #listen(sounds, end) {
    const samples = [];
    const fill = until => {
      while (this.#sound < until) {
        const duration = Math.min(packet, until - this.#sound);
        // A little too much is better than a packet cut short.
        if (duration < packet / 2 && samples.length) samples.at(-1).duration += duration;
        else samples.push({ time: this.#sound, duration, data: silence });
        this.#sound += duration;
      }
    };
    for (let n = lowest(sounds, this.#sound - this.#shift - packet / 2); n < sounds.length; n++) {
      const time = sounds[n].time + this.#shift;
      if (time >= end) break;
      if (time > this.#sound) fill(time);
      samples.push({ time: this.#sound, duration: packet, data: sounds[n].data });
      this.#sound += packet;
    }
    // What is only late must not be replaced by silence.
    const last = sounds.length ? sounds.at(-1).time + this.#shift + packet : -Infinity;
    if (end - last > patience) fill(end);
    return samples;
  }
}

// Index of the first one at or after `time`.
function lowest(list, time) {
  let low = 0, high = list.length;
  while (low < high) {
    const middle = low + high >> 1;
    if (list[middle].time < time) low = middle + 1; else high = middle;
  }
  return low;
}

// MARK: As a worker

if (typeof WorkerGlobalScope !== 'undefined' && self instanceof WorkerGlobalScope) {
  let tape = new Tape();
  let reader = null, id = 0, peer = null;

  self.onrtctransform = async ({ transformer }) => {
    const { kind } = transformer.options;
    // Another connection has clocks of its own.
    if (transformer.options.peer !== peer) {
      peer = transformer.options.peer;
      tape = new Tape();
      reader = null;
    }
    const mine = tape;
    const frames = transformer.readable.getReader(), live = transformer.writable.getWriter();
    for (;;) {
      const { value: frame, done } = await frames.read();
      if (done) return;
      const { rtpTimestamp = frame.timestamp, width, height } = frame.getMetadata();
      const data = new Uint8Array(frame.data.slice(0)), now = performance.now();
      live.write(frame).catch(() => {});
      // The live picture must not depend on this.
      try {
        if (kind === 'video') mine.addPicture(data, rtpTimestamp, now, { width, height });
        else mine.addSound(data, rtpTimestamp, now);
      } catch (error) { console.warn(`tape: ${error.message}`); }
    }
  };

  // `open`: read from there on. `more`: the next pieces, up to a time,
  // and where to cut off what is past. Every answer says
  // what there is.
  self.onmessage = ({ data: message }) => {
    let answer = {};
    if (message.t === 'open') {
      const time = message.time ?? (message.stamp === undefined ? null : tape.timeOf(message.stamp)) ?? tape.end;
      reader = tape.read(time - (message.back ?? 0));
      id = message.id;
      answer = reader && { from: reader.start, codec: reader.codec };
    } else if (message.t === 'more' && reader && message.id === id) {
      answer.parts = reader.next(message.limit);
      answer.key = tape.keyBefore(message.past);
    } else if (message.t === 'close') {
      reader = null;
      return;
    }
    self.postMessage({ t: message.t, id: message.id, ...answer, start: tape.start, end: tape.end },
      answer?.parts?.map(part => part.buffer) ?? []);
  };
  self.postMessage({ t: 'ready' });
}
