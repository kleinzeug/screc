// Reads off a playing video which picture is shown, and when the beep of every full second is
// heard. Works for the live and the rewound one, and in every browser.
const rate = 30;
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
let context;

export class Reading {
  #canvas = Object.assign(document.createElement('canvas'), { width: 200, height: 1 });
  // `isHarness`: LiveHarness has the numbers further up, and beeps with times of its own.
  constructor(video, isHarness = false) { Object.assign(this, { video, isHarness }); }

  // The number in the strip at the bottom. Null before the first picture.
  number() {
    const { video } = this, g = this.#canvas.getContext('2d', { willReadFrequently: true });
    if (!video.videoWidth) return null;
    // All at once, or it could be parts of two pictures.
    g.drawImage(video, 0, this.isHarness ? Math.floor(video.videoHeight / 12) : video.videoHeight - 5, video.videoWidth, 2, 0, 0, 200, 1);
    const { data } = g.getImageData(0, 0, 200, 1);
    let number = 0;
    for (let bit = 0; bit < 20; bit++) number = number * 2 + (data[4 * (10 * bit + 5) + 1] > 127);
    return number;
  }

  // For a while: every new picture, and how far each beep was from its picture, in milliseconds.
  async follow(seconds) {
    context ??= new AudioContext();
    await context.resume();
    const { video } = this;
    this.analyser ??= (() => {
      const analyser = context.createAnalyser();
      analyser.fftSize = 512;
      const source = video.srcObject ? context.createMediaStreamSource(video.srcObject) : context.createMediaElementSource(video);
      source.connect(analyser);
      analyser.connect(context.destination);
      return analyser;
    })();
    const samples = new Float32Array(512), numbers = [], beeps = [], heard = [];
    let quiet = performance.now(), loud = -Infinity, jumps = [], last = null, since = 0;
    for (const end = performance.now() + seconds * 1000; performance.now() < end; await sleep(4)) {
      const now = performance.now(), number = this.number();
      // None at all for a moment when the size changes.
      if (number && number !== last) {
        if (last !== null && (number < last || number > last + rate / 2)) jumps.push(`${last}>${number}`);
        numbers.push(number); last = number; since = now;
      }
      this.analyser.getFloatTimeDomainData(samples);
      const isLoud = samples.some(value => Math.abs(value) > 0.05);
      if (isLoud && now - loud > 400) {
        heard.push([number, now - since]);
        const place = number / rate + Math.min(now - since, 100) / 1000;
        beeps.push(Math.round(1000 * (place - Math.round(place))));
      }
      if (isLoud) loud = now;
    }
    return { first: numbers[0], last: numbers.at(-1), count: numbers.length, jumps, beeps, ...(this.isHarness && { numbers, heard }) };
  }
}
