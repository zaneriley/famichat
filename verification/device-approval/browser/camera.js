module.exports = async function cameraStream(to) {
  await to.evaluate(() => {
    // WebKit can recreate a native wrapper between interactions.
    Object.defineProperty(navigator, "mediaDevices", {
      value: {},
      configurable: true,
    });
    const camera = document.createElement("canvas");
    camera.width = 960;
    camera.height = 720;
    const ctx = camera.getContext("2d");
    navigator.mediaDevices.getUserMedia = async ({ audio, video }) => {
      if (audio || !video) throw new Error("expected video only");
      window.testStream = camera.captureStream(10);
      ctx.fillStyle = "#344";
      ctx.fillRect(0, 0, 960, 720);
      return window.testStream;
    };
    window.showCode = async (src) => {
      const photo = new Image();
      photo.src = src;
      await photo.decode();
      const stream = window.testStream;
      // Paint each new frame until the scanner releases the track.
      function paint() {
        if (!stream.active) return;
        ctx.drawImage(photo, 250, 130, 460, 460);
        requestAnimationFrame(paint);
      }
      paint();
    };
  });
};
