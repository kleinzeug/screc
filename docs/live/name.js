// screc.app/live/<name>: finds the permanent link a name leads to. The Mac's side is
// screc/Live/LiveName.swift.
//
// Relays keep claims, and anybody can make one. So a browser remembers whose claim it
// followed the first time, and does not follow another one later without asking.
import { concat, toHex } from './hpke.js';
import { fromBase64URL, parseLink, toBase64URL } from './link.js';
import { verifySignature } from './nostr.js';
import { relaysFor } from './relays.js';
import { Identities } from './session.js';

export const kind = 30078;
const encoder = new TextEncoder();
const reserved = ['about', 'admin', 'api', 'app', 'assets', 'help', 'index', 'live', 'login',
  'privacy', 'screc', 'settings', 'support', 'vendor', 'www'];
const patience = 5000;          // for relays that do not answer
const grace = 700;              // for the others, once the one looked for is there

// Null if it cannot be one.
export function cleaned(text) {
  const name = text.trim().toLowerCase();
  return /^[a-z0-9-]{3,30}$/.test(name) && !/^-|-$/.test(name) && !reserved.includes(name) ? name : null;
}

export async function secretsOf(name) {
  const { subtle } = crypto, salt = encoder.encode('screc-live-name-v1');
  const password = await subtle.importKey('raw', encoder.encode(name), 'PBKDF2', false, ['deriveBits']);
  const bytes = await subtle.deriveBits({ name: 'PBKDF2', hash: 'SHA-256', salt, iterations: 200_000 }, password, 256);
  const input = await subtle.importKey('raw', bytes, 'HKDF', false, ['deriveBits']);
  const part = label => subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info: encoder.encode(label) }, input, 256);
  return {
    topic: toHex(new Uint8Array(await part('topic'))),
    key: await subtle.importKey('raw', await part('key'), 'AES-GCM', false, ['encrypt', 'decrypt']),
  };
}

// Whether its own key made it, for this name.
export async function isGenuine(event, { topic }) {
  if (event?.kind !== kind || !Number.isInteger(event.created_at) || JSON.stringify(event.tags) !== `[["d","${topic}"]]`
    || !/^[\w-]{0,999}$/.test(event.content) || !/^[0-9a-f]{64}$/.test(event.pubkey) || !/^[0-9a-f]{128}$/.test(event.sig)) return false;
  const hash = await crypto.subtle.digest('SHA-256', encoder.encode(
    JSON.stringify([0, event.pubkey, event.created_at, kind, event.tags, event.content])));
  return event.id === toHex(new Uint8Array(hash)) && verifySignature(event).catch(() => false);
}

// { owner, fragment, since }, or null if the name was given up or it makes no sense.
export async function openClaim(event, { topic, key }) {
  try {
    const box = fromBase64URL(event.content);
    const bytes = new Uint8Array(await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: box.slice(0, 12), additionalData: encoder.encode(topic + event.pubkey) }, key, box.slice(12)));
    const fragment = toBase64URL(bytes.slice(0, -4));
    if (parseLink(fragment).kind !== 'permanent') return null;
    return { owner: event.pubkey, fragment, since: new DataView(bytes.buffer).getUint32(bytes.length - 4) };
  } catch { return null; }
}

// Of every key only its latest word counts, whichever relay has it.
export async function claimsIn(events, secrets) {
  const latest = new Map();
  for (const event of events) {
    if (event.created_at >= (latest.get(event.pubkey)?.created_at ?? -Infinity)) latest.set(event.pubkey, event);
  }
  const claims = await Promise.all([...latest.values()].map(event => openClaim(event, secrets)));
  return claims.filter(Boolean).sort((a, b) => a.since - b.since || (a.owner < b.owner ? -1 : 1));
}

// Asks all relays once. `isEnough` can end it early.
async function ask(secrets, isEnough) {
  const events = new Map(), sockets = [];
  let answers = 0;
  await Promise.race([
    new Promise(resolve => setTimeout(resolve, patience)),
    new Promise(resolve => {
      const urls = relaysFor(0);
      let left = urls.length;
      const over = () => { if (!--left) resolve(); };
      for (const url of urls) {
        const socket = new WebSocket(url);
        let isOver = false;
        const end = () => { if (!isOver) { isOver = true; over(); } };
        sockets.push(socket);
        socket.onopen = () => socket.send(JSON.stringify(['REQ', 'n', { kinds: [kind], '#d': [secrets.topic], limit: 50 }]));
        socket.onclose = end;
        socket.onmessage = async ({ data }) => {
          let type, event;
          try { [type, , event] = JSON.parse(data); } catch { return; }
          if (type === 'EOSE') { answers++; end(); }
          if (type !== 'EVENT' || events.size > 200 || events.has(event?.id) || !await isGenuine(event, secrets)) return;
          events.set(event.id, event);
          if (await isEnough([...events.values()])) setTimeout(resolve, grace);
        };
      }
    }),
  ]);
  sockets.forEach(socket => { socket.onclose = null; socket.close(); });
  return { claims: await claimsIn([...events.values()], secrets), answers };
}

// { state: 'found', fragment }, or 'unnamed' (nobody has the name), 'unreachable', 'changed'
// (somebody else has it now).
export async function resolve(name) {
  const secrets = await secretsOf(name), id = `name ${name}`;
  const known = (await Identities.load(id)).owner;
  const { claims, answers } = await ask(secrets, async events => !!known
    && (await claimsIn(events, secrets)).some(claim => claim.owner === known));
  const claim = known ? claims.find(claim => claim.owner === known) : claims[0];
  if (claim) {
    if (!known) await Identities.save(id, { owner: claim.owner });
    return { state: 'found', fragment: claim.fragment };
  }
  if (claims.length) return { state: 'changed' };
  return { state: answers ? 'unnamed' : 'unreachable' };
}

// The visitor wants whoever has the name now.
export const forget = name => Identities.remove(`name ${name}`);

// For tests, and what the Mac does.
export async function sealClaim(fragment, since, owner, { topic, key }) {
  const iv = crypto.getRandomValues(new Uint8Array(12)), when = new Uint8Array(4);
  new DataView(when.buffer).setUint32(0, since);
  const box = await crypto.subtle.encrypt({ name: 'AES-GCM', iv, additionalData: encoder.encode(topic + owner) }, key,
    concat(fromBase64URL(fragment), when));
  return toBase64URL(concat(iv, new Uint8Array(box)));
}
