import { Socket } from "phoenix";
import { AttachmentQueue } from "../attachment_queue";
import {
  appendSaveLink,
  isMovie,
  render,
  renderMovie,
  renderWaiting,
  updateCaption,
} from "../attachments";
import { chatDraft } from "../chat_draft";
import { chatProgress } from "../chat_progress";
import { contactDialog } from "../contact_check";
import { deviceLink } from "../device_link";
import { dictation } from "../dictation";
import { startEncryptedChat } from "../encrypted_chat";
import { MessageMotion } from "../message_motion";
import { MessageView } from "../message_view";
import { initialState, isReady, ready, step } from "../outbox";
import { PhotoGallery } from "../photo_gallery";

/**
 * MessageChannelHook - connects the chat page to the Phoenix MessageChannel.
 *
 * Send path: the hook reads the text from the input when the form is
 * submitted, puts it in the outbox (`../outbox.js`), and gives it to the
 * client core with a client message id. The core encrypts it and posts it to
 * the log. No "sent" in time means the hook gives the same id again, so a
 * message is never lost and never stored twice. The LiveView and the channel
 * are not in the send path: the channel takes no text.
 *
 * Receive path: the channel pushes `new_msg` with a new log row (its
 * ciphertext, no text); the hook gives the row to the core and tells the
 * LiveView, which reads the log and shows messages in `message_seq` order.
 *
 * Encryption: the text goes to the client core of this device
 * (`../encrypted_chat.js`), never to the channel. The LiveView shows each
 * encrypted message without text; the hook fills the text that this device
 * opened. A push on the channel only says that the log has more rows.
 */

const TICK_MS = 10_000;

// The inline copy (a small JPEG inside the message) is drawn as a picture.
const INLINE = { mime: "image/jpeg" };
const partsOf = (a) =>
  `${a.display ? "d" : ""}${a.blob ? "f" : ""}${a.pieces?.length ?? ""}`;
const base64Bytes = (text) =>
  Uint8Array.from(atob(text), (c) => c.charCodeAt(0));

const SEND_TIMEOUT_MS = 10_000;
const STORAGE_PREFIX = "famichat:outbox";

// crypto.randomUUID needs a secure context. A home server on plain HTTP is
// not one, and crypto.getRandomValues works there.
export function newClientMessageId() {
  if (typeof crypto.randomUUID === "function") return crypto.randomUUID();

  const bytes = crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = [...bytes].map((byte) => byte.toString(16).padStart(2, "0"));
  return [
    hex.slice(0, 4).join(""),
    hex.slice(4, 6).join(""),
    hex.slice(6, 8).join(""),
    hex.slice(8, 10).join(""),
    hex.slice(10, 16).join(""),
  ].join("-");
}

// A failed visual update must not cancel an accepted delivery or interrupt
// processing the next event in a restored queue. Never log the message.
function present(draw) {
  try {
    draw();
  } catch {
    console.error("[MessageChannel] Could not update message presentation");
  }
}

