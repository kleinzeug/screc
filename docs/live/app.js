// The page: from the red dot to somebody's screen, and what it says on the way.
import { comeBack, isAvailable, logIn } from './discord.js';
import { parseLink } from './link.js';
import * as names from './name.js';
import { Player } from './player.js';
import { Scene } from './scene.js';
import { Session } from './session.js';

const $ = id => document.getElementById(id);
const root = document.documentElement;
const sleep = time => new Promise(resolve => setTimeout(resolve, time));
const isCalm = () => matchMedia('(prefers-reduced-motion: reduce)').matches;
const firstStillTime = 2500;    // after that the box comes without

let link, session, player, scene;
let login = null;               // the way back from Discord, once
let hasTriedLogin = false;      // going there by itself happens once per visit
let turn = 0;                   // of the state, for what happens later

// Without a picture. `busy`: it goes on by itself.
const screens = {
  connecting: { title: 'connecting…', busy: true },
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
  removed: { title: 'You were disconnected', text: 'The person recording has ended your access.' },
  denied: { title: 'Not let in', text: 'The person recording did not allow you to watch.' },
  replaced: { title: 'Playing somewhere else', text: 'You opened this link again in another tab or window.', action: 'Watch here' },
  blocked: {
    title: 'No direct connection',
    text: 'Your network and theirs do not let the video through. Try another network, such as your phone’s hotspot. Or ask them to add a TURN server in screc’s settings.',
    action: 'Try again',
  },
  unsupported: { title: 'Not in this browser', text: 'It lacks something that live video needs. A current Safari, Chrome, Edge or Firefox has it.' },
  invalid: { title: 'This link is incomplete', text: 'Copy all of it, including the long part after the # sign, or ask for it again.' },
  unnamed: { title: 'Nobody broadcasts under this name', text: 'Check the spelling, or ask them for their link. If they have just chosen it, leave this page open: it keeps looking.', busy: true },
  changed: {
    title: 'This name leads somewhere else now',
    text: 'The last time you were here it belonged to another screc. Somebody else may have taken it, or they have a new Mac. Ask them before you go on.',
    action: 'Go on anyway',
  },
  outdated: { title: 'This link is newer than this page', text: 'Reload the page. If that does not help, try again in a few minutes.', action: 'Reload' },
  framed: { title: 'Open this on its own', text: 'For your safety, live recordings do not play inside other websites.' },
};

// MARK: .rec

function show(state) {
  document.body.dataset.state = state;
  const mine = ++turn;
  const isWatching = (state === 'live' || state === 'reconnecting') && root.classList.contains('sharp');
  if (isWatching) { player.showState(); return; }
  if (state === 'live') { awaitPicture(); return; }  // see `appear`

  if (root.classList.contains('sharp')) darken();
  const isAtDoor = state === 'door' || state === 'waiting';
  if (state === 'door') atDoor(mine);
  else if (state === 'waiting') showWaiting();
  else {
    const screen = screens[state] ?? screens.connecting;
    const text = (typeof screen.text === 'function' ? screen.text() : screen.text) ?? '';
    $('title').textContent = screen.title;
    $('text').textContent = text;
    $('hero').classList.toggle('busy', !!screen.busy);
    $('hero').classList.toggle('brief', screen === screens.connecting);
    $('action').hidden = !screen.action;
    $('action').textContent = screen.action ?? '';
    say(`${screen.title}. ${text}`);
    if (screen.action && document.activeElement === document.body) $('action').focus({ preventScroll: true });
  }
  // On the way in the box stays: that takes a moment only.
  if (isAtDoor || (state === 'connecting' && root.classList.contains('carded'))) return;
  root.classList.remove('carded');
  root.classList.remove('opened', 'opening');
  scene.close();
}

// Connected, but there is no picture yet, or none for now.
function awaitPicture() {
  if (session.state !== 'live' || root.classList.contains('sharp')) return;
  const isPaused = player.isHostPaused;
  if (isPaused) {
    root.classList.remove('carded', 'opened', 'opening');
    scene.close();
  }
  const screen = isPaused ? { title: 'Paused', text: 'You are connected. It goes on when they do.' } : screens.connecting;
  $('title').textContent = screen.title;
  $('text').textContent = screen.text ?? '';
  $('hero').classList.add('busy');
  $('hero').classList.toggle('brief', !isPaused);
  $('action').hidden = true;
  say(isPaused ? 'Paused by the person broadcasting.' : 'Let in. The picture is about to come.');
}

const say = text => { $('status').textContent = text; };

// Back from somebody's screen into the dark.
function darken() {
  root.classList.remove('sharp');
  scene.start();
  player.watch(false);
  if (document.fullscreenElement) document.exitFullscreen();
}

