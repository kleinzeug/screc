// Nostr events (NIP-01), only as far as screc needs them: see screc/Live/NostrEvent.swift.
import { schnorr } from './vendor/noble-secp256k1.js';
import { fromHex, toHex } from './hpke.js';

const encoder = new TextEncoder();
export const kind = 24817;

// A throwaway signing key. Relays require signatures; this one identifies nobody.
export function createKey() {
  const { secretKey, publicKey } = schnorr.keygen();
  return { secretKey, publicKey: toHex(publicKey) };
}

const hash = async (pubkey, createdAt, topic, content) => new Uint8Array(await crypto.subtle.digest(
  'SHA-256', encoder.encode(JSON.stringify([0, pubkey, createdAt, kind, [['x', topic]], content]))));

// `seconds` is Unix time.
export async function createEvent(topic, content, key, seconds = Math.floor(Date.now() / 1000)) {
  const id = await hash(key.publicKey, seconds, topic, content);
  return {
    id: toHex(id), pubkey: key.publicKey, created_at: seconds, kind, tags: [['x', topic]], content,
    sig: toHex(await schnorr.signAsync(id, key.secretKey)),
  };
}

// Whether the event is one of ours and its id is the hash of its contents. Duplicates are
// dropped by id, so a relay must not be able to spoil the copy another one delivers. The
// signature needs no check: the sealed message inside proves who sent it.
export async function isGenuine(event) {
  const topic = event?.tags?.[0]?.[1];
  return event?.kind === kind && event.tags.length === 1 && event.tags[0].length === 2
    && event.tags[0][0] === 'x' && Number.isInteger(event.created_at)
    && [event.pubkey, topic, event.content].every(text => typeof text === 'string' && /^[\w-]*$/.test(text))
    && event.id === toHex(await hash(event.pubkey, event.created_at, topic, event.content));
}

// For tests; see above.
export const verifySignature = event =>
  schnorr.verifyAsync(fromHex(event.sig), fromHex(event.id), fromHex(event.pubkey));
