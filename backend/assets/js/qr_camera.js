// Capture only while the scan screen is visible. The decoder gets the
// same square the person sees and never has more than one frame in flight.
export function scanCamera(video, done) {
  let active = true;
  let worker;
  let timer;
  function stop() {
    active = false;
    clearTimeout(timer);
    worker?.terminate();
    for (const track of video.srcObject?.getTracks() ?? []) track.stop();
    video.srcObject = null;
    document.removeEventListener("visibilitychange", onVisibility);
    window.removeEventListener("pagehide", cancel);
  }
  function finish(code) {
    if (!active) return;
    stop();
    done(code);
  }
  const cancel = () => finish("");
  const failed = () => finish(null);
  function onVisibility() {
    if (document.hidden) cancel();
  }
  async function frame() {
    if (!active) return;
    const { videoWidth: w, videoHeight: h } = video;
    const side = Math.min(w, h);
    if (!side) return failed();
    try {
      const bitmap = await createImageBitmap(
        video,
        Math.floor((w - side) / 2),
        Math.floor((h - side) / 2),
        side,
        side,
      );
      if (!active) return bitmap.close();
      worker.postMessage(bitmap, [bitmap]);
    } catch {
      failed();
    }
  }
  async function start() {
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        audio: false,
        video: {
          facingMode: { ideal: "environment" },
          width: { ideal: 1280 },
          height: { ideal: 960 },
        },
      });
      // Back can be pressed while the system permission prompt is open.
      if (!active) {
        for (const track of stream.getTracks()) track.stop();
        return;
      }
      video.srcObject = stream;
      stream
        .getVideoTracks()[0]
        .addEventListener("ended", failed, { once: true });
      await video.play();
      if (!active) return;
      worker = new Worker("/js/qr_worker.js");
      worker.onerror = failed;
      worker.onmessage = ({ data }) => {
        if (data === "") timer = setTimeout(frame, 150);
        else finish(data);
      };
      frame();
    } catch {
      failed();
    }
  }
  document.addEventListener("visibilitychange", onVisibility);
  window.addEventListener("pagehide", cancel);
  start();
  return stop;
}