const MessageChannelHook = {
  mounted() {
    this.conversationType = this.el.dataset.conversationType || "direct";
    this.conversationId = this.el.dataset.conversationId || "";
    this.userId = this.el.dataset.userId || "";
    this.deviceId = this.el.dataset.deviceId || "";

    this.socket = null;
    this.channel = null;
    this.channelToken = null;
    this.connected = false;
    this.seenMessageIds = new Set();
    this.pendingArrivals = new Set();
    this.outbox = initialState();
    present(() => {
      this.motion = new MessageMotion(this.el);
    });
    this.contacts = contactDialog(this.el, () => this.secure);
    this.linking = deviceLink(
      this.el,
      async (code) => (await this.secure).approve(code),
      () => this.refreshLink(),
      (message) =>
        new Promise((resolve) => this.tell("device-link", message, resolve)),
      async () => (await this.secure).linkIdentity(),
    );
    this.handleEvent("device-link-changed", () => this.linking?.changed?.());
    this.waiting = [];
    this.outboxFailed = false;
    ready.then(
      () => this.flushWaiting(),
      () => this.outboxDidNotLoad(),
    );

    // The token arrives over the LiveView WebSocket. It is never in the DOM.
    this.handleEvent("connect_channel", ({ channel_token }) => {
      if (!channel_token) {
        this.tell("socket_error", { reason: "missing_channel_token" });
        return;
      }
      this.connect(channel_token);
    });
    this.handleEvent("disconnect_channel", () => this.disconnect());
    // Other pages (the developer test page) ask the hook to send a text.
    this.handleEvent("send_message", ({ body }) => this.submitText(body));

    if (history.state?.renewing)
      history.replaceState({ ...history.state, renewing: false }, "");
    this.draft = chatDraft(this.el);
    this.onPageHide = (event) => {
      if (event.persisted) this.el.hidden = true;
    };
    window.addEventListener("pagehide", this.onPageHide);
    this.voice = dictation(this.el);
    this.mountFiles();
    // Keep the keyboard open when jumping or sending mid-draft. Tab and keyboard
    // activation still give the button normal focus.
    this.keepTyping = (event) => {
      if (
        event.button === 0 &&
        event.target.closest("#send-message-button, #chat-latest") &&
        this.el.ownerDocument.activeElement ===
          this.el.querySelector("#message-input")
      )
        event.preventDefault();
    };
    this.el.addEventListener("mousedown", this.keepTyping);
    this.onSubmit = (event) => {
      if (event.target.id !== "message-form") return;
      // The hook owns this form. The LiveView must not also handle it.
      event.preventDefault();
      event.stopPropagation();

      if (this.contacts?.paused() || this.voice?.blocksSubmit()) return;
      const input = event.target.querySelector("#message-input");
      if (!input) return;
      // Rule 1 of the outbox: read the text from the input itself, now.
      const text = input.value;
      if (this.outboxFailed) {
        this.tell("socket_error", { reason: "outbox_unavailable" });
        return;
      }
      const sentFiles = this.files?.submit(text.trim());
      if (!sentFiles && !text.trim()) return;
      if (!sentFiles) this.submitText(text);
      input.value = "";
      present(() => this.voice?.clearReview());
      this.el
        .querySelector("#messages-scroll-container")
        ?.dispatchEvent(new Event("chat:latest"));
    };
    this.el.addEventListener("submit", this.onSubmit, true);

    this.onEnter = (event) => {
      if (
        event.target.id !== "message-input" ||
        event.key !== "Enter" ||
        event.shiftKey ||
        event.isComposing ||
        event.keyCode === 229
      )
        return;
      event.preventDefault();
      event.target.form.requestSubmit();
    };
    this.el.addEventListener("keydown", this.onEnter);

    this.onClick = (event) => {
      const button = event.target.closest("[data-outbox-action]");
      if (!button) return;
      const entry = button.closest("[data-client-id]");
      if (!entry) return;
      this.dispatch({
        type: button.dataset.outboxAction,
        cid: entry.dataset.clientId,
      });
    };
    this.el.addEventListener("click", this.onClick);

    // An entry leaves the outbox when the server list shows it.
    const list = this.el.querySelector("#messages-list");
    if (list && typeof MutationObserver === "function") {
      this.listObserver = new MutationObserver((changes) => {
        let mounted;
        for (const change of changes) {
          for (const row of change.removedNodes) {
            const slot = row.querySelector?.("[data-encrypted-seq]");
            if (!slot || list.contains(slot)) continue;
            this.progress?.forget(slot);
            this.runs?.delete(slot);
            const seq = Number(slot.dataset.encryptedSeq);
            // One scan even if a history page is removed in a single patch.
            mounted ??= new Set(
              Array.from(
                list.querySelectorAll("[data-encrypted-seq]"),
                (node) => Number(node.dataset.encryptedSeq),
              ),
            );
            if (!mounted.has(seq)) this.messages?.forget(seq);
          }
        }
        this.fillAll();
      });
      this.listObserver.observe(list, { childList: true });
    }

    // Without storage (blocked, or full) unsent text lives only in this
    // page. Say so, and ask before the page closes while text is unsent.
    this.storageOff = !storageWorks(() => window.localStorage);
    this.showStorageNotice();
    this.onBeforeUnload = (event) => {
      if (
        !this.fileWrites &&
        !mustWarnBeforeLeaving(this.outbox, this.storageOff)
      )
        return;
      event.preventDefault();
      event.returnValue = "";
    };
    window.addEventListener("beforeunload", this.onBeforeUnload);

    // A hidden tab can miss live updates. Read the log when it comes back.
    this.onVisible = () => {
      if (document.visibilityState === "visible") this.tell("catch_up", {});
    };
    document.addEventListener("visibilitychange", this.onVisible);

    this.startEncryption();
    this.restoreOutbox();
  },

  // -- Encryption -------------------------------------------------------------

  // The client core of this device for this conversation. If it cannot start,
  // nothing is sent: the text stays in the outbox. There is no plain fallback.
  startEncryption() {
    this.progress?.destroy();
    if (!this.conversationId || !this.deviceId) return;
    const conversationId = this.conversationId;
    this.onlyDevice = false;
    const secure = startEncryptedChat({
      conversationId,
      deviceId: this.deviceId,
      userId: this.userId,
      pair: this.linking?.pair,
      otherTab: this.linking?.otherTab,
      waitingForOwner: this.linking?.waitingForOwner,
      missingKeys: this.linking?.missingKeys,
      waiting: this.linking?.waiting,
      enrolled: this.linking?.enrolled,
      unavailable: this.linking?.warn,
      contactState: (paused, onlyDevice) => {
        if (this.secure !== secure) return;
        this.linking?.enrolled();
        this.contacts?.update(paused);
        if (this.onlyDevice === onlyDevice) return;
        this.onlyDevice = onlyDevice;
        for (const node of this.el.querySelectorAll(
          "#outbox [data-client-id]",
        )) {
          this.updateOutboxStatus(node);
        }
      },
      admitted: () => this.linking?.admitted(),
      unverified: () => this.linking?.warn(),
      // Unlike fire-and-forget notifications, the core needs a rejection
      // on disconnect. A lost callback would block every tab's queue.
      askToken: async () => {
        const reply = await this.pushEvent("api-token", {});
        if (!reply?.access_token) throw new Error("no access token");
        return reply.access_token;
      },
      fill: (seq, text) => {
        if (this.secure !== secure) return;
        this.progress?.refresh();
        this.fillText(seq, text);
      },
      saved: () => {
        if (this.secure === secure) this.progress?.refresh();
      },
      sent: (cid) => {
        if (this.secure === secure) this.dispatch({ type: "ack", cid });
      },
      rejected: (cid, reason) => {
        if (this.secure === secure)
          this.dispatch({ type: "reject", cid, reason });
      },
      stopped: (report) =>
        this.tell("socket_error", { reason: `core_${report}` }),
    });
    this.secure = secure;
    this.progress = chatProgress(this.el, async (seqs) =>
      (await secure).evidence(seqs),
    );
    secure.then(
      () => {
        if (this.secure === secure) this.fillAll();
      },
      (error) => {
        if (this.secure !== secure) return;
        this.linking?.warn();
        console.error("[MessageChannel] Encryption did not start:", error);
        this.tell("socket_error", { reason: "encryption_unavailable" });
      },
    );
    this.tickTimer = setInterval(() => {
      this.secure.then((chat) => chat.tick()).catch(() => {});
    }, TICK_MS);
  },

  // A roster change is not pushed. Give both browsers a short head
  // start, then leave retries to the ordinary ten-second sync.
  refreshLink() {
    clearTimeout(this.linkTimer);
    const secure = this.secure;
    const waiting = this.el.dataset.entry === "waiting";
    const check = (delay) => {
      this.linkTimer = setTimeout(() => {
        if (!secure || secure !== this.secure) return;
        if (waiting && this.el.dataset.entry !== "waiting") return;
        if (document.visibilityState === "visible")
          secure.then((chat) => chat.tick()).catch(() => {});
        if (delay < 4000) check(delay * 2);
      }, delay);
    };
    check(1000);
  },

  fillText(seq, value) {
    const slot = this.el.querySelector(`[data-encrypted-seq="${Number(seq)}"]`);
    if (slot) this.fillSlot(slot, value);
  },

  fillSlot(slot, value) {
    const seq = Number(slot.dataset.encryptedSeq);
    const id = slot.closest("[data-client-id]")?.dataset.clientId;
    this.messages ??= new MessageView();
    const previous = this.messages.get(seq);
    const next = this.messages.apply(seq, id, value);
    const first = !slot.dataset.filled;
    // LiveView may replace the DOM node without changing the message.
    const message = next ?? (first && previous?.id === id ? previous : null);
    if (!message) return;
    const live = first && this.pendingArrivals?.delete(seq);
    if (first) slot.dataset.filled = "1";
    if (message.hidden) {
      const item = slot.closest("#messages-list > *");
      if (item) item.hidden = true;
      return;
    }
    if (message.attachment) {
      const file = message.attachment;
      if (
        first ||
        !previous?.attachment ||
        partsOf(previous.attachment) !== partsOf(file)
      )
        this.showAttachment(slot, { ...file, caption: message.text }, first);
      if (!first && message.text !== previous?.text) {
        // The currently loading copy must also use the latest caption.
        const loading = this.runs?.get(slot);
        if (loading) loading.caption = message.text;
        updateCaption(slot, message.text);
      }
    } else if (first || previous?.text !== message.text) {
      slot.textContent = message.text;
    }
    if (!first) return;
    this.progress?.watch(slot);
    this.messageVisible(slot, live);
    if (this.outbox?.entries.length) this.settleShown();
  },

  eraseMessage(payload) {
    const seq = payload.message_seq;
    if (!Number.isSafeInteger(seq) || seq < 1) return;
    const slot = this.el.querySelector(`[data-encrypted-seq="${seq}"]`);
    const id = slot?.closest("[data-client-id]")?.dataset.clientId;
    if (id && payload.client_message_id && id !== payload.client_message_id)
      return;
    this.messages ??= new MessageView();
    this.messages.erase(seq);
    if (slot) this.progress?.forget(slot);
    this.progress?.refresh();
    this.pendingArrivals?.delete(seq);
    if (slot) {
      this.runs?.delete(slot);
      slot.replaceChildren();
      delete slot.dataset.filled;
      delete slot.dataset.parts;
    }
    this.tell("entry_erased", payload);
  },

  messageVisible(slot, live) {
    // The first visible fill is a conversation event. Animation may be
    // disabled, reset by a theme change, or unavailable altogether.
    if (live && slot.closest("[data-side]")?.dataset.side === "incoming")
      this.el
        .querySelector("#messages-scroll-container")
        ?.dispatchEvent(new Event("chat:incoming"));
    present(() => this.motion?.filled(slot));
  },

  // The blur at once, then the inline copy, then the display copy (or the
  // file), then the file: each as soon as this device has it. A later call
  // (more parts) takes over from an earlier one.
  showAttachment(slot, attachment, first) {
    slot.dataset.parts = partsOf(attachment);
    if (!this.runs) this.runs = new WeakMap();
    this.runs.set(slot, attachment);
    const secure = this.secure;
    const current = () =>
      this.secure === secure &&
      this.runs.get(slot) === attachment &&
      this.el.contains(slot);
    const show = (bytes, copy, original = null) => {
      if (!current()) return false;
      const as =
        copy === "inline" ? { ...attachment, display: INLINE } : attachment;
      render(slot, as, bytes, this.objectUrl, original);
      const img = slot.querySelector("img[data-attachment-picture]");
      if (img) img.dataset.copy = copy;
      return true;
    };
    if (first) renderWaiting(slot, attachment);
    let drawn = false;
    this.secure
      .then(async (chat) => {
        if (first) {
          const blur = await chat.blur(attachment.preview);
          if (!current()) return;
          if (blur && !drawn) renderWaiting(slot, attachment, blur);
        }
        if (attachment.inline && !attachment.display && !attachment.blob)
          drawn = show(base64Bytes(attachment.inline), "inline");
        const part =
          attachment.display ?? (attachment.blob ? attachment : null);
        if (!part) return;
        // A movie plays while it downloads (video loop V4): its display
        // copy when it has one (V5), else the file. The save link comes
        // when the whole file is here and checked. A movie this browser
        // cannot play falls back to the link.
        if (isMovie(attachment.mime) && chat.play) {
          await this.showMovie(slot, attachment, part, current, chat);
          drawn = true;
          return;
        }
        const shown = await chat.file(part);
        if (!current()) return;
        drawn = show(shown, attachment.display ? "display" : "file");
        slot.dataset.fileShown = "1";
        if (attachment.display && attachment.blob) {
          const original = await chat.file(attachment);
          if (show(shown, "display", original))
            slot.dataset.originalShown = "1";
        }
      })
      .catch((error) => {
        if (!current()) return;
        console.error("[MessageChannel] File did not open:", error);
        slot.dataset.fileFailed = "1";
      });
  },

  // A movie: plays `part` (the display copy or the file). A later call for
  // the same slot (a piece or the file came) keeps the video that already
  // plays.
  async showMovie(slot, attachment, part, current, chat) {
    const playing = slot.querySelector("video.ac-attachment-movie");
    let video = playing?.dataset.blob === part.blob ? playing : null;
    // A display copy comes in pieces (video loop V7): each call tells the
    // player of the pieces that came.
    const copy = part !== attachment;
    const chain = copy ? await chat.playCopy(attachment) : null;
    const src = copy ? chain?.url : video ? null : await chat.play(part);
    if (!video) {
      if (src && current()) {
        video = renderMovie(slot, attachment, src, this.objectUrl, {
          managed: chain?.managed,
        });
        video.dataset.blob = part.blob;
        video.addEventListener("error", () => {
          video.dataset.failed = "1";
        });
      }
    }
    if (video && chain?.whole && !chain.stream && current())
      this.wholeMovie(video, chain.url);
    if (!attachment.blob) return;
    const bytes = await chat.file(attachment);
    if (!current()) return;
    slot.dataset.fileShown = "1";
    if (video && !video.dataset.failed) {
      if (!slot.querySelector("a.ac-attachment-file"))
        appendSaveLink(slot, attachment, bytes, this.objectUrl);
      return;
    }
    render(slot, attachment, bytes, this.objectUrl);
  },

  // A copy that plays from its stream of pieces has no known end, so the
  // browser cannot jump in it. When the last piece is known, a second
  // player reads the same movie by position (jumps work there), goes to
  // the time of the first one and takes its place.
  wholeMovie(video, url) {
    if (video.dataset.whole) return;
    video.dataset.whole = "1";
    const next = video.cloneNode(false);
    next.src = `${url}?whole`;
    next.muted = video.muted;
    next.volume = video.volume;
    let tries = 0;
    const doc = video.ownerDocument;
    // Taking a player out of the page ends its full screen and its
    // picture-in-picture (found on the Mac Studio): wait until the person
    // leaves those, then look for the place again.
    const shown = () =>
      doc.fullscreenElement === video || doc.pictureInPictureElement === video;
    const again = () => {
      if (shown()) return;
      doc.removeEventListener("fullscreenchange", again);
      video.removeEventListener("leavepictureinpicture", again);
      tries = 0;
      next.currentTime = video.currentTime;
    };
    const swap = () => {
      if (!video.isConnected) return;
      if (shown()) {
        doc.addEventListener("fullscreenchange", again);
        video.addEventListener("leavepictureinpicture", again);
        return;
      }
      const playing = !video.paused && !video.ended;
      // The first player moved on while this one looked for its place.
      if (playing && Math.abs(next.currentTime - video.currentTime) > 0.25) {
        if (tries++ < 3) {
          next.currentTime = video.currentTime + 0.1;
          return;
        }
      }
      next.removeEventListener("seeked", swap);
      next.addEventListener("error", () => {
        next.dataset.failed = "1";
      });
      next.muted = video.muted;
      next.volume = video.volume;
      next.playbackRate = video.playbackRate;
      video.replaceWith(next);
      if (playing) next.play().catch(() => {});
      video.removeAttribute("src");
      video.load();
    };
    next.addEventListener("seeked", swap);
    next.addEventListener(
      "loadedmetadata",
      () => {
        next.currentTime = video.currentTime;
      },
      { once: true },
    );
  },

  // Object URLs live while the page lives; the page has few files.
  objectUrl(bytes, type) {
    return URL.createObjectURL(new Blob([bytes], { type }));
  },

  // The LiveView added rows: fill each empty slot from this device's store.
  fillAll() {
    const secure = this.secure;
    if (!secure) return;
    const slots = this.el.querySelectorAll(
      "[data-encrypted-seq]:not([data-filled])",
    );
    secure
      .then(async (chat) => {
        for (const slot of slots) {
          if (this.secure !== secure) return;
          if (slot.dataset.filled) continue;
          const seq = Number(slot.dataset.encryptedSeq);
          if (this.messages?.get(seq) === null) continue;
          const value = await chat.text(seq);
          if (this.secure !== secure) return;
          if (
            this.el.contains(slot) &&
            Number(slot.dataset.encryptedSeq) === seq
          )
            this.fillSlot(slot, value);
        }
      })
      .catch(() => {});
  },

  mountFiles() {
    this.gallery?.destroy();
    this.files?.destroy();
    if (!this.el?.querySelector("#attach-status")) return;
    const dispatch = (event) => {
      if (this.files === files && !files.closed) this.dispatch(event);
    };
    // Serialize changes to the same transfer across tabs when possible.
    const locked = (cid, work) =>
      navigator.locks
        ? navigator.locks.request(`famichat-upload:${cid}`, work)
        : work();
    const persist = (item, work) => {
      const secure = this.secure;
      this.fileWrites = (this.fileWrites ?? 0) + 1;
      item.saved = Promise.resolve(item.saved)
        .then(async () => {
          const chat = await secure;
          return locked(item.cid, () => work(chat));
        })
        .then(() => true)
        .catch(() => {
          this.storageUnavailable();
          return false;
        })
        .finally(() => {
          this.fileWrites--;
        });
      return item.saved;
    };
    const save = (item, initial = false) => {
      const { cid, at, file, caption, state } = item;
      persist(item, async (chat) => {
        await chat.savePending(
          { cid, at, file, caption, state },
          !initial && !item.volatile,
        );
        item.volatile = false;
      }).then((saved) => {
        if (initial && !saved) item.volatile = true;
      });
    };
    const files = new AttachmentQueue(this.el, {
      newId: newClientMessageId,
      enqueue: (item, retry) => {
        if (!retry) item.at = this.submitTime();
        save(item, !retry);
        dispatch(
          retry
            ? { type: "retry", cid: item.cid }
            : {
                type: "submit",
                file: {},
                cid: item.cid,
                at: item.at,
              },
        );
      },
      send: async (item, announced) => {
        const chat = await this.secure;
        await item.saved;
        // A reopened tab may see a transfer already in progress in another
        // tab. Only one may seal it or create the follow-up ids.
        const transfer = async () => {
          if (files.closed) return;
          if (!item.volatile) {
            const saved = await chat.pendingFile(item.cid);
            if (!saved) return;
            if (saved.state !== "queued") throw new Error("Transfer failed");
          }
          await chat.sendFile(item.cid, item.file, item.caption, () => {
            announced();
            if (this.files === files)
              present(() => this.motion?.submitting(item.cid));
          });
          await chat
            .removePending(item.cid)
            .catch(() => this.storageUnavailable());
        };
        await locked(item.cid, transfer);
      },
      done: (item) => {
        dispatch({ type: "uploaded", cid: item.cid });
      },
      failed: (item) => {
        save(item);
        dispatch({ type: "filefailed", cid: item.cid, reason: item.state });
      },
      remove: (item) => {
        // Stop local delivery immediately, including submissions waiting for
        // startup. Only dismiss the card once the durable record is gone.
        this.waiting = this.waiting.filter((event) => event.cid !== item.cid);
        dispatch({ type: "cancelfile", cid: item.cid });
        return persist(item, (chat) => chat.removePending(item.cid));
      },
    });
    this.files = files;
    this.gallery = new PhotoGallery(this.el);
  },

  storageUnavailable() {
    this.storageOff = true;
    this.showStorageNotice();
  },

  submitTime() {
    this.lastSubmit = Math.max(Date.now(), (this.lastSubmit ?? 0) + 1);
    return this.lastSubmit;
  },

  async restoreOutbox() {
    const files = this.files;
    const entries = this.loadStoredEntries();
    this.restoring = true;
    if (files && this.secure) {
      try {
        const records = await (await this.secure).pendingFiles();
        if (files.closed) return;
        entries.push(...files.restore(records));
      } catch {
        this.storageUnavailable();
      }
    }
    if (files?.closed) return;
    this.restoring = false;
    entries.sort((a, b) => (a.at || 0) - (b.at || 0));
    this.lastSubmit = Math.max(this.lastSubmit ?? 0, entries.at(-1)?.at ?? 0);
    if (this.outboxFailed) return;
    this.waiting.unshift({ type: "restore", entries });
    this.flushWaiting();
  },

  flushWaiting() {
    if (this.restoring || !isReady() || this.outboxFailed) return;
    const waiting = this.waiting;
    this.waiting = [];
    for (const event of waiting) this.dispatch(event);
  },

  showStorageNotice() {
    const notice = this.el.querySelector("#outbox-storage-off");
    if (notice) notice.hidden = !this.storageOff;
  },

  // -- Outbox ---------------------------------------------------------------

  submitText(text) {
    if (typeof text !== "string" || text.trim() === "") return;
    this.dispatch({
      type: "submit",
      cid: newClientMessageId(),
      body: text.trim(),
      at: this.submitTime(),
    });
  },

  // The browser could not load the outbox. Never hold a text out of sight:
  // put the texts that waited back in the box and tell the page.
  outboxDidNotLoad() {
    this.outboxFailed = true;
    const texts = this.waiting
      .filter((event) => event.type === "submit" && "body" in event)
      .map((event) => event.body);
    this.waiting = [];
    const input = this.el.querySelector("#message-input");
    if (input && texts.length > 0) {
      input.value = [...texts, input.value].filter(Boolean).join(" ");
    }
    this.tell("socket_error", { reason: "outbox_unavailable" });
  },

  // The outbox is WebAssembly and loads in a few milliseconds. An event that
  // comes before that waits here, in order. No event is lost.
  dispatch(event) {
    if (this.outboxFailed) return;
    if (this.restoring || !isReady()) {
      this.waiting.push(event);
      return;
    }
    const { state, effects, stored } = step(this.outbox, event);
    this.outbox = state;
    // File objects, captions and their queue positions live together in
    // IndexedDB. Never restore a filename as a text-only submission.
    this.saveStoredEntries(stored);
    for (const effect of effects) {
      if (effect.type === "send") this.sendEntry(effect);
      if (effect.type === "upload") {
        const file = this.files?.byId.get(effect.cid);
        if (file) this.files.transfer(file);
        else
          this.dispatch({
            type: "filefailed",
            cid: effect.cid,
            reason: "missing",
          });
      }
    }
    if (event.type === "submit" && "body" in event)
      present(() => this.motion?.submitting(event.cid));
    present(() => this.renderOutbox());
    this.settleShown();

    // Joining a family can create a newer direct chat. Keep a reload on
    // the thread that owns this outbox, even after the first delivery.
    if (
      this.conversationType === "family" &&
      (event.type === "submit" || event.type === "restore") &&
      this.outbox.entries.length
    ) {
      const url = new URL(window.location.href);
      if (url.searchParams.get("chat") !== "family") {
        url.searchParams.set("chat", "family");
        window.history.replaceState(window.history.state, "", url);
      }
    }
  },

  // The core keeps the text until the log has it; a repeat is safe. No
  // "sent" in time: the outbox asks again. Without a core nothing is sent:
  // there is no plain path, so the text waits in the outbox.
  sendEntry({ cid, body }) {
    const secure = this.secure;
    if (!secure) {
      this.dispatch({ type: "offline" });
      return;
    }
    secure.then((chat) => chat.send(cid, body)).catch(() => {});
    setTimeout(() => {
      if (this.secure === secure) this.dispatch({ type: "timeout", cid });
    }, SEND_TIMEOUT_MS);
  },

  // The server list marks each message with its client message id.
  settleShown() {
    const list = this.el.querySelector("#messages-list");
    if (!list) return;

    for (const entry of this.outbox.entries) {
      if (!("body" in entry)) continue;
      if (
        list.querySelector(
          `[data-side="outgoing"][data-client-id="${CSS.escape(entry.cid)}"] [data-filled]`,
        )
      ) {
        this.dispatch({ type: "shown", cid: entry.cid });
        return;
      }
    }
  },

  updateOutboxStatus(node) {
    const state = node.dataset.sendState;
    const label = state === "pending" && this.onlyDevice ? "waiting" : state;
    for (const part of node.querySelectorAll("[data-outbox-when]")) {
      part.hidden = part.dataset.outboxWhen !== label;
    }
  },

  renderOutbox() {
    const container = this.el.querySelector("#outbox");
    const template = this.el.querySelector("#outbox-entry-template");
    if (!container || !template) return;

    // Entries are appended in submission order. An ack or a reconnect
    // must not replace a focused button or restart an entrance animation.
    const remaining = new Map(
      Array.from(container.children, (node) => [node.dataset.clientId, node]),
    );
    for (const entry of this.outbox.entries) {
      if (!("body" in entry)) continue;
      const state = entry.status === "failed" ? "failed" : "pending";
      const current = remaining.get(entry.cid);
      remaining.delete(entry.cid);
      if (current?.dataset.sendState === state) continue;
      const node =
        current ?? template.content.firstElementChild.cloneNode(true);
      node.dataset.sendState = state;
      this.updateOutboxStatus(node);
      if (!current) {
        node.dataset.clientId = entry.cid;
        node.querySelector("[data-outbox-body]").textContent = entry.body;
        container.append(node);
        present(() => this.motion?.pending(node));
      }
    }
    for (const node of remaining.values()) node.remove();
  },

  // Each entry has its own storage key, so two tabs of one person cannot
  // overwrite each other's entries.
  storagePrefix() {
    return `${STORAGE_PREFIX}:${this.userId}:${this.conversationId}:`;
  },

  loadStoredEntries() {
    try {
      const prefix = this.storagePrefix();
      const entries = [];
      for (let i = 0; i < window.localStorage.length; i += 1) {
        const key = window.localStorage.key(i);
        if (!key?.startsWith(prefix)) continue;
        const entry = JSON.parse(window.localStorage.getItem(key));
        if (entry && typeof entry.body === "string") {
          const { body, at, status, reason } = entry;
          entries.push({
            body,
            at,
            status,
            reason,
            cid: key.slice(prefix.length),
          });
        }
      }
      return entries.sort((a, b) => (a.at || 0) - (b.at || 0));
    } catch (_error) {
      return [];
    }
  },

  saveStoredEntries(stored) {
    try {
      const prefix = this.storagePrefix();
      const keep = new Map(stored.map((entry) => [prefix + entry.cid, entry]));
      for (const key of this.storedKeys || []) {
        if (!keep.has(key)) window.localStorage.removeItem(key);
      }
      for (const [key, { body, at, status, reason }] of keep) {
        const value = JSON.stringify({ body, at, status, reason });
        if (window.localStorage.getItem(key) !== value) {
          window.localStorage.setItem(key, value);
        }
      }
      this.storedKeys = new Set(keep.keys());
    } catch (_error) {
      // Storage is off or full. The outbox then lives only in this page.
      if (!this.storageOff) {
        this.storageOff = true;
        this.showStorageNotice();
      }
    }
  },

  // -- Connection -----------------------------------------------------------

  connect(channelToken) {
    try {
      // A new token replaces the old connection. Never keep two.
      this.teardown();
      this.channelToken = channelToken;

      // The token lives for one minute. `params` is a function so that each
      // reconnect uses the newest token the LiveView gave us.
      const socket = new Socket("/socket", {
        params: () => ({ token: this.channelToken }),
      });
      this.socket = socket;
      socket.connect();

      socket.onError(() => {
        if (this.socket === socket) this.connectionLost();
      });
      socket.onClose(() => {
        if (this.socket === socket) this.connectionLost();
      });

      const topic = this.topicFor(this.conversationType, this.conversationId);
      const channel = socket.channel(topic, {});
      this.channel = channel;

      channel.onError(() => {
        if (this.channel === channel) this.connectionLost();
      });

      channel
        .join()
        .receive("ok", () => {
          if (this.channel !== channel) return;
          this.connected = true;
          this.progress?.connect(channel);

          this.tell("channel_joined", { topic });
          this.dispatch({ type: "online" });
        })
        .receive("error", (response) => {
          if (this.channel !== channel) return;
          this.tell("join_error", {
            reason: response.reason || "unknown_error",
          });
        });

      channel.on("progress_changed", () => {
        if (this.channel === channel) this.progress?.refresh();
      });

      channel.on("new_msg", (payload) => {
        if (this.channel === channel) this.receiveMessage(payload);
      });

      // A message was unsent (MSG-09). The LiveView shows its tombstone.
      channel.on("entry_erased", (payload) => {
        if (channel === this.channel) this.eraseMessage(payload);
      });

      channel.on("security_state", (payload) => {
        if (this.channel !== channel) return;
        this.tell("security_state_update", {
          reason: payload.reason || "unknown",
          action: payload.action || null,
        });
      });
    } catch (error) {
      console.error("[MessageChannel] Error during connect:", error);
      this.tell("socket_error", { reason: "initialization_error" });
    }
  },

  // The connection dropped. Phoenix reconnects by itself. Queue what was in
  // flight and get a fresh token for the reconnect.
  connectionLost() {
    this.progress?.connect(null);
    present(() => this.motion?.reset());
    if (this.connected) {
      this.connected = false;
      this.dispatch({ type: "offline" });
      this.tell("channel_left", {});
    }
    const socket = this.socket;
    this.tell("channel-token", {}, (reply) => {
      if (this.socket === socket && reply?.channel_token)
        this.channelToken = reply.channel_token;
    });
  },

  // Push an event to the LiveView, if the LiveView is connected. When it is
  // not, it remounts on reconnect and reads its state from the server again.
  tell(event, payload, onReply) {
    if (this.liveSocket && !this.liveSocket.isConnected()) return;
    try {
      const result = this.pushEvent(event, payload, onReply);
      if (result && typeof result.catch === "function") result.catch(() => {});
    } catch (_error) {
      // The LiveView went away between the check and the push.
    }
  },

  receiveMessage(payload) {
    const messageId = payload.message_id;

    if (typeof messageId !== "string" || messageId.trim() === "") {
      this.tell("message_error", { reason: "invalid_message_payload" });
      return;
    }

    if (this.seenMessageIds.has(messageId)) return;
    this.seenMessageIds.add(messageId);
    if (
      payload.kind === "application" &&
      Number.isInteger(payload.message_seq)
    ) {
      this.pendingArrivals.add(payload.message_seq);
      present(() => this.motion?.receiving(payload.message_seq));
    }

    // Every row is encrypted or a change to the group. The push holds the
    // row, so the core opens it at once (a row it misses, it reads from the
    // log). The LiveView reads its frame (sender, time) from the log. The
    // server sends no text.
    const row = typeof payload.ciphertext === "string" ? payload : null;
    if (this.secure)
      this.secure
        .then((chat) => (row ? chat.row(row) : chat.pull()))
        .catch(() => {});
    if (Number.isInteger(payload.message_seq)) {
      this.tell("message_stored", { message_seq: payload.message_seq });
    }
    // ADR 016. A socket can update the chat after decryption. It never
    // owns a system banner, even if the browser previously granted permission.
    this.sendAcknowledgment(messageId, payload.message_seq);
  },

  // Drop the connection without a word to the LiveView.
  teardown() {
    this.progress?.connect(null);
    const { channel, socket } = this;
    this.channel = null;
    this.socket = null;
    this.connected = false;
    if (channel) channel.leave();
    if (socket) socket.disconnect();
  },

  disconnect() {
    const wasConnected = this.connected;
    this.teardown();
    this.dispatch({ type: "offline" });
    if (wasConnected) this.tell("channel_left", {});
  },

  updated() {
    const newType = this.el.dataset.conversationType || this.conversationType;
    const newId = this.el.dataset.conversationId || "";
    const newUserId = this.el.dataset.userId || "";
    const previousTopic = this.topicFor(
      this.conversationType,
      this.conversationId,
      this.userId,
    );
    const nextTopic = this.topicFor(newType, newId, newUserId);

    // Always sync latest params so a later connect() uses fresh values.
    this.conversationType = newType;
    this.conversationId = newId;
    this.userId = newUserId;

    // The conversation changed: a new client core session for it.
    if (nextTopic !== previousTopic) {
      // A joining or reconnecting channel can still deliver callbacks.
      const reconnect = this.connected || this.channel || this.socket;
      if (reconnect) this.disconnect();
      this.seenMessageIds.clear();
      this.voice?.destroy();
      this.draft?.leave();
      this.draft = chatDraft(this.el);
      this.voice = dictation(this.el);
      this.contacts?.reset();
      this.pendingArrivals?.clear();
      this.messages = undefined;
      present(() => this.motion?.reset());
      this.outbox = initialState();
      this.storedKeys = new Set();
      this.waiting = [];
      this.restoring = false;
      this.mountFiles?.();
      clearInterval(this.tickTimer);
      this.secure = null;
      this.startEncryption();
      this.restoreOutbox?.();
      if (reconnect) this.tell("connect-channel", {});
    }
  },

  reconnected() {
    this.linking?.changed?.();
  },

  disconnected() {
    this.linking?.disconnected?.();
    this.draft?.save();
  },

  destroyed() {
    window.removeEventListener("pagehide", this.onPageHide);
    this.progress?.destroy();
    this.progress = null;
    this.messages = undefined;
    this.secure = null;
    this.voice?.destroy();
    this.draft?.destroy();
    this.contacts?.destroy();
    clearTimeout(this.linkTimer);
    this.linking?.destroy();
    present(() => this.motion?.destroy());
    clearInterval(this.tickTimer);
    window.removeEventListener("beforeunload", this.onBeforeUnload);
    document.removeEventListener("visibilitychange", this.onVisible);
    this.el.removeEventListener("submit", this.onSubmit, true);
    this.el.removeEventListener("mousedown", this.keepTyping);
    this.gallery?.destroy();
    this.files?.destroy();
    this.el.removeEventListener("keydown", this.onEnter);
    this.el.removeEventListener("click", this.onClick);
    if (this.listObserver) this.listObserver.disconnect();
    this.teardown();
  },

  sendAcknowledgment(messageId, messageSeq) {
    if (!this.connected || !this.channel) return;

    const payload = Number.isInteger(messageSeq)
      ? { message_seq: messageSeq }
      : { message_id: messageId };

    this.channel.push("message_ack", payload).receive("error", (error) => {
      console.error("[MessageChannel] Failed to send acknowledgment", error);
    });
  },

  topicFor(type, id, userId = this.userId) {
    if (type === "self") {
      return userId ? `message:self:${userId}` : "message:self";
    }

    return `message:${type}:${id}`;
  },
};

/**
 * True when the storage can keep a value. A browser that blocks site data
 * throws already when the page reads `window.localStorage`, so the caller
 * passes a function that reads it.
 */
export function storageWorks(getStorage) {
  try {
    const storage = getStorage();
    const key = `${STORAGE_PREFIX}:probe`;
    storage.setItem(key, "1");
    storage.removeItem(key);
    return true;
  } catch (_error) {
    return false;
  }
}

/**
 * True when closing the page would lose text: storage is off and an entry is
 * not yet stored on the server. An acked entry is on the server.
 */
export function mustWarnBeforeLeaving(outbox, storageOff) {
  return storageOff && outbox.entries.some((entry) => entry.status !== "acked");
}

export default MessageChannelHook;
