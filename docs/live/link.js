// The link and the messages: the visitor's side of screc/Live/LiveLink.swift and
// screc/Live/LiveCrypto.swift.
import { concat, curve, decompress, exportPublic, open, seal, toHex } from './hpke.js';

const subtle = crypto.subtle;
const encoder = new TextEncoder();
const context = encoder.encode('screc-live-v1');
const keyLength = 65;
const blockLength = 512;
export const maxWireLength = 32 * 1024;

export class LinkError extends Error {
  // reason: 'malformed', or 'unknown version' when the link is newer than this page
  constructor(reason) {
    super(reason);
    this.reason = reason;
  }
}

export function toBase64URL(bytes) {
  let text = '';
  for (const byte of bytes) text += String.fromCharCode(byte);
  return btoa(text).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
}

// Strict, so that every value has exactly one spelling.
export function fromBase64URL(text) {
  const bytes = Uint8Array.from(atob(text.replaceAll('-', '+').replaceAll('_', '/')),
    character => character.charCodeAt(0));
  if (toBase64URL(bytes) !== text) throw new Error('not base64url');
  return bytes;
}

// 52 bytes: version and kind, relay numbers, secret, the Mac's compressed public key.
export function parseLink(fragment) {
  let bytes;
  try { bytes = fromBase64URL(fragment); } catch { throw new LinkError('malformed'); }
  if (!bytes.length) throw new LinkError('malformed');
  if (bytes[0] >> 4 !== 1) throw new LinkError('unknown version');
  const kind = ['permanent', 'recording'][bytes[0] & 15];
  if (bytes.length !== 52 || !kind) throw new LinkError('malformed');
  let host;
  try { host = decompress(bytes.slice(19)); } catch { throw new LinkError('malformed'); }
  return { kind, relays: bytes[1] << 8 | bytes[2], secret: bytes.slice(3, 19), host };
}

// The visitor's identity for one link. The private key cannot be exported.
export const createIdentity = () => subtle.generateKey(curve, false, ['deriveBits']);

// JSON filled up with spaces, so that its length says little about its contents.
export function pad(json) {
  const bytes = encoder.encode(json);
  const padded = new Uint8Array(Math.max(1, Math.ceil(bytes.length / blockLength)) * blockLength).fill(32);
  padded.set(bytes);
  return padded;
}

// What both ends derive from the link's secret.
export async function deriveSecrets(secret) {
  const input = await subtle.importKey('raw', secret, 'HKDF', false, ['deriveBits']);
  const derive = async (label, extra = new Uint8Array()) => new Uint8Array(await subtle.deriveBits(
    { name: 'HKDF', hash: 'SHA-256', salt: context, info: concat(encoder.encode(label), extra) }, input, 256));
  const envelopeKey = await subtle.importKey('raw', await derive('env'), 'AES-GCM', false, ['encrypt', 'decrypt']);
  return {
    up: toHex(await derive('up')),
    all: toHex(await derive('all')),
    down: async visitor => toHex(await derive('down', visitor)),
    // Shown on both ends, so that a name can be checked over the phone.
    code: async visitor => Array.from((await derive('code', visitor)).slice(0, 8),
      byte => '23456789ABCDEFGHJKLMNPQRSTUVWXYZ'[byte & 31]).join(''),
    // The outer layer: hides who is talking from the relays.
    async seal(content, topic) {
      const iv = crypto.getRandomValues(new Uint8Array(12));
      const box = await subtle.encrypt(
        { name: 'AES-GCM', iv, additionalData: encoder.encode(topic) }, envelopeKey, content);
      const wire = toBase64URL(concat(iv, new Uint8Array(box)));
      if (wire.length > maxWireLength) throw new Error('message too long');
      return wire;
    },
    async open(wire, topic) {
      if (wire.length > maxWireLength) throw new Error('message too long');
      const bytes = fromBase64URL(wire);
      return new Uint8Array(await subtle.decrypt(
        { name: 'AES-GCM', iv: bytes.slice(0, 12), additionalData: encoder.encode(topic) },
        envelopeKey, bytes.slice(12)));
    },
  };
}

// Content is: sender's public key (65), HPKE enc (65), ciphertext.
export async function sealEnvelope(json, sender, recipient, topic, secrets) {
  const { enc, ciphertext } = await seal(sender, recipient, context, encoder.encode(topic), pad(json));
  return secrets.seal(concat(await exportPublic(sender.publicKey), enc, ciphertext), topic);
}

// Throws unless `sender` (65 bytes) made the message for `recipient`.
export async function openEnvelope(wire, recipient, sender, topic, secrets) {
  const content = await secrets.open(wire, topic);
  if (content.length <= 2 * keyLength) throw new Error('message too short');
  if (toHex(content.slice(0, keyLength)) !== toHex(sender)) throw new Error('wrong sender');
  const message = await open(recipient, sender, content.slice(keyLength, 2 * keyLength),
    context, encoder.encode(topic), content.slice(2 * keyLength));
  return new TextDecoder().decode(message);
}
