import { displayOf, MAX_FILE_BYTES, safeName, sizeText } from "./attachments";

const refusals = new Set([
  "cannot_prepare",
  "too_large",
  "unusual_movie",
  "family_limit",
]);

// The picker only stages files. A submit snapshots the current selection and
// its caption. Keep one transfer in flight so large files don't all get read
// into memory at once. An unrelated success cannot dismiss a failure.
export class AttachmentQueue {
  constructor(root, send) {
    this.send = send;
    this.panel = root.querySelector("#attach-status");
    this.list = this.panel.querySelector("[data-file-list]");
    this.input = root.querySelector("#message-input");
    this.picker = root.querySelector("#attach-input");
    this.items = new Set();
    this.onPick = () => {
      for (const file of this.picker.files) this.add(file);
      this.picker.value = "";
      this.update();
    };
    this.picker.addEventListener("change", this.onPick);
  }

  add(file) {
    const node = this.panel
      .querySelector("template")
      .content.firstElementChild.cloneNode(true);
    const item = { node, file, caption: "", state: "staged" };
    const name = node.querySelector("[data-file-name]");
    name.textContent = safeName(file.name) || this.panel.dataset.fallback;
    node.querySelector("[data-file-size]").textContent = sizeText(file.size);
    const remove = node.querySelector("[data-file-remove]");
    const retry = node.querySelector("[data-file-retry]");
    name.id = `file-name-${++this.serial}`;
    for (const button of [remove, retry])
      button.setAttribute("aria-describedby", name.id);
    remove.onclick = () => {
      // Preserve an unsent caption without overwriting a newer draft.
      if (item.caption && item.state !== "partial" && !this.input.value)
        this.input.value = item.caption;
      this.drop(item);
      this.update();
      this.input.focus({ preventScroll: true });
    };
    retry.onclick = () => {
      // Retry behind any transfer already in flight.
      this.items.delete(item);
      this.items.add(item);
      item.state = "queued";
      this.input.focus({ preventScroll: true });
      this.update();
      this.drain();
    };
    this.items.add(item);
    this.list.append(node);
    this.makePreview(item).catch(() => {});
  }

  serial = 0;

  async makePreview(item) {
    const { file, node } = item;
    if (
      !file.type.startsWith("image/") ||
      file.size > MAX_FILE_BYTES ||
      file.type === "image/gif"
    )
      return;
    const header = new Uint8Array(await file.slice(0, 65536).arrayBuffer());
    if (
      !this.items.has(item) ||
      displayOf(file.type, header).kind !== "picture"
    )
      return;
    const preview = node.ownerDocument.createElement("button");
    preview.type = "button";
    preview.className = "ac-review";
    preview.setAttribute("aria-haspopup", "dialog");
    const img = node.ownerDocument.createElement("img");
    img.alt = node.querySelector("[data-file-name]").textContent;
    img.loading = "lazy";
    img.decoding = "async";
    img.onerror = () => preview.remove();
    preview.disabled = item.state === "sending" || item.state === "queued";
    item.url = URL.createObjectURL(file);
    img.src = item.url;
    preview.append(img);
    node.prepend(preview);
  }

  submit(caption) {
    const batch = Array.from(this.items).filter((i) => i.state === "staged");
    if (!batch.length) return false;
    batch[0].caption = caption;
    for (const item of batch) item.state = "queued";
    this.update();
    this.drain();
    return true;
  }

  async drain() {
    if (this.busy) return;
    this.busy = true;
    for (const item of this.items) {
      if (item.state !== "queued") continue;
      item.state = "sending";
      this.update();
      let announced = false;
      try {
        await this.send(item.file, item.caption, () => {
          announced = true;
        });
        this.drop(item);
      } catch (error) {
        // A preview may already be on the recipient's device. Retrying
        // the whole send in that case could create a second message.
        item.state = announced
          ? "partial"
          : refusals.has(error?.code)
            ? error.code
            : "failed";
      }
      if (this.closed) return;
      this.update();
    }
    this.busy = false;
  }

  update() {
    let staged = 0;
    let state = "";
    for (const item of this.items) {
      const { node } = item;
      if (item.state === "staged") staged++;
      else if (item.state !== "queued") state = item.state;
      if (item.state === node.dataset.state) continue;
      node.dataset.state = item.state;
      const review = node.querySelector(".ac-review");
      if (review)
        review.disabled = item.state === "sending" || item.state === "queued";
      node.querySelector("[data-file-retry]").hidden = item.state !== "failed";
      node.querySelector("[data-file-remove]").hidden =
        item.state === "sending";
      node.querySelector("[data-file-caption]").textContent =
        item.state !== "sending" && item.state !== "queued" ? item.caption : "";
      for (const label of node.querySelectorAll("[data-when]"))
        label.hidden = label.dataset.when !== item.state;
    }
    this.panel.toggleAttribute("data-batch", staged > 1);
    this.panel.dataset.state = state;
  }

  drop(item) {
    if (!this.items.delete(item)) return;
    if (item.url) URL.revokeObjectURL(item.url);
    item.node.remove();
  }

  destroy() {
    this.closed = true;
    this.picker.removeEventListener("change", this.onPick);
    for (const item of this.items) this.drop(item);
    this.update();
  }
}
