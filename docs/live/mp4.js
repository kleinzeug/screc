// Puts received H.264 pictures and Opus sound into fragmented MP4, as they are, for the
// rewound playback. Only what that needs: one track of each, no reordered pictures.

const text = name => [...name].map(letter => letter.charCodeAt(0));
const u16 = value => [value >>> 8 & 255, value & 255];
const u32 = value => [value >>> 24 & 255, value >>> 16 & 255, value >>> 8 & 255, value & 255];
const u64 = value => [...u32(Math.floor(value / 2 ** 32)), ...u32(value % 2 ** 32)];
const zeros = count => new Array(count).fill(0);

function join(parts) {
  const all = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let place = 0;
  for (const part of parts) { all.set(part, place); place += part.length; }
  return all;
}
const box = (name, ...parts) => {
  const body = join(parts);
  return join([u32(body.length + 8), text(name), body]);
};
const full = (name, version, flags, ...parts) => box(name, [version, ...u32(flags).slice(1)], ...parts);
const matrix = [1, 0, 0, 0, 1, 0, 0, 0, 0x4000].flatMap((value, n) => u32(n === 8 ? 0x40000000 : value * 0x10000));

export const clocks = { video: 90_000, audio: 48_000 };
const ids = { video: 1, audio: 2 };

// The units between the start codes 00 00 01 and 00 00 00 01.
export function units(data) {
  const starts = [];
  for (let n = 0; n + 2 < data.length; n++) {
    if (data[n + 2] > 1) { n += 2; continue; }
    if (data[n] === 0 && data[n + 1] === 0 && data[n + 2] === 1) { starts.push(n); n += 2; }
  }
  return starts.map((start, n) => {
    let end = starts[n + 1] ?? data.length;
    while (end > start + 3 && data[end - 1] === 0) end--;  // the longer start code, or padding
    return data.subarray(start + 3, end);
  }).filter(unit => unit.length);
}

const type = unit => unit[0] & 31;

// The picture with lengths instead of start codes, and its parameter sets if it has any.
export function picture(data) {
  const all = units(data);
  const kept = all.filter(unit => ![7, 8, 9].includes(type(unit)));
  const slice = all.find(unit => type(unit) === 1 || type(unit) === 5);
  return {
    data: join(kept.flatMap(unit => [u32(unit.length), unit])),
    slice: slice?.slice(0, 24), isReference: !!slice && (slice[0] & 0x60) !== 0,
    isKey: all.some(unit => type(unit) === 5),
    sps: all.find(unit => type(unit) === 7)?.slice(),
    pps: all.find(unit => type(unit) === 8)?.slice(),
  };
}

// Reads the numbers at the start of a unit, bit by bit.
function reader(unit) {
  const bytes = unit.filter((byte, n) => !(byte === 3 && n > 1 && !unit[n - 1] && !unit[n - 2]));
  let place = 8;
  const bits = count => {
    let value = 0;
    while (count--) value = value * 2 + (bytes[place >> 3] >> (7 - (place++ & 7)) & 1);
    return value;
  };
  const number = () => {
    let zeros = 0;
    while (zeros < 24 && !bits(1)) zeros++;
    return 2 ** zeros - 1 + bits(zeros);
  };
  return { bits, number };
}

// How many bits the running number of a picture has. Null for profiles this cannot read.
export function numberLength(sps) {
  const read = reader(sps);
  read.bits(24); read.number();
  if (![66, 77, 88].includes(sps[1])) {
    if (![100, 110, 122].includes(sps[1])) return null;
    if (read.number() !== 1) return null;      // colour format
    read.number(); read.number(); read.bits(1);
    if (read.bits(1)) return null;             // scaling lists
    return read.number() + 4;
  }
  return read.number() + 4;
}

// The running number of a picture. A jump means that one got lost.
export function numberOf(slice, length) {
  const { bits, number } = reader(slice);
  number(); number(); number();
  return bits(length);
}

// 20 ms of silence in Opus.
export const silence = new Uint8Array([0xfc, 0xff, 0xfe]);

export const codec = sps => 'avc1.' + [...sps.subarray(1, 4)].map(byte => byte.toString(16).padStart(2, '0')).join('');

function track(kind, entry, width = 0, height = 0) {
  const isVideo = kind === 'video';
  return box('trak',
    full('tkhd', 0, 3, zeros(8), u32(ids[kind]), zeros(20), u16(isVideo ? 0 : 0x100), zeros(2), matrix,
      u32(width * 0x10000), u32(height * 0x10000)),
    box('mdia',
      full('mdhd', 0, 0, zeros(8), u32(clocks[kind]), zeros(4), u16(0x55c4), zeros(2)),
      full('hdlr', 0, 0, zeros(4), text(isVideo ? 'vide' : 'soun'), zeros(13)),
      box('minf',
        isVideo ? full('vmhd', 0, 1, zeros(8)) : full('smhd', 0, 0, zeros(4)),
        box('dinf', full('dref', 0, 0, u32(1), full('url ', 0, 1))),
        box('stbl', full('stsd', 0, 0, u32(1), entry), full('stts', 0, 0, zeros(4)),
          full('stsc', 0, 0, zeros(4)), full('stsz', 0, 0, zeros(8)), full('stco', 0, 0, zeros(4))))));
}

// The start of the file. `sound` is false if there is none.
export function header({ sps, pps, width, height, sound }) {
  const picture = box('avc1', zeros(6), u16(1), zeros(16), u16(width), u16(height),
    u32(0x480000), u32(0x480000), zeros(4), u16(1), zeros(32), u16(24), u16(0xffff),
    box('avcC', [1, sps[1], sps[2], sps[3], 0xff, 0xe1], u16(sps.length), sps, [1], u16(pps.length), pps));
  const opus = box('Opus', zeros(6), u16(1), zeros(8), u16(2), u16(16), zeros(4), u32(clocks.audio * 0x10000),
    box('dOps', [0, 2], u16(312), u32(clocks.audio), zeros(3)));
  const kinds = sound ? ['video', 'audio'] : ['video'];
  return join([
    box('ftyp', text('isom'), u32(512), text('isomiso6mp41')),
    box('moov',
      full('mvhd', 0, 0, zeros(8), u32(1000), zeros(4), u32(0x10000), u16(0x100), zeros(10), matrix, zeros(24), u32(3)),
      track('video', picture, width, height), ...(sound ? [track('audio', opus)] : []),
      box('mvex', ...kinds.map(kind => full('trex', 0, 0, u32(ids[kind]), u32(1), zeros(12))))),
  ]);
}

// Samples in a row: { time, duration, data, isKey }, in the clock of their kind.
export function fragment(kind, number, samples) {
  const build = offset => box('moof', full('mfhd', 0, 0, u32(number)),
    box('traf', full('tfhd', 0, 0x20000, u32(ids[kind])), full('tfdt', 1, 0, u64(samples[0].time)),
      full('trun', 0, 0x701, u32(samples.length), u32(offset), samples.flatMap(sample => [
        ...u32(sample.duration), ...u32(sample.data.length),
        ...u32(kind === 'audio' || sample.isKey ? 0x2000000 : 0x1010000)]))));
  const size = build(0).length;
  return join([build(size + 8), box('mdat', ...samples.map(sample => sample.data))]);
}
