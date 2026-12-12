import { encode } from "uqr";

export function draw(canvas, value) {
  const { size, data } = encode(value);
  canvas.width = canvas.height = (size + 8) * 6;
  const ctx = canvas.getContext("2d");
  ctx.fillStyle = "white";
  ctx.fillRect(0, 0, canvas.width, canvas.height);
  ctx.fillStyle = "black";
  data.forEach((row, y) => {
    row.forEach((bit, x) => {
      if (bit) ctx.fillRect((x + 4) * 6, (y + 4) * 6, 6, 6);
    });
  });
}

export function deviceLink(root, approve) {
  const dialog = root.querySelector("#device-link");
  if (!dialog) return;
  const find = (selector) => dialog.querySelector(selector);
  const warning = root.querySelector("#device-warning");
  const waiting = root.querySelector("#link-waiting");
  const needed = root.querySelector("#link-needed");
  const launch = root.querySelector("#link-device");
  const code = find("[data-link-code]");
  const file = find("input");
  const submit = find("[data-link-submit]");
  const error = find('[role="alert"]');
  let worker;
  let pending;
  function show(step, value) {
    for (const node of dialog.querySelectorAll("[data-link-step]"))
      node.hidden = node.dataset.linkStep !== step;
    find("[data-link-output]").hidden = !value;
    find("[data-link-input]").hidden = step === "response";
    error.hidden = true;
    code.value = "";
    find("[readonly]").value = value ?? "";
    if (value) draw(find("canvas"), value);
    if (!dialog.open) dialog.showModal();
    dialog.scrollTop = 0;
  }
  launch.onclick = () => {
    root.querySelector("#chat-details").close();
    show(pending ? "request" : "approve", pending?.request);
  };
  needed.querySelector("button").onclick = launch.onclick;
  find("[data-link-close]").onclick = () => dialog.close();
  file.onchange = async () => {
    const photo = file.files[0];
    if (!photo) return;
    file.value = "";
    code.value = "";
    try {
      const image = await createImageBitmap(photo, { resizeWidth: 1024 });
      if (!dialog.open) return image.close();
      worker?.terminate();
      worker = new Worker("/js/qr_worker.js");
      worker.onmessage = ({ data }) => {
        error.hidden = Boolean(data);
        code.value = data;
        if (data) submit.focus();
      };
      worker.onerror = () => {
        error.hidden = false;
      };
      worker.postMessage(image, [image]);
    } catch {
      error.hidden = false;
    }
  };
  submit.onclick = async () => {
    submit.disabled = true;
    try {
      const value = code.value.trim();
      if (pending) {
        await pending.finish(value);
        waiting.hidden = false;
        pending.resolve();
        pending = null;
        needed.hidden = true;
        dialog.close();
      } else {
        const response = await approve(value);
        if (dialog.open) show("response", response);
      }
    } catch {
      error.hidden = false;
    } finally {
      submit.disabled = false;
    }
  };
  dialog.onclose = () => {
    worker?.terminate();
    code.value = "";
    find("[readonly]").value = "";
    find("canvas").width = 0;
  };
  return {
    pair: (request, finish) =>
      new Promise((resolve) => {
        pending = { request, finish, resolve };
        needed.hidden = false;
        show("request", request);
      }),
    admitted: () => {
      waiting.hidden = true;
      warning.hidden = true;
    },
    warn: () => {
      warning.hidden = false;
    },
    destroy: () => {
      worker?.terminate();
    },
  };
}
