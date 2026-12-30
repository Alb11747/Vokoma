// Looks at and listens to the video element of the conversion gate, see
// server/test/conversion-media.ts for what the generated files contain.
(() => {
  const create = document.createElement.bind(document);
  const canvas = create('canvas');
  canvas.width = 320;
  canvas.height = 180;
  const pixels = canvas.getContext('2d', { willReadFrequently: true });
  const probe = (window.probe = { video: null, frames: [], beeps: [], levels: null, elements: 0, quota: null });
  const tones = [440, 660, 880, 3000];

  // Energy at a few frequencies in 1024 samples, and when a beep starts.
  const worklet = `registerProcessor('ear', class extends AudioWorkletProcessor {
    constructor() { super(); this.data = new Float32Array(1024); this.n = 0; this.quiet = 1e9; }
    process([input]) {
      const channel = input[0];
      for (let i = 0; i < 128; i++) {
        const v = channel ? channel[i] : 0;
        if (Math.abs(v) > 0.3) {
          if (this.quiet > sampleRate / 4) this.port.postMessage({ beep: currentTime + i / sampleRate });
          this.quiet = 0;
        } else this.quiet++;
        this.data[this.n++] = v;
        if (this.n === 1024) {
          this.n = 0;
          const levels = [${tones}].map((f) => {
            let re = 0, im = 0;
            for (let k = 0; k < 1024; k++) {
              const w = 0.5 - 0.5 * Math.cos(2 * Math.PI * k / 1024), a = 2 * Math.PI * f * k / sampleRate;
              re += this.data[k] * w * Math.cos(a); im += this.data[k] * w * Math.sin(a);
            }
            return Math.hypot(re, im) / 256;
          });
          this.port.postMessage({ levels });
        }
      }
      return true;
    }
  });`;
  let context;
  let ear;
  const say = (text) => void fetch('/gate/note', { method: 'POST', body: text });
  window.addEventListener('error', (e) => say('page error ' + e.message));
  window.addEventListener('unhandledrejection', (e) => say('page rejection ' + e.reason));
  probe.start = async () => {
    say('page runs');
    context = new AudioContext({ sampleRate: 48000 });
    await context.audioWorklet.addModule(URL.createObjectURL(new Blob([worklet], { type: 'text/javascript' })));
    ear = new AudioWorkletNode(context, 'ear');
    ear.connect(context.destination);
    ear.port.onmessage = ({ data }) => {
      if (data.levels) {
        probe.levels = data.levels;
        for (const [i, l] of data.levels.entries()) probe.loudest[i] = Math.max(probe.loudest[i], l);
        return;
      }
      // Where the media clock was when the beep left the element.
      const { video } = probe;
      const now = context.currentTime;
      probe.beeps.push(video.currentTime - (now - data.beep) * video.playbackRate);
    };
    // Without a sound device this can stay open while the clock runs anyway.
    await Promise.race([context.resume(), new Promise((done) => setTimeout(done, 2000))]);
    const before = context.currentTime;
    await new Promise((done) => setTimeout(done, 500));
    return context.state + ', clock moved ' + (context.currentTime - before);
  };
  const attach = (video) => {
    probe.video = video;
    probe.elements++;
    video.addEventListener('error', () => {
      if (!video.error) return;
      const text = 'media error ' + video.error?.code + ' ' + video.error?.message;
      say(text);
    });
    if (context) context.createMediaElementSource(video).connect(ear);
    const seen = (_, frame) => {
      if (probe.video === video) probe.frames.push({ time: frame.mediaTime, count: probe.counter() });
      video.requestVideoFrameCallback(seen);
    };
    video.requestVideoFrameCallback(seen);
  };
  document.createElement = (...args) => {
    const element = create(...args);
    if (element instanceof HTMLVideoElement) attach(element);
    return element;
  };
  /** The number on the picture that is shown now. */
  probe.counter = () => {
    pixels.drawImage(probe.video, 0, 0, 320, 180);
    let value = 0;
    for (let bit = 0; bit < 16; bit++) {
      if (pixels.getImageData(bit * 20 + 10, 20, 1, 1).data[0] > 128) value += 2 ** bit;
    }
    return value;
  };
  probe.reset = () => {
    probe.frames = [];
    probe.beeps = [];
    probe.loudest = tones.map(() => 0);
  };
  probe.reset();
  /** `main`, `second`, `commentary` or `silent`, over the time since reset. */
  probe.tone = () => {
    const [main, second, commentary] = probe.loudest;
    const top = Math.max(main, second, commentary);
    if (top < 0.05) return 'silent';
    return top === main ? 'main' : top === second ? 'second' : 'commentary';
  };
  probe.buffered = () => {
    const { buffered } = probe.video;
    return Array.from({ length: buffered.length }, (_, i) => [buffered.start(i), buffered.end(i)]);
  };
  // Refuses the next appends and checks that the same bytes come again.
  const append = SourceBuffer.prototype.appendBuffer;
  const sum = (data) => {
    const bytes = new Uint8Array(data.buffer ?? data, data.byteOffset ?? 0, data.byteLength);
    let hash = bytes.length;
    for (let i = 0; i < bytes.length; i += 97) hash = (hash * 31 + bytes[i]) | 0;
    return hash;
  };
  SourceBuffer.prototype.appendBuffer = function (data) {
    if (probe.quota?.refuse > 0) {
      probe.quota.refuse--;
      probe.quota.refused.push(sum(data));
      throw new DOMException('Forced', 'QuotaExceededError');
    }
    if (probe.quota?.refused.length && probe.quota.accepted === undefined) probe.quota.accepted = sum(data);
    try {
      return append.call(this, data);
    } catch (error) {
      say('append: ' + error + ' ' + probe.video.error?.message);
      throw error;
    }
  };
  probe.refuse = (times) => {
    probe.quota = { refuse: times, refused: [] };
  };
})();
