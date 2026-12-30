// The parts of rewinding that need no browser: node --test tools/live-e2e/units.mjs
import assert from 'node:assert/strict';
import { createECDH } from 'node:crypto';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { fragment, header, numberLength, numberOf, picture, units } from '../../docs/live/mp4.js';
import { limits, Tape } from '../../docs/live/tape.js';
import { clientId, verifierFor } from '../../docs/live/discord.js';
import { Arrivals, Patience } from '../../docs/live/quality.js';

// Writes numbers bit by bit, as in H.264.
function writer() {
  let text = '';
  const it = {
    bits: (value, count) => { text += value.toString(2).padStart(count, '0'); return it; },
    number: value => { const code = (value + 1).toString(2); text += '0'.repeat(code.length - 1) + code; return it; },
    bytes: () => [...(text + '1').matchAll(/.{1,8}/g)].map(([part]) => parseInt(part.padEnd(8, '0'), 2)),
  };
  return it;
}
const digits = 4;
const sps = (profile = 66, level = 31) => [0x67, profile, 0xc0, level, ...writer().number(0).number(digits - 4).number(2).bytes()];
const pps = [0x68, 0xce, 0x3c, 0x80];
const slice = (isKey, number, size = 40) => [isKey ? 0x65 : 0x41, ...writer().number(0).number(isKey ? 7 : 5).number(0).bits(number % 2 ** digits, digits).bytes(), ...new Array(size).fill(0x55)];
const frame = (isKey, number, { size, level } = {}) => new Uint8Array([...(isKey ? [0, 0, 0, 1, ...sps(66, level), 0, 0, 0, 1, ...pps] : []), 0, 0, 1, ...slice(isKey, number, size)]);
const size = { width: 1280, height: 720 };
const boxes = data => {
  const view = new DataView(data.buffer, data.byteOffset), found = [];
  for (let at = 0; at < data.length; at += view.getUint32(at)) found.push(String.fromCharCode(...data.subarray(at + 4, at + 8)));
  return found;
};

// 30 pictures and 50 packets of sound a second. `skip`: pictures that never arrive.
function record(seconds, { keyEvery = 60, skip = () => false, first = 0, soundFirst = 7000, late = 0, ...more } = {}) {
  const tape = new Tape();
  let number = 0;
  for (let n = 0; n < seconds * 30; n++) {
    const isKey = n % keyEvery === 0;
    number = isKey ? 0 : number + 1;
    if (!skip(n)) tape.addPicture(frame(isKey, number, more), (first + n * 3000) % 2 ** 32, n * 1000 / 30 + 50, size);
    for (let s = Math.ceil(n * 5 / 3); s < (n + 1) * 5 / 3; s++) tape.addSound(new Uint8Array([1, 2, 3]), (soundFirst + s * 960) % 2 ** 32, s * 20 + 50 + late);
  }
  return tape;
}

test('units, whichever start code they have', () => {
  assert.deepEqual(units(new Uint8Array([0, 0, 0, 1, 9, 1, 0, 0, 1, 5, 2, 0, 0, 0, 1, 7])).map(unit => [...unit]), [[9, 1], [5, 2], [7]]);
});

test('a picture without its parameter sets, and its running number', () => {
  const { data, isKey, sps: found, slice: start, isReference } = picture(frame(true, 0));
  assert.ok(isKey && isReference && found[0] === 0x67);
  assert.equal(new DataView(data.buffer).getUint32(0), data.length - 4);
  assert.equal(numberLength(new Uint8Array(sps())), digits);
  assert.equal(numberOf(start, digits), 0);
  assert.equal(numberOf(picture(frame(false, 11)).slice, digits), 11);
  assert.equal(numberLength(new Uint8Array([0x67, 244, 0, 31, 0xff])), null);
});

test('boxes add up', () => {
  const start = header({ sps: new Uint8Array(sps()), pps: new Uint8Array(pps), ...size, sound: true });
  assert.deepEqual(boxes(start), ['ftyp', 'moov']);
  assert.deepEqual(boxes(fragment('video', 1, [{ time: 0, duration: 3000, data: new Uint8Array(9), isKey: true }])), ['moof', 'mdat']);
});

test('reads from the picture that stands on its own before', () => {
  const tape = record(10);
  const reader = tape.read(7);
  assert.equal(reader.start, 7);
  const parts = reader.next(99);
  assert.deepEqual(parts.map(part => boxes(part)[0]), ['ftyp', 'moof', 'moof']);
  assert.equal(reader.next(99).length, 0);
  assert.equal(tape.read(-5).start, 0);
});

test('sound without pictures does not pile up', () => {
  const tape = new Tape();
  for (let n = 0; n < 20_000; n++) tape.addSound(new Uint8Array(1000), n * 960, n * 20);
  assert.ok(tape.sounds.length <= 100 && tape.bytes === 1000 * tape.sounds.length, `${tape.sounds.length}`);
});

