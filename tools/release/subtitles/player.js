// Draws the ASS subtitles of one open file over its video, for
// apps/client/lib/engine/web_subtitles.dart.
//
// JASSUB does the work. This adds what it leaves out: a video element that is
// replaced while the file stays open, pictures that change without a video
// callback, and an end to every wait. JASSUB catches its drawing errors itself
// and waits for its worker without a limit, so this uses members that it does
// not document. The exact version in package.json makes that safe.
import JASSUB from 'jassub';

const url = (name) => new URL(name, import.meta.url).href;
const startLimit = 15;
const drawLimit = 5;
/** How long a picture stays before the lines change without a new one. */
const heldMs = 60;

/** Counts seconds one by one, so that time in a suspended page is not counted. */
function within(seconds, promise) {
  let timer;
  const late = new Promise((_, reject) => {
    timer = setInterval(() => {
      if (--seconds <= 0) reject(new Error('The subtitle worker does not answer'));
    }, 1000);
  });
  return Promise.race([promise, late]).finally(() => clearInterval(timer));
}

class Subtitles {
  #track;
  #fonts;
  #size;
  #shown;
  #failed;
  #canvas = document.createElement('canvas');
  #jassub;
  #ready;
  #video;
  /** Ends the listeners of the current element. */
  #element = new AbortController();
  #lastFrame = 0;
  #closed = false;

  constructor(track, fonts, size, shown, failed) {
    this.#track = track;
    this.#fonts = fonts;
    this.#size = size;
    this.#shown = shown;
    this.#failed = failed;
    this.#canvas.style.cssText = 'position:absolute;pointer-events:none;visibility:hidden';
  }

