// The page's side of names, with the samples LiveNameTests reads:
//   node tools/live-e2e/names.mjs            checks
//   node tools/live-e2e/names.mjs --build    makes the claim in them anew
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';
import { toHex } from '../../docs/live/hpke.js';
import * as names from '../../docs/live/name.js';
import { schnorr } from '../../docs/live/vendor/noble-secp256k1.js';

const file = new URL('../../screcTests/Fixtures/live-names.json', import.meta.url);
const link = JSON.parse(readFileSync(new URL('../../screcTests/Fixtures/live-vectors.json', import.meta.url))).page.fragment;

export async function claim(name, fragment, since, time, { secretKey, publicKey }) {
  const secrets = await names.secretsOf(name), pubkey = toHex(publicKey);
  const content = fragment ? await names.sealClaim(fragment, since, pubkey, secrets) : '', tags = [['d', secrets.topic]];
  const id = new Uint8Array(await crypto.subtle.digest('SHA-256',
    new TextEncoder().encode(JSON.stringify([0, pubkey, time, names.kind, tags, content]))));
  return { id: toHex(id), pubkey, created_at: time, kind: names.kind, tags, content, sig: toHex(await schnorr.signAsync(id, secretKey)) };
}

if (process.argv[2] === '--build') {
  const name = 'zoe-winter';
  writeFileSync(file, JSON.stringify({
    valid: ['zoe', 'Zoe-Winter', ' a1b ', '007', 'a--b', 'x'.repeat(30)],
    invalid: ['', 'ab', 'x'.repeat(31), '-zoe', 'zoe-', 'zoe winter', 'zoë', 'zoe.w', 'zoe/w', 'live', 'Privacy', 'vendor'],
    name, topic: (await names.secretsOf(name)).topic, link, since: 1_798_000_000,
    claim: await claim(name, link, 1_798_000_000, 1_798_000_001, schnorr.keygen()),
  }, null, 2) + '\n');
}

const samples = JSON.parse(readFileSync(file));
for (const name of samples.valid) assert.ok(names.cleaned(name), name);
for (const name of samples.invalid) assert.equal(names.cleaned(name), null, name);
const secrets = await names.secretsOf(samples.name);
assert.equal(secrets.topic, samples.topic);
assert.ok(await names.isGenuine(samples.claim, secrets));
assert.ok(!await names.isGenuine({ ...samples.claim, created_at: samples.claim.created_at + 1 }, secrets));
const [found] = await names.claimsIn([samples.claim], secrets);
assert.deepEqual([found.fragment, found.since], [samples.link, samples.since]);
// The latest word of a key counts, the oldest claim comes first.
const one = schnorr.keygen(), two = schnorr.keygen(), now = 1000;
const events = await Promise.all([claim(samples.name, link, 50, now, one), claim(samples.name, link, 40, now, two), claim(samples.name, '', 0, now + 1, two)]);
assert.deepEqual((await names.claimsIn(events.slice(0, 2), secrets)).map(claim => claim.since), [40, 50]);
assert.deepEqual((await names.claimsIn(events, secrets)).map(claim => claim.since), [50]);
console.log('names: all as expected');
