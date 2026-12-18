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
    this.more = this.panel.querySelector("[data-file-more]");
    this.dialog = this.panel.querySelector("[data-file-dialog]");
    if (this.more) {
      this.row = this.list.parentElement;
      this.more.onclick = () => this.review();
      this.dialog.onclose = () => this.restoreRail();
      // PhotoSwipe needs the top layer free before it opens.
      this.dialog.onclick = (event) => {
        if (event.target.closest(".ac-review")) this.restoreRail();
      };
      this.resize = new ResizeObserver(() => this.fit());
      this.resize.observe(this.row);
    }
    this.onPick = () => {
      for (const file of this.picker.files) this.add(file);
      this.picker.value = "";
      this.update();
    };
    this.picker.addEventListener("change", this.onPick);
  }

  // Measure the rendered cards, including changes after image decoding or
  // text zoom. Only collapse drafts. Never put a failure behind a count.
  fit() {
    if (!this.more || this.dialog.open || this.closed) return;
    const items = Array.from(this.items);
    let hidden = 0;
    if (items.length && items.every((item) => item.state === "staged")) {
      const gap = Number.parseFloat(getComputedStyle(this.list).columnGap);
      // Transforms on entering cards must not affect the overflow count.
      const widths = items.map(({ node }) => node.offsetWidth);
      let needed = widths.reduce((sum, width) => sum + width + gap, -gap);
      const available = this.row.clientWidth;
      if (needed > available) {
        needed += this.more.offsetWidth + gap;
        while (hidden < items.length && needed > available)
          needed -= widths[hidden++] + gap;
      }
    }
    for (const [i, { node }] of items.entries())
      node.toggleAttribute("inert", i < hidden);
    this.more.toggleAttribute("inert", !hidden);
    const count = this.more.querySelector("[data-file-count]");
    const text = hidden ? `+${hidden}` : "";
    if (count.textContent !== text) count.textContent = text;
  }

  // One set of controls owns the files, even while reviewing overflow.
  review() {
    for (const { node } of this.items) node.removeAttribute("inert");
    this.dialog.append(this.list);
    this.dialog.showModal();
  }

  restoreRail() {
    if (this.list.parentElement === this.row) return;
    this.dialog.close();
    this.row.append(this.list);
    this.fit();
    if (!this.closed && this.more.hasAttribute("inert"))
      this.input.focus({ preventScroll: true });
  }

  add(file, record) {
    const node = this.panel
      .querySelector("template")
      .content.firstElementChild.cloneNode(true);
    const item = { node, file, caption: "", state: "staged", ...record };
    if (record) this.byId.set(item.cid, item);
    const name = node.querySelector("[data-file-name]");
    name.textContent = safeName(file.name) || this.panel.dataset.fallback;
    // Preserve the extension even when a narrow card truncates the name.
    const ext = name.textContent.match(/\.([a-z0-9]{1,5})$/i)?.[1];
    const size = sizeText(file.size);
    node.querySelector("[data-file-size]").textContent = ext
      ? `${ext.toUpperCase()} · ${size}`
      : size;
    const remove = node.querySelector("[data-file-remove]");
    const retry = node.querySelector("[data-file-retry]");
    name.id = `file-name-${++this.serial}`;
    const detail = node.querySelector("[data-file-detail]");
    if (detail) {
      detail.setAttribute("aria-describedby", name.id);
      detail.onclick = () => this.review();
    }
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
      if (!this.dialog?.open) this.input.focus({ preventScroll: true });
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
      if (this.dialog?.open)
        this.dialog.querySelector("button").focus({ preventScroll: true });
    };
    retry.onclick = () => {
      item.state = "queued";
      this.input.focus({ preventScroll: true });
      this.update();
      this.delivery.enqueue(item, true);
    };
    this.items.add(item);
    this.list.append(node);
    this.resize?.observe(node);
    this.makePreview(item).catch(() => node.removeAttribute("data-picture"));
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
    // Reserve space for the photo preview. Never decode until the signature
    // and pixel budget pass the same checks used for received media.
    node.setAttribute("data-picture", "");
    const header = new Uint8Array(await file.slice(0, 65536).arrayBuffer());
    if (
      !this.items.has(item) ||
      displayOf(file.type, header).kind !== "picture"
    ) {
      node.removeAttribute("data-picture");
      return;
    }
    const preview = node.ownerDocument.createElement("button");
    preview.type = "button";
    preview.className = "ac-review";
    preview.setAttribute("aria-haspopup", "dialog");
    const img = node.ownerDocument.createElement("img");
    img.alt = node.querySelector("[data-file-name]").textContent;
    img.loading = "lazy";
    img.decoding = "async";
    img.onerror = () => {
      preview.remove();
      node.removeAttribute("data-picture");
    };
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
    let state = "";
    for (const item of this.items) {
      const { node } = item;
      if (item.state !== "staged" && item.state !== "queued")
        state = item.state;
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
    this.panel.dataset.state = state;
    if (!this.items.size && this.dialog?.open) {
      this.restoreRail();
      this.input.focus({ preventScroll: true });
    }
    this.fit();
  }

  drop(item) {
    if (!this.items.delete(item)) return;
    this.byId.delete(item.cid);
    this.resize?.unobserve(item.node);
    if (item.url) URL.revokeObjectURL(item.url);
    item.node.remove();
  }

  destroy() {
    this.closed = true;
    this.resize?.disconnect();
    if (this.dialog?.open) this.restoreRail();
    this.picker.removeEventListener("change", this.onPick);
    for (const item of this.items) this.drop(item);
    this.update();
  }
}
