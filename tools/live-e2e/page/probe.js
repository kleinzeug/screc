// Measures what a page shows and plays. `viewer` gets the results and needs `pc`, `started`,
// `frames`, `beeps` and `firstPicture`.
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

export function observe(viewer, video) {
  // Reads the number out of every picture shown.
  viewer.watch = () => {
    const canvas = new OffscreenCanvas(20, 1), context = canvas.getContext('2d', { willReadFrequently: true });
    context.imageSmoothingEnabled = false;
    const next = (now, { expectedDisplayTime, width, height }) => {
      context.drawImage(video, 0, Math.floor(height / 12), width, 1, 0, 0, 20, 1);
      const pixels = context.getImageData(0, 0, 20, 1).data;
      let number = 0;
      for (let bit = 0; bit < 20; bit++) number = number << 1 | (pixels[bit * 4 + 1] > 127);
      viewer.firstPicture ??= performance.now() - viewer.started;
      viewer.frames.push([number, expectedDisplayTime]);
      video.requestVideoFrameCallback(next);
    };
    video.requestVideoFrameCallback(next);
  };

  viewer.last = () => viewer.frames.at(-1)?.[0] ?? -1;

  viewer.stats = async () => {
    const result = { state: viewer.pc?.connectionState };
    for (const stat of (await viewer.pc.getStats()).values()) {
      if (stat.type === 'inbound-rtp') {
        result[stat.kind] = {
          packets: stat.packetsReceived, bytes: stat.bytesReceived, lost: stat.packetsLost, nacks: stat.nackCount,
          plis: stat.pliCount, decoded: stat.framesDecoded, keyframes: stat.keyFramesDecoded, freezes: stat.freezeCount,
          width: stat.frameWidth, height: stat.frameHeight, playout: stat.estimatedPlayoutTimestamp,
        };
      }
      if (stat.type === 'candidate-pair' && stat.nominated) result.rtt = stat.currentRoundTripTime;
    }
    return result;
  };

  const audio = async () => {
    viewer.context ??= new AudioContext();
    await viewer.context.resume();
    return viewer.context.createMediaStreamSource(new MediaStream(video.srcObject.getAudioTracks()));
  };

  // The two strongest frequencies.
  viewer.tones = async () => {
    const analyser = viewer.context?.createAnalyser() ?? (await audio()).context.createAnalyser();
    analyser.fftSize = 16384;
    (await audio()).connect(analyser);
    await sleep(1500);
    const levels = new Float32Array(analyser.frequencyBinCount);
    analyser.getFloatFrequencyData(levels);
    const peaks = [...levels.keys()].filter(i => i > 2 && i < levels.length - 1 && levels[i] > levels[i - 1] && levels[i] >= levels[i + 1]);
    peaks.sort((a, b) => levels[b] - levels[a]);
    return peaks.slice(0, 2).map(i => ({ hertz: i * viewer.context.sampleRate / 16384, level: levels[i] }));
  };

  // Notes when each beep is heard, on the clock the pictures are noted on.
  viewer.listen = async () => {
    const source = await audio(), processor = viewer.context.createScriptProcessor(256, 1, 1);
    let quiet = 0;
    processor.onaudioprocess = ({ inputBuffer, playbackTime }) => {
      const samples = inputBuffer.getChannelData(0), rate = viewer.context.sampleRate;
      const first = samples.findIndex(value => Math.abs(value) > 0.05);
      if (first >= 0 && quiet > rate * 0.3) {
        // Events come late when the page is busy; the audio clock does not.
        const { contextTime, performanceTime } = viewer.context.getOutputTimestamp();
        viewer.beeps.push(performanceTime + (playbackTime + first / rate - contextTime) * 1000);
      }
      quiet = first >= 0 ? 0 : quiet + samples.length;
    };
    source.connect(processor);
    processor.connect(viewer.context.destination);
  };
}
