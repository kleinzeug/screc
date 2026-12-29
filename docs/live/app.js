// The page: turns the session's state into words and buttons.
import { parseLink } from './link.js';
import { Session } from './session.js';
import { Meter, Playback } from './quality.js';

const $ = id => document.getElementById(id);
const video = $('video');

let link, session, playback, meter;
let isPaused = false;
let suggestsQuality = false; // the Mac, for who has not chosen
let hideTimer = 0;

// What each state without a picture says. `busy`: it goes on by itself.
const screens = {
  ready: {
    title: 'Watch live',
    text: () => link.kind === 'permanent'
      ? 'You have been sent a link to someone’s live screen recordings. They decide who gets in, so tell them who you are.'
      : 'You have been sent a link to a live screen recording. Your name is shown to the person recording.',
  },
  connecting: { title: 'Connecting', text: 'Looking for their Mac.', busy: true },
  waiting: { title: 'Waiting to be let in', text: 'They see your name and this code. It starts as soon as they allow it.', busy: true, code: true },
  offline: {
    title: 'Not live yet',
    text: 'Leave this page open: it starts by itself when they record. If they are recording right now, ask for a new link. This one may have been reset.',
    busy: true,
  },
  unreachable: { title: 'No connection', text: 'The servers that connect you to their Mac cannot be reached. Check your network. This page keeps trying.', busy: true },
  full: { title: 'No place free', text: 'As many people as they allow are watching. This page starts by itself when one of them leaves.', busy: true },
  ended: {
    title: 'The recording has ended',
    text: () => link.kind === 'permanent' ? 'The next one starts here by itself.' : 'This link was for that recording only.',
  },
  removed: { title: 'You were removed', text: 'The person recording has ended your access.' },
  denied: { title: 'Not let in', text: 'The person recording did not allow you to watch.' },
  replaced: { title: 'Playing somewhere else', text: 'You opened this link again in another tab or window.', action: 'Watch here' },
  blocked: {
    title: 'No direct connection',
    text: 'Your network and theirs do not let the video through. Try another network, such as your phone’s hotspot. Or ask them to add a TURN server in screc’s settings.',
    action: 'Try again',
  },
  unsupported: { title: 'Not in this browser', text: 'It lacks something that live video needs. A current Safari, Chrome, Edge or Firefox has it.' },
  invalid: { title: 'This link is incomplete', text: 'Copy all of it, including the long part after the # sign, or ask for it again.' },
  outdated: { title: 'This link is newer than this page', text: 'Reload the page. If that does not help, try again in a few minutes.', action: 'Reload' },
  framed: { title: 'Open this on its own', text: 'For your safety, live recordings do not play inside other websites.' },
};

function show(state) {
  document.body.dataset.state = state;
  const isWatching = state === 'live' || (state === 'reconnecting' && !$('player').hidden);
  $('player').hidden = !isWatching;
  $('card').hidden = isWatching;
  document.title = isWatching ? '● Live — screc' : 'Watch live — screc';
  if (isWatching) { updateVeil(); return; }
  if (document.fullscreenElement) document.exitFullscreen();

  const screen = screens[state] ?? screens.connecting;
  $('eyebrow').textContent = link?.kind === 'recording' ? 'Live recording' : link ? 'Live recordings' : 'screc live';
  $('title').textContent = screen.title;
  $('text').textContent = typeof screen.text === 'function' ? screen.text() : screen.text;
  $('card').classList.toggle('busy', !!screen.busy);
  $('form').hidden = state !== 'ready';
  $('code').hidden = !screen.code;
  $('action').hidden = !screen.action;
  $('action').textContent = screen.action ?? '';
  // Read out, and out of the way of a button that has gone.
  if (state !== 'ready' && document.activeElement === document.body && screen.action) $('action').focus();
}

// Over the last picture: why it does not move.
function updateVeil() {
  const isAway = session.state === 'reconnecting';
  $('veil').hidden = !isAway && !isPaused;
  $('veil-title').textContent = isAway ? 'Reconnecting' : 'Paused';
  $('veil-text').textContent = isAway ? 'The connection was lost.' : 'It goes on when they do.';
  $('badge').textContent = isAway ? 'LOST' : isPaused ? 'PAUSED' : 'LIVE';
  $('badge').classList.toggle('off', isAway || isPaused);
}

// MARK: Playing

async function play() {
  video.muted = false;
  try {
    await video.play();
  } catch (error) {
    if (error.name !== 'NotAllowedError') return;
    // Without a click since the page was opened, browsers only play silently.
    video.muted = true;
    $('unmute').hidden = false;
    await video.play().catch(() => {});
  }
  updateSound();
}

function updateSound() {
  $('mute').setAttribute('aria-pressed', video.muted);
  $('mute').setAttribute('aria-label', video.muted ? 'Unmute' : 'Mute');
  if (!video.muted) $('unmute').hidden = true;
}

function toggleSound() {
  video.muted = !video.muted;
  if (video.paused) video.play().catch(() => {});
  updateSound();
}

function applyQuality() {
  const isQuality = Playback.isAdjustable && (session.wantsQuality ?? suggestsQuality);
  if (playback) playback.wantsQuality = isQuality;
  $('realtime').setAttribute('aria-pressed', !isQuality);
  $('quality').setAttribute('aria-pressed', isQuality);
}

function toggleFullScreen() {
  if (document.fullscreenElement) document.exitFullscreen();
  else if ($('player').requestFullscreen) $('player').requestFullscreen().catch(() => {});
  else video.webkitEnterFullscreen?.();  // iPhone
}

