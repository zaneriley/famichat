// The movie worker (video loop V5, Z decision 2026-12-06: "720p copy
// first"). It makes the copy that every receiver can play: H.264 video, at
// most 720 pixels on the short side and 30 frames a second, with the sound
// copied as it is. It runs apart from the page, so the page stays smooth
// while the browser's encoder works. Mediabunny (MPL-2.0) reads the movie,
// gives its frames to the browser's decoder and encoder (WebCodecs), and
// writes a fragmented MP4: its tracks first, then the samples of each next
// 2 seconds. Each part goes to the page as soon as it is written (video
// loop V7), so the copy uploads while the encoder still runs. The page
// gives each part to the core, which removes any metadata.
//
// Messages in:  { id, op: "look", file }  then  { id, op: "copy", file }
// Messages out: { id, look }, or for a copy { id, chunk } many times (whole
//               top-level MP4 parts, in file order, bytes transferred) and
//               then { id, copy }; or { id, error }
//   look = { video, codec, width, height, bitrate, fps, duration_ms,
//            needed } where `needed` is false when the movie already plays
//            everywhere.
//   copy = { bytes } (how many bytes went in chunks).

import {
  ALL_FORMATS,
  BlobSource,
  Conversion,
  Input,
  Mp4OutputFormat,
  Output,
  registerVideoSampleTransformer,
  StreamTarget,
  VideoSample,
} from "mediabunny";
import { canMakeSmaller, i420Bytes, layoutOf, smaller } from "./scale.js";

/** The short side of the copy, in pixels. */
export const COPY_SIDE = 720;
/** The copy's video bit rate: Signal's 720p setting (literature, 2026-12-06). */
export const COPY_BITRATE = 2_000_000;
/** Frames a second, at most. */
export const COPY_FPS = 30;
/** Extra key frames (seconds) so the first parts of the copy are short. */
const EARLY_KEYS = [0.5, 1];
/** A movie at or under these plays everywhere and needs no copy. */
const PLAYS_EVERYWHERE_BITRATE = 3_000_000;

// Frames are made smaller from their own planes, not on a canvas (media
// round M11, scale.js): a canvas held about 500 MiB more while the copy
// was made. A frame that `smaller` cannot make (10-bit, flipped, cropped)
// gets null here, and Mediabunny then draws it on its canvas as before.
const room = {};
registerVideoSampleTransformer(async (sample, wanted) => {
  const frame = sample.toVideoFrame();
  try {
    if (!canMakeSmaller(frame, wanted)) return null;
    const { width, height } = frame.visibleRect;
    const bytes = i420Bytes(width, height);
    if (!room.frame || room.frame.length < bytes)
      room.frame = new Uint8Array(bytes);
    await frame.copyTo(room.frame, {
      layout: layoutOf(frame.format, width, height),
    });
    const data = smaller(
      room.frame,
      frame.format,
      width,
      height,
      wanted.width,
      wanted.height,
      wanted.rotation,
      room,
    );
    const made = new VideoFrame(data, {
      format: "I420",
      codedWidth: wanted.width,
      codedHeight: wanted.height,
      timestamp: frame.timestamp,
      duration: frame.duration ?? undefined,
      colorSpace: frame.colorSpace,
      transfer: [data.buffer],
    });
    return new VideoSample(made, {
      timestamp: sample.timestamp,
      duration: sample.duration,
      rotation: 0,
      encodeOptions: sample.encodeOptions,
    });
  } finally {
    frame.close();
  }
});

const inputOf = (file) =>
  new Input({ source: new BlobSource(file), formats: ALL_FORMATS });

async function look(file) {
  const input = inputOf(file);
  try {
    const track = await input.getPrimaryVideoTrack();
    if (!track) return { video: false, needed: false };
    const stats = await track.computePacketStats(120);
    const width = track.displayWidth;
    const height = track.displayHeight;
    const fps = stats.averagePacketRate;
    const bitrate = stats.averageBitrate;
    // H.264 at a low bit rate plays everywhere, whatever its size.
    const needed = !(
      track.codec === "avc" &&
      fps <= COPY_FPS + 1 &&
      bitrate <= PLAYS_EVERYWHERE_BITRATE
    );
    return {
      video: true,
      codec: track.codec,
      decodable: await track.canDecode(),
      width,
      height,
      bitrate,
      fps,
      duration_ms: Math.round((await input.computeDuration()) * 1000),
      needed,
    };
  } finally {
    input.dispose?.();
  }
}

async function copy(file, seen, each, bitrate = COPY_BITRATE) {
  const input = inputOf(file);
  let end = 0;
  const writable = new WritableStream({
    write({ data, position }) {
      // The parts come in file order; anything else cannot be streamed.
      if (position !== end) throw new Error("movie: copy not in order");
      end += data.length;
      // Mediabunny reads the length of `data` after this call, and giving
      // the bytes to the page empties `data`: give them a moment later.
      queueMicrotask(() => each(data));
    },
  });
  const output = new Output({
    format: new Mp4OutputFormat({
      fastStart: "fragmented",
      // The first parts are short, so the first piece leaves (and the
      // receiver's first frame comes) sooner: see EARLY_KEYS.
      minimumFragmentDuration: EARLY_KEYS[0],
    }),
    target: new StreamTarget(writable),
  });
  const keys = [...EARLY_KEYS, Number.POSITIVE_INFINITY];
  const landscape = seen.width >= seen.height;
  const side = Math.min(COPY_SIDE, landscape ? seen.height : seen.width);
  const conversion = await Conversion.init({
    input,
    output,
    video: {
      ...(landscape ? { height: side } : { width: side }),
      fit: "contain",
      codec: "avc",
      bitrate,
      keyFrameInterval: 2,
      ...(seen.fps > COPY_FPS + 1 ? { frameRate: COPY_FPS } : {}),
      forceTranscode: true,
      // A part can end only at a key frame: key frames at these times as
      // well as every 2 s (video loop V11).
      process: (sample) => {
        // The first frame at or after each early time.
        if (sample.timestamp >= keys[0]) {
          keys.shift();
          sample.setEncodeOptions({ ...sample.encodeOptions, keyFrame: true });
        }
        return sample;
      },
    },
    // The sound is copied as it is when MP4 can hold it (AAC, Opus, MP3).
    audio: {},
    showWarnings: false,
  });
  if (!conversion.isValid)
    throw new Error(
      `movie: no copy (${conversion.discardedTracks.map((d) => d.reason)})`,
    );
  await conversion.execute();
  return { bytes: end };
}

self.onmessage = async ({ data }) => {
  const { id, op, file, bitrate } = data;
  try {
    if (op === "look") {
      self.postMessage({ id, look: await look(file) });
    } else if (op === "copy") {
      // A File posted again is a new object here: look again (~25 ms).
      const each = (chunk) => self.postMessage({ id, chunk }, [chunk.buffer]);
      const made = await copy(file, await look(file), each, bitrate);
      self.postMessage({ id, copy: made });
    }
  } catch (error) {
    self.postMessage({ id, error: String(error?.message ?? error) });
  }
};