// The dot opens onto the stills as soon as there is one.
async function openUp(isHole = false) {
  if (scene.isOpen) return;
  root.classList.add('opening');
  const opened = scene.open(isHole);
  root.classList.add('opened');
  await opened;
}

let stillCame = () => {};
async function atDoor(mine) {
  // Who is logged in does not have to be asked anything.
  if (login?.discord) {
    session.ask({ discord: login.discord });
    login = null;
    return;
  }
  if (!login && !hasTriedLogin && session.saved.isVerified && isAvailable()) {
    hasTriedLogin = true;
    logIn(session, true);
    return;
  }
  // The Mac sends a picture that has not changed only once.
  if (session.sendsStills && scene.picture) openUp();
  if (session.sendsStills && !scene.picture && !root.classList.contains('carded')) {
    await Promise.race([new Promise(resolve => { stillCame = resolve; }), sleep(firstStillTime)]);
  }
  if (mine !== turn) return;
  if (scene.isOpen && !isCalm() && !root.classList.contains('carded')) await sleep(750);
  if (mine !== turn) return;
  const isWrong = !!login;
  login = null;
  fillCard(isWrong
    ? { title: 'That did not work', text: 'Discord has not confirmed who you are. Try again, or enter your name.', isWrong }
    : { title: 'Who is watching?', text: 'They see your name and decide.' });
  $('form').hidden = false;
  setBusy(false);
  $('code').hidden = true;
  $('discord').hidden = $('or').hidden = !isAvailable();
  if (matchMedia('(pointer: fine)').matches) $('name').focus({ preventScroll: true });
}

function setBusy(isBusy) {
  const button = $('form').querySelector('button');
  button.disabled = isBusy;
  button.textContent = isBusy ? 'Asking…' : 'Ask to watch';
}

function showWaiting() {
  if (scene.picture) openUp();  // it may have come before
  fillCard({
    title: 'Waiting to be let in',
    text: session.isVerified ? `They see that you are ${session.name}. It starts as soon as they allow it.`
      : 'It starts as soon as they allow it.',
  });
  $('form').hidden = true;
  $('code').hidden = session.isVerified;
}

function fillCard({ title, text, isWrong = false }) {
  $('card-title').textContent = title;
  $('card-text').textContent = text;
  $('card').classList.toggle('wrong', isWrong);
  root.classList.add('carded');
  say(`${title}. ${text}`);
}

// The first sharp picture is there: whatever is in front of it melts away.
async function appear() {
  if (session.state !== 'live' || root.classList.contains('sharp')) return;
  const dot = $(root.classList.contains('carded') ? 'card' : 'hero').querySelector('.dot').getBoundingClientRect();
  const hadStills = scene.isOpen;
  root.classList.add('sharp');
  if (!isCalm()) {
    if (!hadStills) {
      // Nothing was shown before, so the dot opens right onto it.
      root.classList.remove('sharp');
      root.classList.add('through');
      await openUp(true);
      root.classList.add('sharp');
      root.classList.remove('through');
    } else {
      $('screen').animate([{ filter: 'blur(26px)', transform: 'scale(1.03)' }, { filter: 'blur(0)', transform: 'none' }],
        { duration: 1000, easing: 'cubic-bezier(.3, 0, .3, 1)' });
    }
  }
  if (session.state !== 'live') { show(session.state); return; }
  document.title = '● Live — screc';
  player.watch(true);
  player.showState();
  say('Live.');
  document.activeElement?.blur();
  if (hadStills) fly(dot);
  setTimeout(() => {
    if (!root.classList.contains('sharp')) return;
    root.classList.remove('carded', 'opening', 'opened');
    scene.stop();
    scene.close();
  }, 1000);
}

// The dot goes on as the light in the LIVE badge.
function fly(from) {
  if (isCalm()) return;
  const target = $('badge').querySelector('.dot'), to = target.getBoundingClientRect(), spark = $('spark');
  const at = box => `translate(${box.x + box.width / 2 - 5}px, ${box.y + box.height / 2 - 5}px) scale(${box.width / 10})`;
  spark.hidden = false;
  target.style.visibility = 'hidden';
  spark.animate([{ transform: at(from) }, { transform: at(to) }], { duration: 850, easing: 'cubic-bezier(.6, 0, .2, 1)' })
    .finished.catch(() => {}).then(() => { spark.hidden = true; target.style.visibility = ''; });
}

// MARK: Who

function showName() {
  const name = session.name || 'You';
  $('who-name').textContent = name;
  $('who').setAttribute('aria-label', session.name ? `${name}, your name and connection` : 'Your name and connection');
  $('letter').textContent = [...name][0].toUpperCase();
  $('verified').toggleAttribute('hidden', !session.isVerified);
  $('rename-row').hidden = session.isVerified;
  $('rename').value = session.name;
  $('log-out').textContent = session.isVerified ? 'Log out' : 'Forget me on this device';
}

