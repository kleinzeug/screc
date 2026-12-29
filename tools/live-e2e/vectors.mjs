// Proves that the page's crypto (docs/live) and the app's (screc/Live) agree with
// each other and with the official test vectors.
//
//   node tools/live-e2e/vectors.mjs
//     checks the page's side against screcTests/Fixtures/live-vectors.json.
//     LiveCryptoTests does the same for the app's side.
//
//   node tools/live-e2e/vectors.mjs --build <hpke.json> <bip340.csv> <swift.json>
//     writes that file. The first two are the official vectors, unmodified:
//       https://github.com/cfrg/draft-irtf-cfrg-hpke/blob/master/test-vectors.json
//       https://github.com/bitcoin/bips/blob/master/bip-0340/test-vectors.csv
//     and the last is the output of `LiveHarness vectors`.
import { readFileSync, writeFileSync } from 'node:fs';
import * as hpke from '../../docs/live/hpke.js';
import * as link from '../../docs/live/link.js';
import * as nostr from '../../docs/live/nostr.js';
import { relays, relaysFor } from '../../docs/live/relays.js';
import { schnorr } from '../../docs/live/vendor/noble-secp256k1.js';

const { concat, fromHex, toHex } = hpke;
const fixture = new URL('../../screcTests/Fixtures/live-vectors.json', import.meta.url);
const encoder = new TextEncoder();
const context = encoder.encode('screc-live-v1');

async function keyPair(privateHex, publicHex) {
  const bytes = fromHex(publicHex);
  const jwk = {
    kty: 'EC', crv: 'P-256', d: link.toBase64URL(fromHex(privateHex)),
    x: link.toBase64URL(bytes.slice(1, 33)), y: link.toBase64URL(bytes.slice(33)),
  };
  return {
    privateKey: await crypto.subtle.importKey('jwk', jwk, hpke.curve, false, ['deriveBits']),
    publicKey: await hpke.importPublic(bytes),
  };
}

// MARK: building

async function exportPair(pair) {
  const { d } = await crypto.subtle.exportKey('jwk', pair.privateKey);
  return [toHex(link.fromBase64URL(d)), toHex(await hpke.exportPublic(pair.publicKey))];
}

// What VectorSample.swift does, in JS.
async function pageSample() {
  const extractable = () => crypto.subtle.generateKey(hpke.curve, true, ['deriveBits']);
  const host = await extractable(), visitor = await extractable();
  const [hostPrivate, hostPublic] = await exportPair(host);
  const [visitorPrivate, visitorPublic] = await exportPair(visitor);
  const hostBytes = fromHex(hostPublic), visitorBytes = fromHex(visitorPublic);
  const secret = crypto.getRandomValues(new Uint8Array(16));
  const bits = 0b100001;
  const secrets = await link.deriveSecrets(secret);
  const down = await secrets.down(visitorBytes);
  const hello = '{"t":"hello","name":"Zoë 👋","v":1}';
  const offer = `{"t":"offer","sdp":"${'a=candidate '.repeat(60)}"}`;
  return {
    fragment: link.toBase64URL(concat(new Uint8Array([0x10, bits >> 8, bits & 255]), secret,
      new Uint8Array([2 + (hostBytes[64] & 1)]), hostBytes.slice(1, 33))),
    kind: 'permanent', relays: bits, secret: toHex(secret),
    hostPrivate, hostPublic, visitorPrivate, visitorPublic,
    up: secrets.up, all: secrets.all, down, code: await secrets.code(visitorBytes),
    toHost: { json: hello, wire: await link.sealEnvelope(hello, visitor, hostBytes, secrets.up, secrets) },
    toVisitor: { json: offer, wire: await link.sealEnvelope(offer, host, visitorBytes, down, secrets) },
    hint: await secrets.seal(link.pad('{"t":"live"}'), secrets.all),
    event: await nostr.createEvent(secrets.up, 'c2NyZWM', nostr.createKey()),
    relayTable: relays,
  };
}

