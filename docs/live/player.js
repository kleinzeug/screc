// Watching: the live picture, the replay on top of it, and what floats above both.
import { Arrivals, Meter, Patience, Playback } from './quality.js';
import { Replay } from './replay.js';
import { fadeTime } from './scene.js';

const $ = id => document.getElementById(id);
const root = document.documentElement;
const quietTime = 4000;
const maxHidden = 0.12;         // of the picture: filling the screen may cut that much off
const jump = 10;

// Whether a picture of this shape fills a screen of that one without losing much.
export function fills(picture, screen) {
  const [a, b] = [picture.width / picture.height, screen.width / screen.height];
  return 1 - Math.min(a / b, b / a) <= maxHidden;
}

export class Player {
  isHostPaused = false;
  isSlow = false;               // says the Mac
  isBehind = false;             // the replay is what is seen
  isHalted = false;             // by the visitor
  size = null;                  // of the picture
  onPicture = () => {};         // the first one of a connection

  #session; #live = $('video'); #second = $('replay');
  #replay = Replay.isPossible ? new Replay($('replay')) : null;
  #playback = null; #patience = new Patience(); #meter = null;
  #arrivals = new Arrivals(); #leaving = null;
  #isMuted = false; #stamp; #zoom = null; #turn = 0;
  #timer = 0; #toggled = 0; #from = null; #isWatching = false;

