// The visitor's side of the protocol, reduced to what the tests need. The real page is
// docs/live; this one shares its modules for links, encryption and events.
import { createIdentity, deriveSecrets, openEnvelope, parseLink, sealEnvelope } from '/live/link.js';
import { exportPublic } from '/live/hpke.js';
import { createEvent, createKey, isGenuine, kind } from '/live/nostr.js';
import { relaysFor } from '/live/relays.js';
import { observe } from './probe.js';

const options = new URLSearchParams(location.search);
const video = document.getElementById('video');
const token = () => btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(16))))
  .replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

const viewer = window.viewer = {
  started: performance.now(), states: [], notices: [], frames: [], beeps: [], offers: 0, code: '',
  stills: [], doors: [], state: '', pc: null, firstPicture: null,
};
observe(viewer, video);
const setState = state => { viewer.state = state; viewer.states.push(state); };

// One identity per link, kept across reloads. The private key cannot be read, only used.
async function identity(name) {
  const request = indexedDB.open('screc-e2e', 1);
  request.onupgradeneeded = () => request.result.createObjectStore('keys');
  const done = request => new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
  const database = await done(request);
  const stored = await done(database.transaction('keys').objectStore('keys').get(name));
  if (stored) return stored;
  const created = await createIdentity();
  await done(database.transaction('keys', 'readwrite').objectStore('keys').put(created, name));
  return created;
}

async function main() {
  const link = parseLink(location.hash.slice(1));
  const secrets = await deriveSecrets(link.secret);
  const me = await identity(options.get('as') ?? location.hash);
  const myKey = await exportPublic(me.publicKey);
  const down = await secrets.down(myKey);
  viewer.code = await secrets.code(myKey);
  const session = token();
  const seen = new Set(), sockets = [];

  const send = async message => {
    const wire = await sealEnvelope(JSON.stringify(message), me, link.host, secrets.up, secrets);
    for (const socket of sockets) if (socket.readyState === WebSocket.OPEN) await socket.publish(wire);
  };
  let proof = null;
  const hello = () => viewer.pc?.connectionState === 'connected' ? null
    : send({ t: 'hello', sid: session, v: 1, ...(proof && { hn: proof }) });
  // `discord` is a code, as Discord's login page would have given it to us.
  const ask = () => send({ t: 'ask', sid: session, hn: proof, ...(options.has('discord')
    ? { discord: { code: viewer.login ?? options.get('discord'), salt: 'salt' } } : { name: options.get('name') ?? 'Test' }) });
  viewer.ask = ask;
  viewer.hello = hello;
  viewer.say = message => viewer.channel.send(JSON.stringify(message));

  let greeting = null;
  // Once, as soon as a relay is there, giving the others a moment.
  const greet = () => greeting ??= sleep(150).then(hello);

  for (const url of relaysFor(link.relays)) {
    const socket = new WebSocket(url), key = createKey();
    socket.publish = async wire => socket.send(JSON.stringify(['EVENT', await createEvent(secrets.up, wire, key)]));
    socket.onopen = () => {
      socket.send(JSON.stringify(['REQ', 's', { kinds: [kind], '#x': [down, secrets.all], limit: 0 }]));
      greet();
    };
    socket.onmessage = async ({ data }) => {
      const [type, , event] = JSON.parse(data);
      if (type !== 'EVENT' || !await isGenuine(event) || seen.has(event.content)) return;
      seen.add(event.content);
      if (event.tags[0][1] === secrets.all) { hello(); return; }
      let message;
      try { message = JSON.parse(await openEnvelope(event.content, me, link.host, down, secrets)); } catch { return; }
      if (message.sid !== session) return;
      if (message.t !== 'offer') {
        proof = message.hn ?? proof;
        // The Mac wants to know that this is no replay.
        if (message.t === 'prove') { hello(); return; }
        if (message.t === 'still') { viewer.stills.push({ ...message, at: performance.now() }); return; }
        if (message.t === 'wait') viewer.verified = message.name ?? null;
        setState(message.t);
        if (message.t === 'door') { viewer.doors.push(message); if (!options.has('knock')) ask(); }
        // At most one hello per 3 s; reloading quickly gets there.
        if (message.t === 'slowdown') setTimeout(hello, 3200);
        return;
      }
      viewer.offers++;
      if (!viewer.pc) await answer(message, reply => send({ t: 'answer', sid: session, hn: message.hn, sdp: reply }));
    };
    sockets.push(socket);
  }
}

async function answer({ sdp, ice }, reply) {
  setState('connecting');
  const pc = viewer.pc = new RTCPeerConnection({ iceServers: ice ?? [] });
  pc.onconnectionstatechange = () => setState(pc.connectionState);
  pc.ontrack = ({ streams, track, receiver }) => {
    receiver.jitterBufferTarget = 0;  // Realtime
    video.srcObject = streams[0];
    if (track.kind === 'video') viewer.watch();
    video.play().catch(error => viewer.notices.push({ t: 'cannot play', error: String(error) }));
  };
  pc.ondatachannel = ({ channel }) => {
    viewer.channel = channel;
    channel.onmessage = ({ data }) => viewer.notices.push({ ...JSON.parse(data), at: performance.now() });
    const report = setInterval(() => {
      if (channel.readyState !== 'open') return clearInterval(report);
      channel.send(JSON.stringify({ t: 'stats', congested: false }));
    }, 1000);
    addEventListener('pagehide', () => channel.readyState === 'open' && channel.send('{"t":"bye"}'));
  };
  await pc.setRemoteDescription({ type: 'offer', sdp });
  await pc.setLocalDescription(await pc.createAnswer());
  await Promise.race([sleep(2000), new Promise(resolve => {
    const check = () => pc.iceGatheringState === 'complete' && resolve();
    pc.onicegatheringstatechange = check;
    check();
  })]);
  let description = pc.localDescription.sdp;
  if (options.has('forge')) {
    // As a relay in the middle would have to: a certificate that is not ours.
    description = description.replace(/(a=fingerprint:sha-256 )(..)/g,
      (_, head, byte) => head + (byte === '00' ? '11' : '00'));
  }
  // Encrypted, but without the data channel: the Mac's messages for it go nowhere.
  if (options.has('nochannel')) description = description.replace(/a=sctp-port:\d+/, 'a=sctp-port:5999');
  await reply(description);
}

main().catch(error => setState(`failed: ${error}`));