async function build(hpkeFile, bipFile, swiftFile) {
  const official = JSON.parse(readFileSync(hpkeFile)).find(vector =>
    vector.mode === 2 && vector.kem_id === 16 && vector.kdf_id === 1 && vector.aead_id === 2);
  const { mode, kem_id, kdf_id, aead_id, info, skRm, skSm, skEm, pkRm, pkSm, pkEm, enc } = official;
  const [, ...rows] = readFileSync(bipFile, 'utf8').trim().split(/\r?\n/);
  writeFileSync(fixture, JSON.stringify({
    about: 'Written by tools/live-e2e/vectors.mjs --build. All keys are throwaway test keys.',
    hpke: {
      mode, kem_id, kdf_id, aead_id, info, skRm, skSm, skEm, pkRm, pkSm, pkEm, enc,
      encryptions: official.encryptions.slice(0, 3).map(({ aad, ct, pt }) => ({ aad, ct, pt })),
    },
    bip340: rows.map(row => {
      const [index, secretKey, publicKey, aux, message, signature, result] = row.split(',');
      return { index: +index, secretKey, publicKey, aux, message, signature, valid: result === 'TRUE' };
    }),
    swift: JSON.parse(readFileSync(swiftFile)),
    page: await pageSample(),
  }, null, 2) + '\n');
}

// MARK: checking

let failures = 0, checks = 0;
function check(name, passed) {
  checks += 1;
  if (!passed) { failures += 1; console.log(`FAIL ${name}`); }
}
async function rejects(name, action) {
  try { await action(); } catch { return check(name, true); }
  check(name, false);
}

async function checkOfficial({ hpke: vector, bip340 }) {
  const recipient = await keyPair(vector.skRm, vector.pkRm);
  const sender = await keyPair(vector.skSm, vector.pkSm);
  const ephemeral = await keyPair(vector.skEm, vector.pkEm);
  const [first] = vector.encryptions;
  const info = fromHex(vector.info), aad = fromHex(first.aad);
  const sealed = await hpke.seal(sender, fromHex(vector.pkRm), info, aad, fromHex(first.pt), ephemeral);
  check('RFC 9180 enc', toHex(sealed.enc) === vector.enc);
  check('RFC 9180 seal', toHex(sealed.ciphertext) === first.ct);
  const opened = await hpke.open(recipient, fromHex(vector.pkSm), fromHex(vector.enc), info, aad, fromHex(first.ct));
  check('RFC 9180 open', toHex(opened) === first.pt);

  for (const row of bip340) {
    const message = fromHex(row.message);
    if (row.secretKey) {
      const signature = await schnorr.signAsync(message, fromHex(row.secretKey), fromHex(row.aux));
      check(`BIP-340 sign ${row.index}`, toHex(signature).toUpperCase() === row.signature);
    }
    const valid = await schnorr.verifyAsync(fromHex(row.signature), message, fromHex(row.publicKey));
    check(`BIP-340 verify ${row.index}`, valid === row.valid);
  }
}