async function logOut() {
  await session.logOut();
  location.reload();
}

// MARK: Start

async function main() {
  scene = new Scene($('scene'), $('plain'), $('logo').querySelector('.dot'),
    size => player?.placeOf(size) ?? { x: 0, y: 0, width: root.clientWidth, height: innerHeight });
  scene.start();
  // A page around this one could show its own words next to it, or have clicks land here.
  if (window.top !== window) { show('framed'); return; }
  login = await comeBack();
  hasTriedLogin = !!login;
  const name = nameInAddress();
  try {
    link = parseLink(name ? await linkOf(name) : location.hash.slice(1));
  } catch (error) {
    show(error.reason === 'unknown version' ? 'outdated' : 'invalid');
    return;
  }
  if (!await isSupported()) { show('unsupported'); return; }

  session = await Session.create(link);
  session.name = session.saved.name;
  session.isVerified = session.saved.isVerified === true;
  player = new Player(session);
  $('code-tiles').replaceChildren(...[...session.code].map(letter => {
    const tile = document.createElement('span');
    tile.textContent = letter;
    return tile;
  }));
  $('code-tiles').setAttribute('aria-label', [...session.code].join(' '));
  $('d-code').textContent = session.code.replace(/(.{4})/, '$1 ');
  $('name').value = session.isVerified ? '' : session.name;
  showName();

  session.onState = state => {
    if (state !== 'live' && state !== 'reconnecting') {
      player.stop();
      document.title = 'Watch live — screc';
    }
    if (state === 'live' || state === 'waiting') showName();
    if (state === 'waiting' && session.isVerified) hasTriedLogin = false;  // it works
    if (state === 'ended') scene.picture = null;
    show(state);
    if (name && state === 'offline') lookAgain(name);
  };
  session.onStill = picture => {
    scene.show(picture);
    stillCame();
    if (session.state === 'door' || session.state === 'waiting') openUp();
  };
  session.onLoginFailed = () => { login = {}; if (session.state === 'door') atDoor(turn); };
  session.onTrack = event => player.take(event);
  session.onNotice = notice => {
    switch (notice.t) {
      case 'paused': player.isHostPaused = true; player.showState(); awaitPicture(); say('Paused by the person broadcasting.'); break;
      case 'resumed': player.isHostPaused = false; player.showState(); awaitPicture(); break;
      case 'slow': player.isSlow = notice.on === true; player.showState(); break;
      case 'viewers':
        $('count').hidden = false;
        $('viewers').textContent = notice.n;
        $('count').title = notice.n === 1 ? 'You are the only one watching' : `${notice.n} people are watching`;
        break;
    }
  };
  player.onPicture = appear;

  $('form').addEventListener('submit', event => {
    event.preventDefault();
    setBusy(true);
    session.ask({ name: $('name').value.trim() });
  });
  $('discord').addEventListener('click', () => logIn(session));
  $('action').addEventListener('click', () => { if (session) session.start(); });
  $('rename').addEventListener('change', () => {
    session.rename($('rename').value.trim());
    $('name').value = session.name;
    showName();
  });
  $('log-out').addEventListener('click', logOut);
  session.start();
}

// screc.app/live/<name> arrives here as #@<name>, see 404.html, and becomes that again.
function nameInAddress() {
  if (!location.hash.startsWith('#@')) return null;
  const name = names.cleaned(location.hash.slice(2));
  if (name) history.replaceState(null, '', new URL(name, import.meta.url).pathname);
  return name;
}

const nameTime = 60_000;
let fragment = '';
async function linkOf(name) {
  if (!window.crypto?.subtle || !window.WebSocket) return '';  // `isSupported` says so
  show('connecting');
  for (;;) {
    const found = await names.resolve(name);
    if (found.state === 'found') return fragment = found.fragment;
    show(found.state);
    if (found.state === 'changed') {
      await new Promise(resolve => $('action').addEventListener('click', resolve, { once: true }));
      await names.forget(name);
      show('connecting');
    } else {
      await sleep(nameTime * (0.5 + Math.random() / 2));
    }
  }
}

// They may have a new link by now. It is under the same name.
let isLooking = false;
async function lookAgain(name) {
  if (isLooking) return;
  isLooking = true;
  while (session.state === 'offline') {
    await sleep(nameTime);
    if (session.state !== 'offline') break;
    const found = await names.resolve(name);
    if (found.state === 'changed' || (found.state === 'found' && found.fragment !== fragment)) location.reload();
  }
  isLooking = false;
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
