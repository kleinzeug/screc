// Finds the Mac over the relays, connects to it, and keeps trying as long as that makes
// sense. Knows nothing about the page: `onState` is told what to show.
//
// It knocks without a name. The Mac then says that this visitor is at the door, and sends
// tiny stills. Only `ask` bothers the person recording.
//
// States: connecting, door, waiting, offline, unreachable, full, live, reconnecting, ended,
// removed, denied, replaced, blocked.
import { createIdentity, deriveSecrets, fromBase64URL, maxWireLength, openEnvelope, sealEnvelope, toBase64URL } from './link.js';
import { exportPublic } from './hpke.js';
import { stillLength } from './scene.js';
import { createEvent, createKey, isGenuine, kind } from './nostr.js';
import { relaysFor } from './relays.js';

const seconds = 1000;
const replyTime = 8 * seconds;         // no word from the Mac: it is not recording
const directTime = 20 * seconds;       // no direct connection: there will not be one
const answerTime = 5 * seconds;        // the answer may have got lost
const maxSeen = 500;
const slowdownTime = 3.2 * seconds;    // the Mac takes one hello per 3 s
const gatheringTime = 2 * seconds;
// Both ends have to know their own address on the internet: the Mac's router lets a viewer in
// only once the Mac has sent something to the viewer's. The Mac asks the same server.
const addressServers = [{ urls: 'stun:stun.cloudflare.com:3478' }];
// The Mac forgets whoever is silent for 90 s at the door, or for 150 s waiting.
const reminder = { door: 45 * seconds, waiting: 30 * seconds, offline: 60 * seconds, full: 30 * seconds, unreachable: 60 * seconds };
// States only the visitor can leave.
const final = ['removed', 'denied', 'replaced', 'blocked'];

export const token = () => toBase64URL(crypto.getRandomValues(new Uint8Array(16)));
const sleep = time => new Promise(resolve => setTimeout(resolve, time));

export class Session {
  state = '';
  name = '';
  isVerified = false;    // the Mac has checked the name
  code = '';
  peer = null;
  onState = () => {};
  onTrack = () => {};
  onNotice = () => {};
  onStill = () => {};      // { width, height, pixels }: of the real picture, and 32 × 18 in RGB565
  onLoginFailed = () => {};
  mustAsk = false;         // even if the Mac still has them waiting under the last name
  sendsStills = false;     // whether the Mac shows any before it lets somebody in

  #link; #secrets; #identity; #down;
  #relays = [];
  #seen = new Set();
  #id = null;            // of this attempt; the Mac's replies name it
  #proof = null;         // from the Mac, for the next hello: shows that this is no replay
  #greeting = null;      // the sealed hello, the same for every relay
  #wish = null;          // { name } or { discord }, once the visitor has asked
  #hasAsked = false;     // during this visit
  #isAsking = false;     // what was sent last, for a repetition
  #still = 0;            // number of the last one
  #answer = null;        // { nonce, wire }
  #channel = null;
  #timer = 0;            // the one thing to happen next
  #watchdog = 0;
  #wasLive = false;

