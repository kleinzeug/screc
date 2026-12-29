// The second player: plays what the tape holds, while the live one goes on underneath.
const ahead = 12;               // seconds in the player, so that little has to be thrown away
const behind = 20;
const Source = globalThis.ManagedMediaSource ?? globalThis.MediaSource;
// Safari wants the capital letter, others the small one.
const typeFor = codec => ['opus', 'Opus'].map(sound => `video/mp4; codecs="${codec},${sound}"`)
  .find(type => Source.isTypeSupported(type));

export class Replay {
  static isPossible = 'RTCRtpScriptTransform' in globalThis && !!Source && !!typeFor('avc1.42e01f');

  onEnd = () => {};             // it cannot go on; only live is left
  start = null;                 // what the tape holds, in its seconds
  end = null;
  isOpen = false;

  #worker = new Worker(new URL('tape.js', import.meta.url), { type: 'module' });
  #video; #id = 0; #peer = 0; #answers = new Map();
  #buffer = null; #source = null; #type = ''; #address = ''; #timer = 0; #isBusy = false; #isLost = false; #asOf = 0;

  constructor(video) {
    this.#video = video;
    video.disableRemotePlayback = true;
    this.#worker.onmessage = ({ data }) => {
      if ('start' in data) [this.start, this.end, this.#asOf] = [data.start, data.end, performance.now()];
      this.#answers.get(data.id + data.t)?.(data);
      this.#answers.delete(data.id + data.t);
    };
  }

  // Before the first picture arrives.
  listen(receiver, isNew) {
    if (isNew) this.#peer++;
    receiver.transform = new RTCRtpScriptTransform(this.#worker, { kind: receiver.track.kind, peer: this.#peer });
  }

  #ask(message) {
    return new Promise(resolve => {
      this.#answers.set(message.id + message.t, resolve);
      this.#worker.postMessage(message);
    });
  }

  // Shows the picture at a place: { stamp } of a live one, { time } on the tape, or without
  // either its end; and `back` seconds before that. False if there is nothing, or if another call came in between.
  async open(place) {
    const id = ++this.#id;
    this.#clear();
    const { from, codec } = await this.#ask({ t: 'open', id, ...place });
    const type = codec && typeFor(codec);
    if (id !== this.#id || !type) return false;
    this.isOpen = true;
    this.#type = type;
    const source = this.#source = new Source();
    const video = this.#video;
    video.src = this.#address = URL.createObjectURL(source);
    await new Promise(resolve => source.addEventListener('sourceopen', resolve, { once: true }));
    if (id !== this.#id) return false;
    this.#buffer = source.addSourceBuffer(type);
    // Not infinite: then nothing is seekable before there is data, and the place is forgotten.
    source.duration = 1e6;
    this.from = from;
    // Going to where it already is does not count as a seek, so `seeked` alone is not enough.
    const seeked = new Promise(resolve => {
      const look = () => {
        if (id !== this.#id || video.error) return done(false);
        if (video.readyState < 1 || video.seeking) return;
        // A place set before the player knows anything is forgotten.
        if (Math.abs(video.currentTime - from) >= 0.2) video.currentTime = from;
        else if (video.readyState >= 2) done(true);
      };
      const events = ['loadedmetadata', 'loadeddata', 'canplay', 'seeked', 'error', 'emptied'];
      const done = isThere => {
        for (const event of events) video.removeEventListener(event, look);
        resolve(isThere);
      };
      for (const event of events) video.addEventListener(event, look);
    });
    video.currentTime = from;
    this.#timer = setInterval(() => this.#feed(id), 200);
    this.#feed(id);
    const isThere = await Promise.race([seeked, new Promise(resolve => setTimeout(resolve, 6000, false))]);
    if (id !== this.#id) return false;
    if (!isThere) this.close();
    return isThere;
  }

  // Within what is loaded, without a new start.
  seek(time) {
    const { buffered } = this.#video;
    for (let n = 0; n < buffered.length; n++) {
      if (buffered.start(n) <= time && time < buffered.end(n) - 0.1) {
        this.#video.currentTime = time;
        return true;
      }
    }
    return false;
  }

  // Seconds between what it shows and what is happening.
  get lag() {
    return this.end === null ? 0 : this.end + (performance.now() - this.#asOf) / 1000 - this.#video.currentTime;
  }

  // After a long pause the tape may have gone past the place: then from its start.
  async play() {
    if (this.#isLost && !await this.open({ time: this.start })) return this.onEnd();
    await this.#video.play().catch(() => {});
  }

  async #feed(id) {
    if (this.#isBusy || id !== this.#id) return;
    this.#isBusy = true;
    try {
      const video = this.#video, now = video.currentTime;
      const { parts, key } = await this.#ask({ t: 'more', id, limit: now + ahead, past: now - behind });
      if (id !== this.#id) return;
      if (parts === null) {
        this.#isLost = true;
        clearInterval(this.#timer);
        if (!video.paused) this.play();
        return;
      }
      for (const part of parts ?? []) {
        await this.#change(() => this.#buffer.appendBuffer(part));
        if (id !== this.#id) return;
      }
      const { buffered } = this.#buffer;
      if (buffered.length && key && buffered.start(0) < key - 0.5) {
        await this.#change(() => this.#buffer.remove(0, key));
      }
      // A hole that cannot be filled any more.
      if (buffered.length && !video.paused && video.readyState < 3) {
        for (let n = 0; n < buffered.length; n++) {
          if (buffered.start(n) > now && buffered.start(n) - now < 5) { video.currentTime = buffered.start(n) + 0.02; break; }
        }
      }
    } catch (error) {
      if (id !== this.#id) return;
      console.info(`replay: ${error.message}`);
      this.#fail();
    } finally {
      if (id === this.#id) this.#isBusy = false;
    }
  }

  #change(action) {
    const buffer = this.#buffer;
    return new Promise((resolve, reject) => {
      buffer.onupdateend = () => this.#video.error ? reject(new Error(this.#video.error.message)) : resolve();
      buffer.onerror = () => reject(new Error('cannot be decoded'));
      buffer.onabort = resolve;
      action();
    });
  }

  #fail() {
    this.close();
    this.onEnd();
  }

  #clear() {
    clearInterval(this.#timer);
    this.isOpen = this.#isBusy = this.#isLost = false;
    this.#buffer = this.#source = null;
    this.#video.pause();
    if (!this.#address) return;
    this.#video.removeAttribute('src');
    this.#video.load();
    URL.revokeObjectURL(this.#address);
    this.#address = '';
  }

  close() {
    this.#id++;
    this.#clear();
    this.#worker.postMessage({ t: 'close' });
  }
}