async function checkSample(name, sample) {
  const parsed = link.parseLink(sample.fragment);
  check(`${name}: link`, parsed.kind === sample.kind && parsed.relays === sample.relays
    && toHex(parsed.secret) === sample.secret && toHex(parsed.host) === sample.hostPublic);

  const host = await keyPair(sample.hostPrivate, sample.hostPublic);
  const visitor = await keyPair(sample.visitorPrivate, sample.visitorPublic);
  const hostBytes = parsed.host, visitorBytes = fromHex(sample.visitorPublic);
  const secrets = await link.deriveSecrets(parsed.secret);
  const down = await secrets.down(visitorBytes);
  check(`${name}: topics`, secrets.up === sample.up && secrets.all === sample.all && down === sample.down);
  check(`${name}: code`, await secrets.code(visitorBytes) === sample.code);

  const toVisitor = await link.openEnvelope(sample.toVisitor.wire, visitor, hostBytes, down, secrets);
  check(`${name}: message to the visitor`, toVisitor.trimEnd() === sample.toVisitor.json && toVisitor.length % 512 === 0);
  const toHost = await link.openEnvelope(sample.toHost.wire, host, visitorBytes, secrets.up, secrets);
  check(`${name}: message to the Mac`, toHost.trimEnd() === sample.toHost.json);
  const hint = new TextDecoder().decode(await secrets.open(sample.hint, secrets.all));
  check(`${name}: hint`, JSON.parse(hint).t === 'live');

  check(`${name}: event id`, await nostr.isGenuine(sample.event));
  check(`${name}: event signature`, await nostr.verifySignature(sample.event));
  check(`${name}: spoiled event`, !await nostr.isGenuine({ ...sample.event, content: 'c2NyZWN' }));
  check(`${name}: relay table`, JSON.stringify(sample.relayTable.map(({ url, current }) => [url, current]))
    === JSON.stringify(relays.map(({ url, current }) => [url, current])));

  // The outer layer alone.
  const wire = sample.toVisitor.wire;
  const flip = (bytes, at) => bytes.map((byte, i) => i === at ? byte ^ 1 : byte);
  const outer = link.fromBase64URL(wire);
  await rejects(`${name}: wrong topic`, () => link.openEnvelope(wire, visitor, hostBytes, secrets.up, secrets));
  await rejects(`${name}: flipped bit`, () =>
    link.openEnvelope(link.toBase64URL(flip(outer, 40)), visitor, hostBytes, down, secrets));
  await rejects(`${name}: other link`, async () =>
    link.openEnvelope(wire, visitor, hostBytes, down, await link.deriveSecrets(new Uint8Array(16))));
  await rejects(`${name}: too long`, () => secrets.open('A'.repeat(32 * 1024 + 4), down));
  await rejects(`${name}: too short`, async () =>
    link.openEnvelope(await secrets.seal(hostBytes, down), visitor, hostBytes, down, secrets));

  // The inner layer, wrapped again properly, as another holder of the link could do.
  const content = await secrets.open(wire, down);
  const rewrapped = async (changed, topic = down) =>
    link.openEnvelope(await secrets.seal(changed, topic), visitor, hostBytes, topic, secrets);
  check(`${name}: rewrapping works`, (await rewrapped(content)).trimEnd() === sample.toVisitor.json);
  await rejects(`${name}: inner flipped bit`, () => rewrapped(flip(content, 200)));
  await rejects(`${name}: inner wrong topic`, () => rewrapped(content, secrets.all));
  const impostor = await link.createIdentity();
  const impostorBytes = await hpke.exportPublic(impostor.publicKey);
  const forged = await link.sealEnvelope('{"t":"denied"}', impostor, visitorBytes, down, secrets);
  await rejects(`${name}: other sender`, () => link.openEnvelope(forged, visitor, hostBytes, down, secrets));
  const claiming = concat(hostBytes, (await secrets.open(forged, down)).slice(65));
  await rejects(`${name}: other sender claiming to be the Mac`, () => rewrapped(claiming));
  await rejects(`${name}: other recipient`, () =>
    link.openEnvelope(wire, impostor, hostBytes, down, secrets));
  check(`${name}: the forgery is valid as the impostor's`,
    JSON.parse(await link.openEnvelope(forged, visitor, impostorBytes, down, secrets)).t === 'denied');

  // Links.
  const bytes = link.fromBase64URL(sample.fragment);
  const reason = changed => {
    try { link.parseLink(typeof changed === 'string' ? changed : link.toBase64URL(changed)); } catch (error) { return error.reason; }
  };
  check(`${name}: truncated link`, reason(sample.fragment.slice(0, -1)) === 'malformed'
    && reason(bytes.slice(0, 51)) === 'malformed' && reason('') === 'malformed' && reason('%%') === 'malformed');
  check(`${name}: longer link`, reason(concat(bytes, new Uint8Array(1))) === 'malformed');
  check(`${name}: unknown version`, reason(concat(new Uint8Array([0x20]), bytes.slice(1))) === 'unknown version');
  check(`${name}: unknown kind`, reason(concat(new Uint8Array([0x12]), bytes.slice(1))) === 'malformed');
  check(`${name}: point prefix`, reason(concat(bytes.slice(0, 19), new Uint8Array([4]), bytes.slice(20))) === 'malformed');
  check(`${name}: not on the curve`,
    // About half of all x have no point. Of 32 tries at least one must fail.
    Array.from({ length: 32 }, (_, i) => concat(bytes.slice(0, 51), new Uint8Array([i])))
      .some(changed => reason(changed) === 'malformed'));
  const last = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
  check(`${name}: second spelling`,
    reason(sample.fragment.slice(0, -1) + last[last.indexOf(sample.fragment.at(-1)) + 1]) === 'malformed');
}

if (process.argv[2] === '--build') await build(...process.argv.slice(3));
const vectors = JSON.parse(readFileSync(fixture));
await checkOfficial(vectors);
await checkSample('swift', vectors.swift);
await checkSample('page', vectors.page);
check('relay numbers', relaysFor(1 << 9).length === relays.filter(relay => relay.current).length);
console.log(`${checks - failures} of ${checks} checks passed`);
process.exit(failures ? 1 : 0);
