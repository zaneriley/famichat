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
  constructor(root, delivery) {
    this.delivery = delivery;
    this.byId = new Map();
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

  add(file, record) {
    const node = this.panel
      .querySelector("template")
      .content.firstElementChild.cloneNode(true);
    const item = { node, file, caption: "", state: "staged", ...record };
    if (record) this.byId.set(item.cid, item);
    const name = node.querySelector("[data-file-name]");
    name.textContent = safeName(file.name) || this.panel.dataset.fallback;
    node.querySelector("[data-file-size]").textContent = sizeText(file.size);
    const remove = node.querySelector("[data-file-remove]");
    const retry = node.querySelector("[data-file-retry]");
    name.id = `file-name-${++this.serial}`;
    for (const button of [remove, retry])
      button.setAttribute("aria-describedby", name.id);
    remove.onclick = async () => {
      if (item.state === "sending" || remove.disabled) return;
      // Return the caption within the gesture. A slow storage operation
      // must never move focus or change a draft after the person types.
      if (item.caption && item.state !== "partial" && !this.input.value) {
        this.input.value = item.caption;
        item.caption = "";
        node.querySelector("[data-file-caption]").textContent = "";
      }
      this.input.focus({ preventScroll: true });
      if (item.cid) {
        remove.disabled = true;
        retry.disabled = true;
        const removed = await this.delivery.remove(item);
        if (this.closed) return;
        if (!removed) {
          remove.disabled = false;
          return;
        }
      }
      this.drop(item);
      this.update();
    };
    retry.onclick = () => {
      item.state = "queued";
      this.input.focus({ preventScroll: true });
      this.update();
      this.delivery.enqueue(item, true);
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
    for (const item of batch) {
      item.state = "queued";
      item.cid = this.delivery.newId();
      this.byId.set(item.cid, item);
      this.delivery.enqueue(item, false);
    }
    this.update();
    return true;
  }

  restore(records) {
    const entries = [];
    for (const record of records) {
      if (this.byId.has(record.cid)) continue;
      this.add(record.file, record);
      entries.push({
        cid: record.cid,
        at: record.at,
        file: {},
        status: record.state === "queued" ? "queued" : "failed",
        reason: record.state,
      });
    }
    this.update();
    return entries;
  }

  // Only the Rust outbox grants a turn. A reconnect can grant the same
  // turn again while the original transfer is still running.
  async transfer(item) {
    if (item.state === "sending" || this.closed) return;
    if (item.state !== "queued") {
      this.delivery.failed(item);
      return;
    }
    item.state = "sending";
    this.update();
    let announced = false;
    try {
      await this.delivery.send(item, () => {
        announced = true;
      });
    } catch (error) {
      if (this.closed) return;
      item.state = announced
        ? "partial"
        : refusals.has(error?.code)
          ? error.code
          : "failed";
      this.update();
      this.delivery.failed(item);
      return;
    }
    if (this.closed) return;
    this.delivery.done(item);
    this.drop(item);
    this.update();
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
    this.byId.delete(item.cid);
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