  /**
   * Draws over `video`, which replaces an earlier one. `offset` is what to add
   * to its time, in seconds, to get the times in the track. The lines of the
   * earlier element disappear at once. New ones appear with the first drawing
   * for the new one.
   */
  attach(host, video, offset) {
    if (this.#closed) return;
    // Wipe the canvas, long before there is a new picture. The browser may need
    // more time to show a drawing than the worker needs to answer, so a line of
    // the earlier element could otherwise still be there for a moment.
    this.#jassub?.renderer?._draw(-1e6, true).catch(() => {});
    this.#element.abort();
    const { signal } = (this.#element = new AbortController());
    this.#canvas.style.visibility = 'hidden';
    host.append(this.#canvas);
    if (this.#jassub) {
      const jassub = this.#jassub;
      // Nothing may be drawn for the old element any more.
      jassub._rvfcLoop++;
      jassub._removeListeners();
      jassub._lastDemandTime = undefined;
      jassub._skipped = false;
    }
    const start = () => {
      this.#video = video;
      try {
        if (!this.#jassub) this.#start();
        this.#jassub.timeOffset = offset;
        // It fails if the worker does not start, which `#start` handles.
        this.#jassub.setVideo(video).catch(() => {});
      } catch (error) {
        return this.#fail(error);
      }
      // There is no video callback for a picture that is already there, nor
      // while one is held for long. Where there is one, its time is more exact.
      video.addEventListener('seeking', () => (this.#lastFrame = 0), { signal });
      video.addEventListener('seeked', () => setTimeout(() => this.#lastFrame || this.#draw(), heldMs), { signal });
      const timer = setInterval(() => {
        if (!video.paused && !video.ended && performance.now() - this.#lastFrame > heldMs) this.#draw();
      }, 20);
      signal.addEventListener('abort', () => clearInterval(timer));
      this.#ready.then(() => {
        if (!signal.aborted) this.#draw();
      }, () => {});
    };
    // JASSUB calculates invalid sizes before it is known how large the video is.
    if (video.videoWidth) start();
    else video.addEventListener('loadedmetadata', start, { once: true, signal });
  }

  /** Shows another track of the same file. */
  setTrack(track) {
    // Before it starts, or while it does.
    if (!this.#jassub) return void (this.#track = track);
    this.#ready.then(() => this.#jassub.renderer.setTrack(track)).then(() => {
      if (!this.#closed) this.#shown();
    }, () => {});
  }

  close() {
    if (this.#closed) return;
    this.#closed = true;
    this.#element.abort();
    this.#canvas.remove();
    const jassub = this.#jassub;
    if (!jassub) return;
    // Not `destroy`, which waits for the worker.
    jassub._destroyed = true;
    jassub._rvfcLoop++;
    jassub._removeListeners();
    jassub._worker.terminate();
    // Its message library keeps the object for as long as the page is open. So
    // let go of everything large that hangs on it: the video, the canvas and,
    // through these two functions, the fonts and tracks.
    delete jassub._handleRVFC;
    jassub.renderer = jassub._video = jassub._canvas = undefined;
  }

  #start() {
    const jassub = (this.#jassub = new JASSUB({
      canvas: this.#canvas,
      subContent: this.#track,
      fonts: this.#fonts,
      // One of the fonts. Without `queryFonts` JASSUB asks for the fonts of the
      // device or even contacts Google.
      defaultFont: 'liberation sans',
      queryFonts: false,
      maxRenderHeight: 1080,
      workerUrl: url('worker.js'),
      wasmUrl: url('jassub-worker.wasm'),
      modernWasmUrl: url('jassub-worker-modern.wasm'),
      wasmWorkerUrl: url('jassub-worker.js'),
      modernWasmWorkerUrl: url('jassub-worker-modern.js'),
    }));
    this.#fonts = undefined;
    jassub._handleRVFC = (loop, { mediaTime, width, height }) => {
      this.#lastFrame = performance.now();
      const { currentTime, playbackRate } = this.#video;
      // After the page was busy for a moment, Firefox 152 names the last picture
      // that it has decoded, up to nine ahead of the one that it shows.
      if (mediaTime > currentTime + 0.1 * Math.max(1, playbackRate)) mediaTime = currentTime;
      JASSUB.prototype._handleRVFC.call(jassub, loop, { mediaTime, width, height });
    };
    const broken = new Promise((_, reject) => {
      jassub._worker.addEventListener('error', () => reject(new Error('The subtitle worker does not run')));
    });
    this.#ready = jassub.ready = within(startLimit, Promise.race([jassub.ready, broken])).then(() => {
      jassub.renderer = this.#limited(jassub.renderer);
    });
    this.#ready.catch((error) => this.#fail(error));
    broken.catch((error) => this.#fail(error));
  }

  /** The calls to the worker that are used here, each with an end. */
  #limited(renderer) {
    const resize = renderer._resizeCanvas;
    const calls = {
      _draw: renderer._draw,
      // JASSUB takes the size that the browser shows. For pixels that are not
      // square libass needs the one in the file, as in other players.
      _resizeCanvas: (width, height, ...shown) => resize(width, height, ...(this.#size ?? shown)),
      _setColorSpace: renderer._setColorSpace,
      setTrack: renderer.setTrack,
    };
    const limit = (name) => async (...args) => {
      const { signal } = this.#element;
      try {
        await within(drawLimit, calls[name](...args));
      } catch (error) {
        this.#fail(error);
        throw error;
      }
      if (name === '_draw' && !signal.aborted) this.#show(signal);
    };
    return Object.fromEntries(Object.keys(calls).map((name) => [name, limit(name)]));
  }

  #show(signal) {
    if (this.#canvas.style.visibility !== 'hidden') return;
    // The answer of the worker is often here before its picture is.
    requestAnimationFrame(() =>
      requestAnimationFrame(() => {
        if (signal.aborted || this.#canvas.style.visibility !== 'hidden') return;
        this.#canvas.style.visibility = 'visible';
        this.#shown();
      }),
    );
  }

  #draw() {
    const video = this.#video;
    // During a seek the time is already the new one, but the picture is not.
    if (this.#closed || !this.#jassub.renderer || video.seeking || video.readyState < 2) return;
    this.#jassub
      .manualRender({ mediaTime: video.currentTime, width: video.videoWidth, height: video.videoHeight })
      .catch(() => {});
  }

  #fail(error) {
    if (this.#closed) return;
    this.close();
    this.#failed(String(error));
  }
}

/**
 * `track` is the text of an ASS track, `fonts` are the files that it uses.
 * `width` and `height` are those of the picture in the file, or 0.
 * `shown` is called when the lines are visible and after each change of the
 * track. `failed` is called at most once, and ends it.
 */
export async function create(track, fonts, width, height, shown, failed) {
  // For lines whose own font is missing.
  const fallback = await fetch(url('default.woff2'));
  if (!fallback.ok) throw new Error('No fallback font');
  const all = [...fonts, new Uint8Array(await fallback.arrayBuffer())];
  return new Subtitles(track, all, width && height ? [width, height] : undefined, shown, failed);
}
