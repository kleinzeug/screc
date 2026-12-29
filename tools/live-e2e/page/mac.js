// Plays the Mac for tests of the page: speaks the messages of plans/live-viewer-page.md and
// streams a drawn desktop with a beep every second. Runs in a tab of its own; run.mjs calls it.
import { createIdentity, deriveSecrets, fromBase64URL, openEnvelope, sealEnvelope, toBase64URL } from '/live/link.js';
import { concat, exportPublic } from '/live/hpke.js';
import { createEvent, createKey } from '/live/nostr.js';
import { relays } from '/live/relays.js';

const token = () => toBase64URL(crypto.getRandomValues(new Uint8Array(16)));
const sleep = time => new Promise(resolve => setTimeout(resolve, time));
// Chrome begins with 300 kbit/s, which takes seconds for the first pictures. The app does not.
const quick = sdp => sdp.replace(/(a=fmtp:\d+ .*packetization-mode=.*)/g, '$1;x-google-start-bitrate=5000');
const kinds = { permanent: 0, recording: 1 };
export const rate = 30;

// A desktop at work. The strip at the bottom holds the running number of the picture.
function draw(g, width, height, number, look) {
  const seconds = number / rate, s = width / 1280;
  const sky = g.createLinearGradient(0, 0, width, height);
  for (const [at, color] of look === 'white' ? [[0, '#fff'], [1, '#f3f6fa']] : [[0, '#1d4f91'], [.45, '#3d9ab8'], [.75, '#f0a35e'], [1, '#c4485a']]) sky.addColorStop(at, color);
  g.fillStyle = sky; g.fillRect(0, 0, width, height);
  g.save(); g.scale(s, s);
  const tall = height / s;
  g.fillStyle = 'rgba(20,24,34,.8)'; g.fillRect(0, 0, 1280, 26);
  g.fillStyle = '#fff'; g.font = '600 13px system-ui'; g.fillText('Editor   File   Edit   View', 16, 18);
  const box = (x, y, w, h, color) => { g.fillStyle = color; g.beginPath(); g.roundRect(x, y, w, h, 10); g.fill(); };
  const w = Math.min(780, 1200), h = Math.min(tall - 130, 540);
  box(70, 70, w, h, '#10151f'); box(70, 70, w, 30, '#272c36');
  ['#ff5f57', '#febc2e', '#28c840'].forEach((color, n) => { g.fillStyle = color; g.beginPath(); g.arc(90 + n * 20, 85, 6, 0, 7); g.fill(); });
  const colors = ['#7fb4ff', '#f2a65a', '#8fd694', '#c99bff', '#e2e9f2'];
  for (let line = 0; line < (h - 60) / 24; line++) {
    let x = 100 + [0, 24, 24, 48, 48, 24][(line + 1) % 6];
    for (let n = 0; n < 2 + line * 7 % 4; n++) {
      const long = 40 + (line * 37 + n * 53) % 120;
      if (line * 1.3 + n > seconds * 4 % 40 + 6) break;
      g.fillStyle = colors[(line + n) % 5]; g.fillRect(x, 120 + line * 24, long, 9); x += long + 12;
    }
  }
  box(780, 180, 430, 320, '#fbfcfe'); box(780, 180, 430, 34, '#e3e9f0');
  g.strokeStyle = '#2f6bef'; g.lineWidth = 4; g.beginPath();
  for (let x = 0; x < 370; x += 4) g.lineTo(810 + x, 370 - 60 * Math.sin((x + seconds * 40) / 45) - x / 6);
  g.stroke();
  g.fillStyle = '#e23b2e'; g.fillRect(810, 450, 370 * (seconds % 10) / 10, 12);
  g.fillStyle = '#1c222c'; g.font = '700 22px system-ui'; g.fillText(`Take ${seconds.toFixed(1)} s`, 810, 246);
  g.restore();
  for (let bit = 0; bit < 20; bit++) {
    g.fillStyle = number >> (19 - bit) & 1 ? '#fff' : '#000';
    g.fillRect(bit * width / 20, height - 8, width / 20, 8);
  }
}

class Mac {
  visitors = new Map();         // code to what is known of a visitor
  heard = [];                   // messages, for checks
  sent = [];
  given = new Set();
  isStreaming = true;           // stills
  silent = false;               // does not answer at all
  peers = 0;
  #relay; #key = createKey(); #canvas; #number = 0; #still = 0; #used = new Set();