  static async create(link) {
    const session = new Session();
    session.#link = link;
    session.#secrets = await deriveSecrets(link.secret);
    session.saved = await Identities.load(session.#secrets.up);
    session.#identity = session.saved.identity;
    // Whoever was never let in may have to give another name.
    session.mustAsk = !session.saved.wasLetIn;
    const key = session.key = await exportPublic(session.#identity.publicKey);
    session.host = link.host;
    session.#down = await session.#secrets.down(key);
    session.code = await session.#secrets.code(key);
    addEventListener('pagehide', () => session.#say({ t: 'bye' }));
    document.addEventListener('visibilitychange', () => {
      if (!document.hidden && reminder[session.state]) session.#hello();
    });
    return session;
  }

  start() { this.#attempt('connecting'); }

  // May I watch? With a name, or with a login that the Mac checks: { code, salt }.
  // It stands until the page is closed, also for the next recording.
  ask(wish) {
    this.#wish = wish;
    this.#hasAsked = true;
    if (wish.name !== undefined) {
      this.name = wish.name;
      this.isVerified = false;
      this.keep();
    }
    // Without a proof that is still good the next knock leads here again.
    if (this.#proof) this.#ask(); else this.#hello();
  }

  rename(name) {
    this.name = name;
    if (this.#wish) this.#wish = { name };
    this.keep();
    this.#say({ t: 'name', name });
  }

  // Forgets name, login and key. The next visit is that of a stranger.
  async logOut() {
    this.#say({ t: 'bye' });
    this.#finish('replaced');
    await Identities.remove(this.#secrets.up);
  }

  // How well it plays, once a second.
  report(stats) { this.#say({ t: 'stats', ...stats }); }

  // Resolves when it is stored. Also for whoever leaves the page to log in: they have to come
  // back with the same key.
  keep() {
    this.saved.name = this.name;
    this.saved.isVerified = this.isVerified;
    return Identities.save(this.#secrets.up,
      { identity: this.#identity, name: this.name, isVerified: this.isVerified, wasLetIn: this.saved.wasLetIn });
  }

  #set(state) {
    if (state === this.state) return;
    this.state = state;
    this.onState(state);
  }

  #next(time, action) {
    clearTimeout(this.#timer);
    this.#timer = setTimeout(action, time);
  }

  // MARK: Looking for the Mac

  // A new attempt, which ends the one before.
  #attempt(state) {
    this.#drop();
    this.#renew();
    this.#set(state);
    this.#hello();
  }

  #renew() {
    this.#id = token();
    this.#answer = this.#proof = null;
    this.#still = 0;
  }

  #sealHello() {
    return this.#seal({ t: 'hello', sid: this.#id, v: 1, ...(this.#proof && { hn: this.#proof }) });
  }


  async #ask() {
    if (final.includes(this.state) || this.peer) return;
    const id = this.#id;
    this.#isAsking = true;
    // No answer may also mean that the proof is too old: then a knock brings a new one.
    this.#next(replyTime, () => this.#hello());
    const request = await this.#seal({ t: 'ask', sid: id, hn: this.#proof, ...this.#wish });
    if (id === this.#id && !this.peer) this.#relays.forEach(relay => relay.publish(request));
  }

  async #hello() {
    // Once an offer is there, the connection has its own reminders.
    if (final.includes(this.state) || this.peer) return;
    const id = this.#id;
    this.#isAsking = false;
    this.#next(replyTime, () => this.#unanswered());
    const greeting = await this.#sealHello();
    if (id !== this.#id) return;
    this.#greeting = greeting;
    this.#listen();
    this.#relays.forEach(relay => relay.publish(greeting));
  }

  #unanswered() {
    // Whoever was waiting is not waiting any more: sharing was stopped.
    this.#set(this.#relays.some(relay => relay.isOpen) ? 'offline' : 'unreachable');
    this.#remind();
  }

  #remind() {
    const time = reminder[this.state];
    if (time) this.#next(time * (0.9 + Math.random() * 0.2), () => this.#hello());
  }

  #listen() {
    if (this.#relays.length) return;
    const topics = [this.#down, this.#secrets.all];
    this.#relays = relaysFor(this.#link.relays).map(url => new Relay(url, topics, {
      onOpen: relay => {
        if (this.#greeting && !final.includes(this.state)) relay.publish(this.#greeting);
        if (this.state === 'unreachable') this.#set('offline');
      },
      onEvent: event => this.#receive(event),
      topic: this.#secrets.up,
    }));
  }

  #hangUp() {
    this.#relays.forEach(relay => relay.close());
    this.#relays = [];
    this.#greeting = null;
  }

  #seal(message) {
    return sealEnvelope(JSON.stringify(message), this.#identity, this.#link.host, this.#secrets.up, this.#secrets);
  }

  async #receive(event) {
    const topic = event?.tags?.[0]?.[1], wire = event?.content;
    if (topic !== this.#down && topic !== this.#secrets.all) return;
    if (typeof wire !== 'string' || wire.length > maxWireLength || this.#seen.has(wire)) return;
    if (!await isGenuine(event)) return;
    if (topic === this.#secrets.all) {
      // Anyone with the link could have sent it, so it is only a reason to ask.
      try { await this.#secrets.open(wire, topic); } catch { return; }
      if (!this.#isNew(wire)) return;
      if (!this.peer && !final.includes(this.state)) this.#next(Math.random() * 500, () => this.#hello());
      return;
    }
    let message;
    try {
      message = JSON.parse(await openEnvelope(wire, this.#identity, this.#link.host, topic, this.#secrets));
    } catch { return; }
    if (!this.#isNew(wire) || message.sid !== this.#id || this.#isConnected) return;
    // Anyone with the link can wrap an old message anew, which would end the attempt it
    // belongs to. Proofs are never the same twice. The Mac does repeat its offers.
    if (message.hn && message.t !== 'offer' && !this.#isNew(`${message.t} ${message.hn}`)) return;
    switch (message.t) {
      case 'prove':
        // Also when the proof got too old for asking.
        this.#putOff(message.hn);
        if (this.#isAsking && this.#wish) this.#ask(); else this.#hello();
        break;
      case 'door':
        this.#putOff(message.hn);
        this.sendsStills = message.stills === true;
        if (this.#wish) { this.#ask(); break; }
        this.#set('door');
        this.#remind();
        break;
      case 'wait':
        this.#putOff(message.hn);
        if (this.mustAsk && !this.#hasAsked && typeof message.name !== 'string') {
          this.#set('door');
          this.#remind();
          break;
        }
        // Its code is used up. Another recording takes another login.
        if (this.#wish?.discord) this.#wish = null;
        if (typeof message.name === 'string') {
          this.name = message.name;
          this.isVerified = true;
          this.keep();
        }
        this.#set('waiting');
        this.#remind();
        break;
      case 'login':
        this.#putOff(message.hn);
        this.#wish = null;
        this.onLoginFailed();
        this.#set('door');
        this.#remind();
        break;
      case 'still': this.#show(message); break;
      case 'full': if (this.peer) return; this.#putOff(); this.#set('full'); this.#remind(); break;
      case 'denied': this.#finish('denied'); break;
      case 'slowdown': if (!this.peer) this.#next(slowdownTime, () => this.#isAsking && this.#wish ? this.#ask() : this.#hello()); break;
      case 'offer': this.#connect(message); break;
    }
  }

  // They may overtake each other.
  #show({ n, w, h, p }) {
    if (![n, w, h].every(Number.isSafeInteger) || n <= this.#still || w < 1 || h < 1) return;
    let pixels;
    try { pixels = fromBase64URL(p); } catch { return; }
    if (pixels.length !== stillLength) return;
    this.#still = n;
    this.onStill({ width: w, height: h, pixels });
  }

  // Only what could be opened is remembered, so strangers cannot fill it up. Every relay
  // delivers its own copy, and they are opened at the same time.
  #isNew(wire) {
    if (this.#seen.has(wire)) return false;
    this.#seen.add(wire);
    if (this.#seen.size > maxSeen) this.#seen.delete(this.#seen.values().next().value);
    return true;
  }

  // The offer that was here does not count any more, if there was one.
  #putOff(proof) {
    this.#drop();
    this.#answer = null;
    if (proof) this.#proof = proof;
  }

  // MARK: Connected to the Mac

  get #isConnected() { return this.peer?.connectionState === 'connected'; }

  async #connect({ sdp, hn, ice }) {
    if (this.#answer?.nonce === hn) {
      // It asks again, so the answer got lost.
      if (this.#answer.wire) this.#relays.forEach(relay => relay.publish(this.#answer.wire));
      return;
    }
    // Another offer: the Mac has given up on the one before.
    this.#drop();
    const answer = this.#answer = { nonce: hn, wire: null };
    if (this.state !== 'reconnecting') this.#set('connecting');
    const id = this.#id;
    const peer = this.peer = new RTCPeerConnection({ iceServers: [...addressServers, ...(Array.isArray(ice) ? ice : [])] });
    this.#next(answerTime, () => this.#stillNot(peer));
    this.#watchdog = setTimeout(() => this.#finish('blocked'), directTime);
    peer.onconnectionstatechange = () => { if (peer === this.peer) this.#changed(peer); };
    peer.ontrack = event => { if (peer === this.peer) this.onTrack(event); };
    peer.ondatachannel = ({ channel }) => {
      if (peer !== this.peer) return;
      this.#channel = channel;
      channel.onmessage = ({ data }) => { if (peer === this.peer) this.#notice(data); };
    };
    try {
      await peer.setRemoteDescription({ type: 'offer', sdp });
      await peer.setLocalDescription(await peer.createAnswer());
      await Promise.race([sleep(gatheringTime), new Promise(resolve => {
        const check = () => peer.iceGatheringState === 'complete' && resolve();
        peer.onicegatheringstatechange = check;
        check();
      })]);
      answer.wire = await this.#seal({ t: 'answer', sid: id, hn, sdp: peer.localDescription.sdp });
    } catch (error) {
      if (peer === this.peer) this.#finish('blocked');
      return;
    }
    if (peer === this.peer) this.#relays.forEach(relay => relay.publish(answer.wire));
  }

  // Another hello makes the Mac repeat its offer if it never got the answer. Sealed anew,
  // because the Mac ignores what it has seen before.
  async #stillNot(peer) {
    if (peer !== this.peer || peer.connectionState === 'connected') return;
    this.#next(answerTime, () => this.#stillNot(peer));
    const greeting = await this.#sealHello();
    if (peer === this.peer) this.#relays.forEach(relay => relay.publish(greeting));
  }

  #changed(peer) {
    switch (peer.connectionState) {
      case 'connected':
        clearTimeout(this.#watchdog);
        clearTimeout(this.#timer);
        this.#wasLive = true;
        if (!this.saved.wasLetIn) { this.saved.wasLetIn = true; this.keep(); }
        this.#set('live');
        this.#hangUp();
        break;
      case 'disconnected':
        // Often mends itself.
        this.#next(4 * seconds, () => { if (peer === this.peer) this.#attempt('reconnecting'); });
        break;
      case 'failed':
        if (this.#wasLive) this.#attempt('reconnecting');
        else this.#finish('blocked');
        break;
    }
  }

  #notice(data) {
    let notice;
    try { notice = JSON.parse(data); } catch { return; }
    switch (notice.t) {
      case 'ended': this.#ended(); break;
      case 'kicked': this.#finish('removed'); break;
      case 'replaced': this.#finish('replaced'); break;
      // Somebody else was faster. Asking again brings the reply for that.
      case 'full': this.#attempt('reconnecting'); break;
      default: this.onNotice(notice);
    }
  }

  #ended() {
    this.#drop();
    this.#set('ended');
    // A link for one recording is worthless now. The other one waits for the next.
    if (this.#link.kind === 'permanent') {
      this.#next(6 * seconds, () => {
        this.#renew();
        this.#set('offline');
        this.#hello();
      });
    }
  }

  #finish(state) {
    this.#drop();
    this.#hangUp();
    this.#set(state);
  }

  #say(message) {
    if (this.#channel?.readyState === 'open') this.#channel.send(JSON.stringify(message));
  }

  #drop() {
    clearTimeout(this.#timer);
    clearTimeout(this.#watchdog);
    this.peer?.close();
    this.peer = this.#channel = null;
  }
}

// The time for events: relays refuse those that seem old or from the future. If this device
// is wrong about it, the server this page came from knows better.
const clock = {
  offset: 0,
  asked: -Infinity,
  get now() { return Math.floor((Date.now() + this.offset) / seconds); },
  correct() {
    if (performance.now() - this.asked < 60 * seconds) return this.answer;
    this.asked = performance.now();
    return this.answer = fetch(location.pathname, { method: 'HEAD', cache: 'no-store' }).then(response => {
      const time = Date.parse(response.headers.get('date'));
      if (time) this.offset = time - Date.now();
    }).catch(() => { /* then it stays as it is */ });
  },
};
// Relays word it differently; the same list is in screc/Live/RelayPool.swift.
const isAboutTime = reason => /created_at|too old|expired|future|too early|too late|timestamp/i.test(reason);

// One relay. Any one of them is enough, so failing quietly is fine.
class Relay {
  isOpen = false;
  #socket = null;
  #key = createKey();
  #retry = 1 * seconds;
  #timer = 0;
  #sent = new Map();     // event id to message, for one more try

  constructor(url, topics, { onOpen, onEvent, topic }) {
    Object.assign(this, { url, topics, onOpen, onEvent, topic });
    this.#connect();
  }

  #connect() {
    const socket = this.#socket = new WebSocket(this.url);
    socket.onopen = () => {
      this.isOpen = true;
      this.#retry = 1 * seconds;
      socket.send(JSON.stringify(['REQ', 's', { kinds: [kind], '#x': this.topics, limit: 0 }]));
      this.onOpen(this);
    };
    socket.onmessage = ({ data }) => {
      try {
        const [type, second, third, reason] = JSON.parse(data);
        if (type === 'EVENT') this.onEvent(third);
        if (type === 'OK') this.#confirmed(second, third, String(reason));
      } catch { /* not for us */ }
    };
    socket.onclose = () => {
      this.isOpen = false;
      if (this.#socket !== socket) return;
      this.#timer = setTimeout(() => this.#connect(), this.#retry * (0.8 + Math.random() * 0.4));
      this.#retry = Math.min(2 * this.#retry, 60 * seconds);
    };
  }

  async publish(wire, isRetry = false) {
    const event = await createEvent(this.topic, wire, this.#key, clock.now);
    if (!this.isOpen || this.#socket?.readyState !== WebSocket.OPEN) return;
    if (this.#sent.size > 20) this.#sent.clear();  // it does not confirm at all
    if (!isRetry) this.#sent.set(event.id, wire);
    this.#socket.send(JSON.stringify(['EVENT', event]));
  }

  async #confirmed(id, isAccepted, reason) {
    const wire = this.#sent.get(id);
    this.#sent.delete(id);
    if (!wire || isAccepted || !isAboutTime(reason)) return;
    await clock.correct();
    this.publish(wire, true);
  }

  close() {
    clearTimeout(this.#timer);
    const socket = this.#socket;
    this.#socket = null;
    this.isOpen = false;
    socket?.close();
  }
}

// One key per link, so that nobody can recognise a visitor from one link to another. The
// private key stays in the browser's store and cannot be read, only used. Filed under a
// value derived from the link, not under the link itself.
export const Identities = {
  async store(mode) {
    const request = indexedDB.open('screc-live', 1);
    request.onupgradeneeded = () => request.result.createObjectStore('links');
    return (await done(request)).transaction('links', mode).objectStore('links');
  },
  async load(id) {
    try {
      const saved = await done((await this.store('readonly')).get(id));
      if (saved) return saved;
    } catch { /* some private windows have no store: then it is good for this visit */ }
    return { identity: await createIdentity(), name: '', isVerified: false, wasLetIn: false };
  },
  async save(id, entry) {
    try { await done((await this.store('readwrite')).put(entry, id)); } catch { /* as above */ }
  },
  async remove(id) {
    try { await done((await this.store('readwrite')).delete(id)); } catch { /* as above */ }
  },
};

const done = request => new Promise((resolve, reject) => {
  request.onsuccess = () => resolve(request.result);
  request.onerror = () => reject(request.error);
});