test('a new header for another kind of picture', () => {
  const tape = new Tape();
  for (let n = 0; n < 60; n++) tape.addPicture(frame(n % 30 === 0, n % 30, { level: n < 30 ? 31 : 32 }), n * 3000, n * 33, size);
  assert.equal(tape.read(0).next(99).filter(part => boxes(part)[0] === 'ftyp').length, 2);
});

test('stamps start over', () => {
  const tape = record(4, { first: 2 ** 32 - 90_000 });
  assert.equal(tape.pictures.length, 120);
  assert.ok(Math.abs(tape.end - 119 / 30) < 0.001);
  assert.ok(Math.abs(tape.timeOf(45_000) - 1.5) < 0.001);
});

test('after a lost picture nothing until one that stands on its own', () => {
  const tape = record(6, { skip: n => n === 70 });
  const times = tape.pictures.map(({ time }) => time / 3000);
  assert.ok(!times.some(n => n >= 70 && n < 120));
  assert.ok(times.includes(69) && times.includes(120) && times.includes(121));
});

test('keeps two minutes, and starts with a picture that stands on its own', () => {
  const tape = record(150);
  assert.ok(tape.pictures[0].isKey);
  const length = tape.end - tape.start;
  assert.ok(length >= limits.seconds - 2.1 && length <= limits.seconds + 2.1, String(length));
  const { sounds, pictures, bytes } = tape;
  assert.equal(bytes, [...sounds, ...pictures].reduce((sum, { data }) => sum + data.length, 0));
  assert.equal(tape.read(0).start, tape.start);
});

test('no more than so many bytes', () => {
  const tape = record(20, { size: 500_000 });
  assert.ok(tape.bytes <= limits.bytes * 1.2 && tape.pictures[0].isKey, String(tape.bytes));
});

test('a reader the tape has gone past says so', () => {
  const tape = record(10), reader = tape.read(0);
  reader.next(1);
  for (let n = 300; n < 300 + 130 * 30; n++) tape.addPicture(frame(n % 60 === 0, n % 60), n * 3000, n * 33.3, size);
  assert.equal(reader.next(99), null);
});

test('where a player may cut', () => {
  const tape = record(10);
  assert.equal(tape.keyBefore(5), 4);
  assert.equal(tape.keyBefore(-1), null);
});

test('late sound shifts, missing sound becomes silence', () => {
  const shifted = record(4, { late: 100 }).read(0).next(99).at(-1);
  // The first 100 ms are filled up.
  const view = new DataView(shifted.buffer);
  assert.equal(boxes(shifted)[0], 'moof');
  assert.ok(view.getUint32(0) > 0);
  const silent = new Tape();
  for (let n = 0; n < 90; n++) silent.addPicture(frame(n === 0, n), n * 3000, n * 33, size);
  assert.equal(silent.read(0).next(99).filter(part => boxes(part)[0] === 'moof').length, 2);
});

test('arrivals: late is what took longer than the screen did', () => {
  const arrivals = new Arrivals();
  let captured = 4_294_000_000 / 90, now = 1000;  // the stamps start over soon
  const picture = (gap, delay = 0) => { captured += gap; now += gap; arrivals.note({ rtpTimestamp: Math.round(captured * 90) % 2 ** 32, receiveTime: now + delay }); };
  for (let n = 0; n < 900; n++) picture(33, n % 5 * 20);
  picture(1000); picture(1000, 150); picture(33);     // stands still
  picture(12_000, 400); picture(33, 380);             // paused; the first one is large
  assert.equal(arrivals.take(), 0);
  picture(33, 600); picture(33, 570); picture(33);    // stuck, then all at once
  assert.equal(arrivals.take(), 1);
  assert.equal(arrivals.take(), 0);
  arrivals.note({ width: 1 });
  assert.equal(arrivals.take(), 0);
});

test('patience: buffers after repeated freezes, and doubles the wait', () => {
  const patience = new Patience();
  let time = 100_000;
  const run = (seconds, freezeAt = []) => { let value; for (let n = 0; n < seconds; n++) value = patience.note(freezeAt.includes(n) ? 1 : 0, time += 1000); return value; };
  assert.equal(run(60, [0, 30]), false);
  assert.equal(run(10, [0, 5]), true);
  assert.equal(run(50), true);
  assert.equal(run(15), false);
  assert.equal(run(20, [10, 12]), true);
  assert.equal(run(100), true);
  assert.equal(run(30), false);
});

test('Discord: the same application and verifier as in the app', async () => {
  const read = path => readFileSync(new URL(`../../${path}`, import.meta.url), 'utf8');
  assert.equal(read('screc/Live/LiveDiscord.swift').match(/static let clientID = "(.*)"/)[1], clientId);
  const key = byte => { const pair = createECDH('prime256v1'); pair.setPrivateKey(Buffer.alloc(32, byte)); return new Uint8Array(pair.getPublicKey()); };
  const verifier = await verifierFor(key(1), key(2), Buffer.alloc(16, 7).toString('base64url'));
  assert.ok(read('screcTests/LiveDiscordTests.swift').includes(`"${verifier}"`), verifier);
});