  static async start({ kind = 'permanent', width = 1280, height = 720, look = '', stills = true, auto = false, sound = true, keys } = {}) {
    const mac = new Mac();
    Object.assign(mac, { stills, auto, sound, kind });
    mac.identity = await createIdentity();
    mac.secret = crypto.getRandomValues(new Uint8Array(16));
    mac.secrets = await deriveSecrets(mac.secret);
    mac.key = await exportPublic(mac.identity.publicKey);
    const short = concat(new Uint8Array([2 + (mac.key[64] & 1)]), mac.key.slice(1, 33));
    mac.link = `https://x/#${toBase64URL(concat(new Uint8Array([16 | kinds[kind], 0, 1]), mac.secret, short))}`;
    mac.#canvas = Object.assign(document.createElement('canvas'), { width, height });
    const g = mac.#canvas.getContext('2d', { alpha: false });
    mac.started = Date.now();
    // Only pictures whose number is right for their time, however busy the machine is.
    mac.timer = setInterval(() => {
      const number = Math.floor((Date.now() - mac.started) / 1000 * rate);
      if (number === mac.#number || mac.isPaused) return;
      mac.#number = number;
      draw(g, mac.#canvas.width, mac.#canvas.height, number, look);
    }, 8);
    draw(g, width, height, 0, look);
    mac.picture = mac.#canvas.captureStream();
    mac.context = new AudioContext({ sampleRate: 48000 });
    await mac.context.resume();
    mac.#beep();
    mac.stiller = setInterval(() => mac.#sendStills(), 1000);
    await mac.connect();
    return mac;
  }

  // At every full second of the picture.
  #beep() {
    const out = this.context.createMediaStreamDestination(), gain = this.context.createGain(), tone = this.context.createOscillator();
    gain.gain.value = 0; tone.frequency.value = 880; tone.connect(gain).connect(out); tone.start();
    let next = 1;
    setInterval(() => {
      const now = (Date.now() - this.started) / 1000;
      while (next < now + 0.5) {
        if (next > now + 0.05) {
          const at = this.context.currentTime + next - now;
          gain.gain.setValueAtTime(0.5, at); gain.gain.setValueAtTime(0, at + 0.06);
        }
        next++;
      }
    }, 100);
    this.tone = out.stream;
  }

  resize(width, height) { this.#canvas.width = width; this.#canvas.height = height; }

  async connect() {
    this.#relay = new WebSocket(relays[0].url);
    await new Promise(resolve => { this.#relay.onopen = resolve; });
    this.#relay.send(JSON.stringify(['REQ', 'm', { '#x': [this.secrets.up] }]));
    this.#relay.onmessage = ({ data }) => { const [type, , event] = JSON.parse(data); if (type === 'EVENT') this.#receive(event.content); };
    // Tells pages that wait to say hello.
    this.#publish(this.secrets.all, await this.secrets.seal(new Uint8Array(16), this.secrets.all));
  }
  disconnect() { this.#relay.onmessage = null; this.#relay.close(); }

  async #publish(topic, wire) { this.#relay.send(JSON.stringify(['EVENT', await createEvent(topic, wire, this.#key)])); }

  async tell(visitor, message) {
    this.sent.push(message.t);
    if (message.hn) this.given.add(`${message.t} ${message.hn}`);
    this.#publish(visitor.down, await sealEnvelope(JSON.stringify({ sid: visitor.sid, ...message }), this.identity, visitor.key, visitor.down, this.secrets));
  }

  async #receive(wire) {
    const sender = (await this.secrets.open(wire, this.secrets.up)).slice(0, 65);
    const message = JSON.parse(await openEnvelope(wire, this.identity, sender, this.secrets.up, this.secrets));
    const code = await this.secrets.code(sender);
    this.heard.push({ code, ...message });
    if (this.silent) return;
    if (!this.visitors.has(code)) this.visitors.set(code, { key: sender, code, down: await this.secrets.down(sender), state: 'new', name: '' });
    const visitor = this.visitors.get(code);
    const proves = !!visitor.proofs?.has(message.hn);
    if (message.t !== 'answer') visitor.sid = message.sid;
    switch (message.t) {
      case 'hello':
        if (visitor.state === 'denied') this.tell(visitor, { t: 'denied' });
        else if (this.isFull && visitor.state !== 'live') this.tell(visitor, { t: 'full' });
        else if (visitor.isAdmitted) this.#offer(visitor);
        else if (proves && visitor.state === 'waiting') this.#wait(visitor);
        else if (!proves) this.tell(visitor, { t: 'prove', hn: this.#proof(visitor) });
        else { visitor.state = 'door'; this.tell(visitor, { t: 'door', hn: this.#proof(visitor), stills: this.stills }); }
        break;
      case 'ask':
        if (visitor.isAdmitted) return;
        if (!proves || this.isForgetful) {
          this.isForgetful = false;
          visitor.proofs = null;
          this.tell(visitor, { t: 'prove', hn: this.#proof(visitor) });
          return;
        }
        if (message.discord) {
          // As the app works it out, from its own key and the visitor's.
          const text = concat(new TextEncoder().encode('screc discord 1'), this.key, sender, fromBase64URL(message.discord.salt));
          visitor.verifier = toBase64URL(new Uint8Array(await crypto.subtle.digest('SHA-256', text)));
          const isGood = message.discord.code.startsWith('good') && !this.#used.has(message.discord.code);
          this.#used.add(message.discord.code);
          if (!isGood) { this.tell(visitor, { t: 'login', hn: this.#proof(visitor) }); return; }
          visitor.name = 'Zoe Winter';
        } else visitor.name = message.name;
        visitor.isVerified = !!message.discord;
        visitor.state = 'waiting';
        this.#wait(visitor);
        if (this.auto) this.allow(code);
        break;
      case 'answer':
        if (message.hn === visitor.nonce) await visitor.peer.setRemoteDescription({ type: 'answer', sdp: quick(message.sdp) });
        break;
    }
  }

  gave(kind, proof) { return this.given.has(`${kind} ${proof}`); }

  // Like the app's: never the same twice, and all of them count.
  #proof(visitor) {
    const proof = token();
    (visitor.proofs ??= new Set()).add(proof);
    return proof;
  }

  #wait(visitor) { this.tell(visitor, { t: 'wait', hn: this.#proof(visitor), ...(visitor.isVerified && { name: visitor.name }) }); }
  allow(code) { const visitor = this.visitors.get(code); visitor.isAdmitted = true; this.#offer(visitor); }
  deny(code) { const visitor = this.visitors.get(code); visitor.state = 'denied'; this.tell(visitor, { t: 'denied' }); }

  async #offer(visitor) {
    if (visitor.offered === visitor.sid) { if (visitor.offer) this.tell(visitor, visitor.offer); return; }
    visitor.offered = visitor.sid;
    visitor.offer = null;
    const old = visitor.state === 'live' ? visitor : null;
    old?.channel.send('{"t":"replaced"}');
    const peer = visitor.peer = new RTCPeerConnection();
    const channel = visitor.channel = peer.createDataChannel('c');
    const stream = new MediaStream([...this.picture.getTracks(), ...(this.sound ? this.tone.getTracks() : [])]);
    for (const track of [...stream.getVideoTracks(), ...stream.getAudioTracks()]) peer.addTrack(track, stream);
    const codecs = RTCRtpReceiver.getCapabilities('video').codecs.filter(codec => /h264/i.test(codec.mimeType));
    peer.getTransceivers()[0].setCodecPreferences(codecs);
    const { encodings } = peer.getSenders()[0].getParameters();
    channel.onopen = () => {
      visitor.state = 'live'; this.peers++;
      channel.send(JSON.stringify({ t: 'quality', on: true }));  // from an app of before
      if (this.isPaused) channel.send('{"t":"paused"}');
      this.notice({ t: 'viewers', n: this.live.length });
    };
    channel.onmessage = ({ data }) => { const said = JSON.parse(data); visitor.said = said; if (said.t === 'name') visitor.name = said.name; if (said.t === 'bye') visitor.state = 'gone'; };
    await peer.setLocalDescription();
    if (encodings?.length) {
      const sender = peer.getSenders()[0], parameters = sender.getParameters();
      parameters.encodings[0].maxBitrate = 6e6; parameters.degradationPreference = 'maintain-resolution';
      await sender.setParameters(parameters).catch(() => {});
    }
    await Promise.race([sleep(1500), new Promise(resolve => { peer.onicegatheringstatechange = () => peer.iceGatheringState === 'complete' && resolve(); })]);
    visitor.offer = { t: 'offer', hn: visitor.nonce = token(), sdp: peer.localDescription.sdp };
    this.tell(visitor, visitor.offer);
  }

  get live() { return [...this.visitors.values()].filter(visitor => visitor.state === 'live'); }
  in(state) { return [...this.visitors.values()].filter(visitor => visitor.state === state).map(({ code, name }) => ({ code, name })); }
  notice(notice) { for (const { channel } of this.live) if (channel.readyState === 'open') channel.send(JSON.stringify(notice)); }

  pause() { this.isPaused = true; this.notice({ t: 'paused' }); }
  resume() { this.isPaused = false; this.notice({ t: 'resumed' }); }
  kick(code) { const visitor = this.visitors.get(code); this.notice({ t: 'kicked' }); visitor.isAdmitted = false; visitor.state = 'denied'; }
  end() { this.notice({ t: 'ended' }); this.silent = true; }
  // The line is cut without a word.
  cut() { for (const visitor of this.live) { visitor.peer.close(); visitor.state = 'gone'; visitor.offered = null; } }
  slower(kilobits) { for (const { peer } of this.live) { const sender = peer.getSenders()[0], p = sender.getParameters(); p.encodings[0].maxBitrate = kilobits * 1000; sender.setParameters(p); } }

  #sendStills() {
    if (!this.stills || !this.isStreaming || this.silent || this.isPaused) return;
    const guests = [...this.visitors.values()].filter(({ state }) => state === 'door' || state === 'waiting');
    if (!guests.length) return;
    const visitor = guests[this.#still % guests.length];
    const small = new OffscreenCanvas(32, 18).getContext('2d');
    small.imageSmoothingQuality = 'high';
    small.drawImage(this.#canvas, 0, 0, 32, 18);
    const { data } = small.getImageData(0, 0, 32, 18), pixels = new Uint8Array(1152);
    for (let n = 0; n < 576; n++) {
      const word = data[4 * n] >> 3 << 11 | data[4 * n + 1] >> 2 << 5 | data[4 * n + 2] >> 3;
      pixels[2 * n] = word >> 8; pixels[2 * n + 1] = word & 255;
    }
    this.tell(visitor, { t: 'still', n: ++this.#still, w: this.#canvas.width, h: this.#canvas.height, p: toBase64URL(pixels) });
  }
}

window.Mac = Mac;
window.toBase64URL = toBase64URL;
