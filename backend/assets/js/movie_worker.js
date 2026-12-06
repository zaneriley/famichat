// The movie worker (video loop V5, Z decision 2026-12-06: "720p copy
// first"). It makes the copy that every receiver can play: H.264 video, at
// most 720 pixels on the short side and 30 frames a second, with the sound
// copied as it is. It runs apart from the page, so the page stays smooth
// while the browser's encoder works. Mediabunny (MPL-2.0) reads the movie,
// gives its frames to the browser's decoder and encoder (WebCodecs), and
// writes an MP4 with its index first. The page then gives the copy to the
// core, which removes any metadata, as for every movie.
//
// Messages in:  { id, op: "look", file }  then  { id, op: "copy", file }
// Messages out: { id, look } or { id, copy } or { id, error }
//   look = { video, codec, width, height, bitrate, fps, needed } where
//          `needed` is false when the movie already plays everywhere.
//   copy = { bytes, width, height } (bytes transferred).

import {
  ALL_FORMATS,
  BlobSource,
  BufferTarget,
  Conversion,
  Input,
  Mp4OutputFormat,
  Output,
} from "mediabunny";

/** The short side of the copy, in pixels. */
export const COPY_SIDE = 720;
/** The copy's video bit rate: Signal's 720p setting (literature, 2026-12-06). */
export const COPY_BITRATE = 2_000_000;
/** Frames a second, at most. */
export const COPY_FPS = 30;
/** A movie at or under these plays everywhere and needs no copy. */
const PLAYS_EVERYWHERE_BITRATE = 3_000_000;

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
    const needed = !(
      track.codec === "avc" &&
      Math.min(width, height) <= COPY_SIDE &&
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
      needed,
    };
  } finally {
    input.dispose?.();
  }
}

async function copy(file, seen, bitrate = COPY_BITRATE) {
  const input = inputOf(file);
  const target = new BufferTarget();
  const output = new Output({
    format: new Mp4OutputFormat({ fastStart: "in-memory" }),
    target,
  });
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
  const video = await new Input({
    source: new BlobSource(new Blob([target.buffer])),
    formats: ALL_FORMATS,
  }).getPrimaryVideoTrack();
  return {
    bytes: new Uint8Array(target.buffer),
    width: video.displayWidth,
    height: video.displayHeight,
  };
}

self.onmessage = async ({ data }) => {
  const { id, op, file, bitrate } = data;
  try {
    if (op === "look") {
      self.postMessage({ id, look: await look(file) });
    } else if (op === "copy") {
      // A File posted again is a new object here: look again (~25 ms).
      const made = await copy(file, await look(file), bitrate);
      self.postMessage({ id, copy: made }, [made.bytes.buffer]);
    }
  } catch (error) {
    self.postMessage({ id, error: String(error?.message ?? error) });
  }
};