  constructor(session) {
    this.#session = session;
    $('back').hidden = !this.#replay;
    if (this.#replay) this.#replay.onEnd = () => this.goLive();
    const on = (id, action) => $(id).addEventListener('click', action);
    on('pause', () => this.toggle());
    on('back', () => this.goBack());
    on('live', () => this.goLive());
    on('mute', () => this.toggleSound());
    on('zoom', () => this.toggleZoom());
    on('full', () => this.toggleFullScreen());
    on('who', () => this.#openMenu($('menu').hidden));
    this.#listen();
    this.#live.addEventListener('resize', () => {
      this.size = { width: this.#live.videoWidth, height: this.#live.videoHeight };
      this.fit();
    });
    addEventListener('resize', () => this.fit());
    setInterval(() => this.#measure(), 1000);
    setInterval(() => this.#showPlace(), 250);
  }

  // MARK: Connection

  take({ receiver, streams, track }) {
    const isNew = this.#playback?.peer !== this.#session.peer;
    if (isNew) {
      this.stop();
      this.#playback = new Playback(this.#session.peer);
      this.#playback.wantsQuality = this.#patience.isShaky;
      this.isHostPaused = this.isSlow = false;  // the Mac says so again if it still is
    }
    if (track.kind === 'video' || track.kind === 'audio') this.#replay?.listen(receiver, isNew);
    if (this.#live.srcObject === streams[0]) return;
    this.#live.srcObject = streams[0];
    this.#stamp = undefined;
    this.#follow(++this.#turn);
    this.#start();
  }

  stop() {
    this.#turn++;
    this.#playback?.stop();
    this.#playback = null;
    clearTimeout(this.#leaving);
    this.#leaving = null;
    this.#leaveReplay();
    this.#live.srcObject = null;
  }

  // The last picture stays until it has faded, unless new ones come before.
  leave() {
    this.#turn++;
    this.#playback?.stop();
    this.#playback = null;
    this.#leaving ??= setTimeout(() => this.stop(), fadeTime + 100);
  }

  // Follows which picture is seen, by its stamp. The first one is news.
  #follow(turn) {
    const video = this.#live;
    let isFirst = true;
    this.#arrivals = new Arrivals();
    const next = (now, picture) => {
      if (turn !== this.#turn) return;
      const { rtpTimestamp, width, height } = picture;
      this.#arrivals.note(picture);
      this.#stamp = rtpTimestamp;
      if (isFirst) {
        isFirst = false;
        this.size = { width, height };
        this.fit();
        this.onPicture();
      }
      video.requestVideoFrameCallback(next);
    };
    if (video.requestVideoFrameCallback) { video.requestVideoFrameCallback(next); return; }
    video.addEventListener('playing', () => { if (turn === this.#turn) this.onPicture(); }, { once: true });
  }

  async #start() {
    this.#applySound();
    try {
      await this.#live.play();
    } catch (error) {
      if (error.name !== 'NotAllowedError') return;
      // Without a click since the page was opened, browsers only play silently.
      // The sound button in the bar shows it, and turns it on.
      this.#isMuted = true;
      this.#applySound();
      await this.#live.play().catch(() => {});
    }
  }

  // MARK: Pause, back, live

  toggle() { if (this.isHalted) this.play(); else this.pause(); }

  async pause() {
    if (this.isHalted) return;
    this.isHalted = true;
    this.#show();
    if (this.isBehind) { this.#second.pause(); return; }
    // While nothing moves there either, there is nothing to put on top.
    if (this.isHostPaused || !await this.#enterReplay(0)) this.#live.pause();
  }

  async play() {
    if (!this.isHalted) return;
    this.isHalted = false;
    this.#show();
    if (this.isBehind) await this.#replay.play();
    else await this.#live.play().catch(() => {});
  }

  async goBack() {
    if (!this.#replay) return;
    this.wake();
    if (!this.isBehind) { await this.#enterReplay(jump); return; }
    const time = this.#second.currentTime - jump;
    if (this.#replay.seek(Math.max(time, this.#replay.start ?? 0))) return;
    if (await this.#replay.open({ time }) && !this.isHalted) this.#replay.play();
  }

  goLive() {
    const wasHalted = this.isHalted;
    this.isHalted = false;
    this.#leaveReplay();
    if (wasHalted || this.#live.paused) this.#live.play().catch(() => {});
  }

  // The live picture runs on underneath: it feeds the tape, and its numbers tell the Mac
  // and the buffer how the connection is.
  async #enterReplay(back) {
    if (!this.#replay) return false;
    this.isBehind = true;
    this.#applySound();
    const turn = this.#turn;
    const isThere = await this.#replay.open({ back, ...(this.#stamp !== undefined && { stamp: this.#stamp }) });
    if (turn !== this.#turn || !this.isBehind) return true;
    if (!isThere) {
      this.isBehind = false;
      this.#applySound();
      return false;
    }
    if (!this.isHalted) await this.#replay.play();
    root.classList.add('behind');
    this.#second.removeAttribute('aria-hidden');
    this.#show();
    return true;
  }

  #leaveReplay() {
    root.classList.remove('behind');
    this.#second.setAttribute('aria-hidden', true);
    if (this.isBehind) {
      this.isBehind = false;
      this.#second.muted = true;
      // Faded out first.
      setTimeout(() => { if (!this.isBehind) this.#replay.close(); }, 320);
    }
    this.isHalted = false;
    this.#applySound();
    this.#show();
  }

  // MARK: Sound

  #applySound() {
    this.#live.muted = this.#isMuted || this.isBehind;
    this.#second.muted = this.#isMuted;
    $('mute').setAttribute('aria-pressed', !this.#isMuted);
  }

  toggleSound() {
    this.#isMuted = !this.#isMuted;
    this.#applySound();
    if (this.#live.paused && !this.isHalted) this.#live.play().catch(() => {});
  }

  // MARK: Place on the screen

  get screen() { return { width: root.clientWidth, height: innerHeight }; }
  get isCovering() { return this.#zoom ?? (!!this.size && fills(this.size, this.screen)); }

  // Where a picture of this size is, or will be.
  placeOf(size) {
    const screen = this.screen, isCovering = this.#zoom ?? fills(size, screen);
    const scale = Math[isCovering ? 'max' : 'min'](screen.width / size.width, screen.height / size.height);
    const [width, height] = [size.width * scale, size.height * scale];
    return { x: (screen.width - width) / 2, y: (screen.height - height) / 2, width, height };
  }

  fit() {
    const isCovering = this.isCovering;
    root.classList.toggle('cover', isCovering);
    $('zoom').setAttribute('aria-pressed', isCovering);
    $('zoom').title = isCovering ? 'Show all of it (Z)' : 'Fill the screen (Z)';
  }

  toggleZoom() {
    if (!this.size) return;
    const before = this.placeOf(this.size);
    this.#zoom = !this.isCovering;
    const after = this.placeOf(this.size);
    this.fit();
    if (matchMedia('(prefers-reduced-motion: reduce)').matches) return;
    $('screen').animate([{ transform: `scale(${before.width / after.width})` }, { transform: 'none' }],
      { duration: 420, easing: 'cubic-bezier(.2, .8, .2, 1)' });
  }

  toggleFullScreen() {
    const isFull = document.fullscreenElement ?? document.webkitFullscreenElement;
    if (isFull) (document.exitFullscreen ?? document.webkitExitFullscreen).call(document);
    else if (root.requestFullscreen) root.requestFullscreen().catch(() => {});
    else if (root.webkitRequestFullscreen) root.webkitRequestFullscreen();
    else (this.isBehind ? this.#second : this.#live).webkitEnterFullscreen?.();  // older iPhones
  }

  // MARK: What floats

  // From the first picture on.
  watch(isWatching) {
    if (isWatching === this.#isWatching) return;
    this.#isWatching = isWatching;
    $('controls').hidden = !isWatching;
    if (isWatching) { this.wake(); return; }
    clearTimeout(this.#timer);
    root.classList.remove('quiet');
    this.#openMenu(false);
    $('slow').hidden = $('count').hidden = true;
  }

  get #isQuiet() { return root.classList.contains('quiet'); }

  wake() {
    root.classList.remove('quiet');
    clearTimeout(this.#timer);
    this.#timer = setTimeout(() => {
      const isInUse = !$('menu').hidden || !!$('controls').querySelector(':focus-visible');
      if (this.isHalted || isInUse || !this.#isWatching) return;
      root.classList.add('quiet');
    }, quietTime);
  }

  #openMenu(isOpen) {
    $('menu').hidden = !isOpen;
    $('who').setAttribute('aria-expanded', isOpen);
  }

  #listen() {
    const controls = $('controls');
    $('player').addEventListener('click', () => {
      if (!this.#isWatching) return;
      if (!$('menu').hidden) { this.#openMenu(false); this.wake(); return; }
      this.#toggled = performance.now();
      if (this.#isQuiet) { this.wake(); return; }
      clearTimeout(this.#timer);
      root.classList.add('quiet');
    });
    // Only a mouse that really moves: a hand on it always trembles, and a tap also sends this.
    addEventListener('pointermove', ({ pointerType, clientX: x, clientY: y }) => {
      if (pointerType !== 'mouse' || !this.#isWatching) return;
      if (performance.now() - this.#toggled < 500) { this.#from = { x, y }; return; }
      this.#from ??= { x, y };
      if (Math.hypot(x - this.#from.x, y - this.#from.y) < 5) return;
      this.#from = { x, y };
      this.wake();
    });
    controls.addEventListener('pointerdown', () => this.wake());
    controls.addEventListener('focusin', () => this.wake());
    addEventListener('keydown', event => {
      if (!this.#isWatching || event.metaKey || event.ctrlKey || event.altKey || event.target.matches('input')) return;
      if (event.key === 'Escape' && !$('menu').hidden) { this.#openMenu(false); $('who').focus(); return; }
      // On a button the space bar presses that button.
      const actions = { ArrowLeft: 'goBack', l: 'goLive', m: 'toggleSound', f: 'toggleFullScreen', z: 'toggleZoom',
        ...(!event.target.matches('button') && { ' ': 'toggle' }) };
      const action = actions[event.key.length === 1 ? event.key.toLowerCase() : event.key];
      this.wake();
      if (!action || event.repeat) return;
      event.preventDefault();
      this[action]();
    });
  }

  // Words and symbols for how it plays.
  #show() {
    root.classList.toggle('halted', this.isHalted);
    $('pause').setAttribute('aria-label', this.isHalted ? 'Play' : 'Pause');
    $('pause').title = `${this.isHalted ? 'Play' : 'Pause'} (space)`;
    this.showState();
    if (this.#isWatching) this.wake();
  }

  showState() {
    const isAway = this.#session.state === 'reconnecting';
    $('veil').hidden = !this.#isWatching || (!isAway && (!this.isHostPaused || this.isBehind || this.isHalted));
    $('veil-title').textContent = isAway ? 'Reconnecting' : 'Paused';
    $('veil-text').textContent = isAway ? 'The connection was lost.' : 'It goes on when they do.';
    $('slow').hidden = !this.#isWatching || !this.isSlow;
    $('badge').classList.toggle('off', isAway || this.isHostPaused || this.isBehind || this.isHalted);
    this.#showPlace();
  }

  #showPlace() {
    const isAway = this.#session.state === 'reconnecting';
    let text = isAway ? 'LOST' : this.isHostPaused ? 'PAUSED' : 'LIVE';
    if (!isAway && this.isBehind) {
      const lag = Math.max(0, Math.round(this.#replay.lag));
      text = `−${Math.floor(lag / 60)}:${String(lag % 60).padStart(2, '0')}`;
    } else if (!isAway && this.isHalted) text = 'PAUSED';
    if ($('badge-text').textContent !== text) $('badge-text').textContent = text;
  }

  // MARK: Numbers

  async #measure() {
    const peer = this.#session.state === 'live' && this.#session.peer;
    if (!peer) { this.#meter = null; return; }
    this.#meter ??= new Meter();
    const now = await this.#meter.read(peer, this.#arrivals.take()).catch(() => null);
    if (!now) return;
    this.#session.report({ congested: now.congested, loss: +now.loss.toFixed(3), freezes: now.freezes, rtt: now.roundTrip, delay: now.delay });
    if (!document.hidden && !this.isHostPaused && this.#playback) {
      this.#playback.wantsQuality = this.#patience.note(now.stalls);
    }
    if ($('menu').hidden) return;
    $('d-size').textContent = now.width ? `${now.width} × ${now.height}, ${now.frames} fps` : '–';
    $('d-rate').textContent = now.bitrate >= 1e6 ? `${(now.bitrate / 1e6).toFixed(1)} Mbit/s` : `${Math.round(now.bitrate / 1000)} kbit/s`;
    $('d-delay').textContent = now.delay === null ? '–' : now.delay >= 1000 ? `${(now.delay / 1000).toFixed(1)} s` : `${now.delay} ms`;
    $('d-loss').textContent = `${(100 * now.loss).toFixed(1)} %`;
    $('d-path').textContent = now.isRelayed ? 'over a TURN server' : 'direct';
  }
}
