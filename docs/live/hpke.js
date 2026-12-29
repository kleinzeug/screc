// HPKE (RFC 9180) in auth mode, one message per context, assembled from what
// WebCrypto offers: DHKEM(P-256, HKDF-SHA256), HKDF-SHA256, AES-256-GCM.
// Checked against the RFC's official test vectors by tools/live-e2e/vectors.mjs.

const subtle = crypto.subtle;
const encoder = new TextEncoder();
const empty = new Uint8Array();

export const curve = { name: 'ECDH', namedCurve: 'P-256' };

export function concat(...parts) {
  const result = new Uint8Array(parts.reduce((length, part) => length + part.length, 0));
  let offset = 0;
  for (const part of parts) {
    result.set(part, offset);
    offset += part.length;
  }
  return result;
}

const uint16 = n => new Uint8Array([n >> 8, n & 255]);
const version = encoder.encode('HPKE-v1');
const kemSuite = concat(encoder.encode('KEM'), uint16(0x0010));
const hpkeSuite = concat(encoder.encode('HPKE'), uint16(0x0010), uint16(0x0001), uint16(0x0002));
const modeAuth = new Uint8Array([2]);

// Rejects bytes that are not a point on the curve.
export const importPublic = bytes => subtle.importKey('raw', bytes, curve, true, []);
export const exportPublic = async key => new Uint8Array(await subtle.exportKey('raw', key));

const diffieHellman = async (privateKey, publicKey) =>
  new Uint8Array(await subtle.deriveBits({ name: 'ECDH', public: publicKey }, privateKey, 256));

async function hmac(key, data) {
  // WebCrypto refuses empty keys. HMAC pads keys with zeros, so 32 of them are the same.
  const imported = await subtle.importKey('raw', key.length ? key : new Uint8Array(32),
    { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return new Uint8Array(await subtle.sign('HMAC', imported, data));
}

const labeledExtract = (suite, salt, label, input) =>
  hmac(salt, concat(version, suite, encoder.encode(label), input));

// At most 32 bytes, so one round of HKDF-Expand is always enough.
async function labeledExpand(suite, key, label, info, length) {
  const block = await hmac(key,
    concat(uint16(length), version, suite, encoder.encode(label), info, new Uint8Array([1])));
  return block.slice(0, length);
}

async function sharedSecret(dh1, dh2, context) {
  const key = await labeledExtract(kemSuite, empty, 'eae_prk', concat(dh1, dh2));
  return labeledExpand(kemSuite, key, 'shared_secret', context, 32);
}

async function schedule(secret, info) {
  const pskHash = await labeledExtract(hpkeSuite, empty, 'psk_id_hash', empty);
  const infoHash = await labeledExtract(hpkeSuite, empty, 'info_hash', info);
  const context = concat(modeAuth, pskHash, infoHash);
  const root = await labeledExtract(hpkeSuite, secret, 'secret', empty);
  const key = await labeledExpand(hpkeSuite, root, 'key', context, 32);
  const iv = await labeledExpand(hpkeSuite, root, 'base_nonce', context, 12);
  return { iv, key: await subtle.importKey('raw', key, 'AES-GCM', false, ['encrypt', 'decrypt']) };
}

// `sender` is a CryptoKeyPair, `recipient` 65 bytes. `ephemeral` is for test vectors only.
export async function seal(sender, recipient, info, aad, plaintext, ephemeral) {
  const pair = ephemeral ?? await subtle.generateKey(curve, false, ['deriveBits']);
  const recipientKey = await importPublic(recipient);
  const enc = await exportPublic(pair.publicKey);
  const secret = await sharedSecret(
    await diffieHellman(pair.privateKey, recipientKey),
    await diffieHellman(sender.privateKey, recipientKey),
    concat(enc, recipient, await exportPublic(sender.publicKey)));
  const { key, iv } = await schedule(secret, info);
  const ciphertext = await subtle.encrypt({ name: 'AES-GCM', iv, additionalData: aad }, key, plaintext);
  return { enc, ciphertext: new Uint8Array(ciphertext) };
}

// `recipient` is a CryptoKeyPair, `sender` and `enc` are 65 bytes. Throws unless the
// message was made by `sender` for `recipient`.
export async function open(recipient, sender, enc, info, aad, ciphertext) {
  const secret = await sharedSecret(
    await diffieHellman(recipient.privateKey, await importPublic(enc)),
    await diffieHellman(recipient.privateKey, await importPublic(sender)),
    concat(enc, await exportPublic(recipient.publicKey), sender));
  const { key, iv } = await schedule(secret, info);
  return new Uint8Array(
    await subtle.decrypt({ name: 'AES-GCM', iv, additionalData: aad }, key, ciphertext));
}

// P-256 point from 33 to 65 bytes; not every browser imports the short form.
// Throws if there is no such point. Works on public values only, so timing does not matter.
export function decompress(bytes) {
  const p = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffffn;
  const b = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604bn;
  if (bytes.length !== 33 || (bytes[0] !== 2 && bytes[0] !== 3)) throw new Error('not a compressed point');
  const x = BigInt('0x' + toHex(bytes.slice(1)));
  if (x >= p) throw new Error('not on the curve');
  const square = (((x * x % p) * x - 3n * x + b) % p + p) % p;
  let y = 1n;  // square root: square ^ ((p + 1) / 4)
  for (let base = square, exponent = (p + 1n) / 4n; exponent; exponent >>= 1n) {
    if (exponent & 1n) y = y * base % p;
    base = base * base % p;
  }
  if (y * y % p !== square) throw new Error('not on the curve');
  if ((y & 1n) !== BigInt(bytes[0] & 1)) y = p - y;
  return concat(new Uint8Array([4]), bytes.slice(1), fromHex(y.toString(16).padStart(64, '0')));
}

export const toHex = bytes => Array.from(bytes, byte => byte.toString(16).padStart(2, '0')).join('');
export const fromHex = text => Uint8Array.from(text.match(/../g) ?? [], pair => parseInt(pair, 16));
