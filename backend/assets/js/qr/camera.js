// Capture only the square shown in the preview. Wait for a miss before
// scheduling another frame, even when the decoder is slower than the camera.
export function capture(video, send, fail) {
  let active = true;
  let stream, timer;
  function stop() {
    active = false;
    clearTimeout(timer);
    for (const track of stream?.getTracks() ?? []) track.stop();
    if (video.srcObject === stream) video.srcObject = null;
  }
  async function frame() {
    if (!active) return;
    const { videoWidth: w, videoHeight: h } = video;
    const side = Math.min(w, h);
    if (!side) throw new Error("Missing preview");
    const bitmap = await createImageBitmap(
      video,
      Math.floor((w - side) / 2),
      Math.floor((h - side) / 2),
      side,
      side,
    );
    if (!active) return bitmap.close();
    try {
      send(bitmap);
    } catch {
      bitmap.close();
      fail("reader");
    }
  }
  async function start() {
    try {
      stream = await navigator.mediaDevices.getUserMedia({
        audio: false,
        video: {
          facingMode: { ideal: "environment" },
          width: { ideal: 1280 },
          height: { ideal: 960 },
        },
      });
    } catch (error) {
      if (error?.name === "NotFoundError") return fail("missing");
      return fail(error?.name === "NotAllowedError" ? "permission" : "camera");
    }
    // Back may have been pressed while the permission prompt was open.
    if (!active) return stop();
    video.srcObject = stream;
    stream.getVideoTracks()[0].addEventListener("ended", cameraFailed, {
      once: true,
    });
    await video.play();
    await frame();
  }
  function cameraFailed() {
    fail("camera");
  }
  start().catch(cameraFailed);
  return {
    stop,
    retry() {
      timer = setTimeout(() => frame().catch(cameraFailed), 150);
    },
  };
}