// The bar steps aside while nobody moves.
function wake() {
  $('player').classList.remove('idle');
  clearTimeout(hideTimer);
  hideTimer = setTimeout(() => {
    if ($('details').hidden && !$('bar').contains(document.activeElement)) $('player').classList.add('idle');
  }, 3000);
}

async function measure() {
  const peer = session?.state === 'live' && session.peer;
  if (!peer) { meter = null; return; }
  meter ??= new Meter();
  const now = await meter.read(peer).catch(() => null);
  if (!now) return;
  session.report({ congested: now.congested, loss: +now.loss.toFixed(3), freezes: now.freezes, rtt: now.roundTrip, delay: now.delay });
  if ($('details').hidden) return;
  $('d-size').textContent = now.width ? `${now.width} × ${now.height}, ${now.frames} fps` : '–';
  $('d-rate').textContent = now.bitrate >= 1e6 ? `${(now.bitrate / 1e6).toFixed(1)} Mbit/s` : `${Math.round(now.bitrate / 1000)} kbit/s`;
  $('d-delay').textContent = now.delay === null ? '–' : now.delay >= 1000 ? `${(now.delay / 1000).toFixed(1)} s` : `${now.delay} ms`;
  $('d-loss').textContent = `${(100 * now.loss).toFixed(1)} %`;
  $('d-path').textContent = now.isRelayed ? 'over a TURN server' : 'direct';
}

// MARK: Start

function begin() {
  isPaused = false;
  session.start($('name').value.trim());
}

async function main() {
  // A page around this one could show its own words next to it, or have clicks land here.
  if (window.top !== window) { show('framed'); return; }
  try {
    link = parseLink(location.hash.slice(1));
  } catch (error) {
    show(error.reason === 'unknown version' ? 'outdated' : 'invalid');
    return;
  }
  if (!await isSupported()) { show('unsupported'); return; }

  session = await Session.create(link);
  $('code-tiles').replaceChildren(...[...session.code].map(letter => {
    const tile = document.createElement('span');
    tile.textContent = letter;
    return tile;
  }));
  $('code-tiles').setAttribute('aria-label', [...session.code].join(' '));
  $('d-code').textContent = session.code;
  $('name').value = $('rename').value = session.saved.name;
  $('mode').hidden = !Playback.isAdjustable;

  session.onState = state => {
    if (state === 'live') { $('rename').value = session.name; wake(); }
    else if (state !== 'reconnecting') {
      isPaused = false;
      $('slow').hidden = $('count').hidden = $('details').hidden = true;
      $('info').setAttribute('aria-expanded', false);
      video.srcObject = null;
    }
    show(state);
  };
  session.onTrack = ({ streams, track }) => {
    if (playback?.peer !== session.peer) {
      playback?.stop();
      playback = new Playback(session.peer);
      applyQuality();
      isPaused = false;
      $('slow').hidden = true;  // the Mac says so again if it still is
    }
    if (video.srcObject === streams[0]) return;
    video.srcObject = streams[0];
    play();
  };
  session.onNotice = notice => {
    switch (notice.t) {
      case 'paused': isPaused = true; updateVeil(); break;
      case 'resumed': isPaused = false; updateVeil(); break;
      // Apps older than this notice do not send it.
      case 'quality': suggestsQuality = notice.on === true; applyQuality(); break;
      case 'slow': $('slow').hidden = !notice.on; break;
      case 'viewers':
        $('count').hidden = false;
        $('viewers').textContent = notice.n;
        $('count').title = notice.n === 1 ? 'You are the only one watching' : `${notice.n} people are watching`;
        break;
    }
  };

  $('form').addEventListener('submit', event => { event.preventDefault(); begin(); });
  $('action').addEventListener('click', begin);
  $('unmute').addEventListener('click', toggleSound);
  $('mute').addEventListener('click', toggleSound);
  $('full').addEventListener('click', toggleFullScreen);
  for (const [button, isQuality] of [['realtime', false], ['quality', true]]) {
    $(button).addEventListener('click', () => { session.wantsQuality = isQuality; applyQuality(); });
  }
  $('info').addEventListener('click', () => {
    $('details').hidden = !$('details').hidden;
    $('info').setAttribute('aria-expanded', !$('details').hidden);
  });
  $('rename').addEventListener('change', () => {
    $('name').value = $('rename').value;
    session.rename($('name').value.trim());
  });
  for (const type of ['pointermove', 'pointerdown', 'keydown']) $('player').addEventListener(type, wake);
  setInterval(measure, 1000);

  // Who has watched here before does not have to click again.
  if (session.saved.watched) begin(); else { show('ready'); if (matchMedia('(pointer: fine)').matches) $('name').focus(); }
}

async function isSupported() {
  if (!window.RTCPeerConnection || !window.crypto?.subtle || !window.WebSocket) return false;
  const codecs = RTCRtpReceiver.getCapabilities?.('video')?.codecs;
  if (codecs && !codecs.some(codec => codec.mimeType.toLowerCase() === 'video/h264')) return false;
  try {
    await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, false, ['deriveBits']);
    return true;
  } catch { return false; }
}

// Another link pasted over this one, or the page brought back by the Back button.
addEventListener('hashchange', () => location.reload());
addEventListener('pageshow', event => { if (event.persisted) location.reload(); });
$('action').addEventListener('click', () => { if (document.body.dataset.state === 'outdated') location.reload(); });

main();
