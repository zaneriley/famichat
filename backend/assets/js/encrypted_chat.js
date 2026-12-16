/**
 * The chat page's encrypted side: the client core of this browser's device
 * (`core_client.js`), the device API with a short-lived token, and the
 * texts this device has opened.
 *
 * MLS opens each message one time only. So the texts that the core shows
 * are kept on this device (IndexedDB, next to the core's save) and the page
 * shows them again from there. The server and the LiveView never get them.
 */

import {
  base64,
  blurOf,
  download,
  moviePicture,
  PICTURES,
  prepare,
  upload,
} from "./attachments";
import { openDevice } from "./core_client";
import { approveRequest, contactCheck } from "./device_trust";
import { pack, unpack, warm } from "./packing";
import * as player from "./player";
import { fileOpener, sealFile } from "./seal";

const DB_NAME = "famichat-device";
const DB_VERSION = 2;
const SAVES = "saves";
const TEXTS = "texts";
// The files this device opened, by blob id: the server erases a blob with
// its message (30 days at most), the device keeps the file.
const FILES = "files";

// Large files that this device received are kept in the browser's private
// file system for this site (media round M6), one file for each blob id:
// a segment goes to the disk when it is opened, so nothing of the file
// stays in memory. A name is a blob id only when it has these characters.
const DISK_FOLDER = "files";
// What the store holds under the blob id of a file that is on the disk.
// The proof that this device has a message's original is read from the
// store in one snapshot (`evidence`), so a file on the disk has its mark
// there. Without the mark, a received movie was never confirmed as
// delivered (found by main's delivery check after the merge).
const ON_DISK = { disk: true };
const isOnDisk = (value) =>
  value?.disk === true && !(value instanceof Uint8Array);
const DISK_NAME = /^[A-Za-z0-9_-]{1,128}$/;

async function diskFolder(storage, create) {
  if (!storage?.getDirectory) return null;
  try {
    const root = await storage.getDirectory();
    return await root.getDirectoryHandle(DISK_FOLDER, { create });
  } catch {
    return null;
  }
}

// The file kept for `key`, or null.
async function diskFile(storage, key) {
  if (!DISK_NAME.test(key)) return null;
  try {
    const folder = await diskFolder(storage, false);
    return (await (await folder?.getFileHandle(key))?.getFile()) ?? null;
  } catch {
    return null;
  }
}

// A writer for the file of `key`, or null when this browser cannot write
// files this way. `write(bytes)` adds bytes at the end. The bytes go to a
// file with another name (`<key>.part`; a blob id has no dot). `keep()`
// gives that file the name `key` and gives the file; `drop()` removes it.
// So a file that is here under a blob id was written to its end, and the
// caller calls `keep` only when its check passed.
async function diskWriter(storage, key) {
  if (!DISK_NAME.test(key)) return null;
  try {
    const folder = await diskFolder(storage, true);
    const part = `${key}.part`;
    const handle = await folder?.getFileHandle(part, { create: true });
    if (!handle?.createWritable || !handle.move) {
      await folder?.removeEntry(part).catch(() => {});
      return null;
    }
    const stream = await handle.createWritable();
    return {
      write: (bytes) => stream.write(bytes),
      keep: async () => {
        await stream.close();
        try {
          await handle.move(key);
        } catch (error) {
          // WebKit takes only the form with the folder ("Not enough
          // arguments" for the form with the name alone; found by the
          // delivery check in WebKit: no file opened there).
          if (!(error instanceof TypeError)) throw error;
          await handle.move(folder, key);
        }
        return (await folder.getFileHandle(key)).getFile();
      },
      drop: async () => {
        await stream.abort().catch(() => {});
        await folder.removeEntry(part).catch(() => {});
      },
    };
  } catch {
    return null;
  }
}

// An unfinished file (`<key>.part`) stays when the tab closes before its
// last segment (peer review 2026-12-11, R3). No download takes this long,
// so an older one belongs to no open tab.
const PART_MAX_AGE_MS = 24 * 60 * 60 * 1000;

// Removes each unfinished file older than `PART_MAX_AGE_MS`; gives their
// number.
async function diskSweep(storage, now) {
  let removed = 0;
  try {
    const folder = await diskFolder(storage, false);
    if (!folder?.entries) return 0;
    const old = [];
    for await (const [name, handle] of folder.entries()) {
      if (!name.endsWith(".part") || handle.kind !== "file") continue;
      const file = await handle.getFile();
      if (now - file.lastModified > PART_MAX_AGE_MS) old.push(name);
    }
    for (const name of old) {
      await folder.removeEntry(name);
      removed++;
    }
  } catch {
    // A file that is in use or already gone: the next start tries again.
  }
  return removed;
}

/**
 * The files of this site on the disk (see above): `getFile(key)` gives a
 * kept file or null, `writeFile(key)` a writer or null, `sweep(now)`
 * removes old unfinished files.
 */
export function diskStore(storage = globalThis.navigator?.storage) {
  return {
    getFile: (key) => diskFile(storage, key),
    writeFile: (key) => diskWriter(storage, key),
    sweep: (now = Date.now()) => diskSweep(storage, now),
  };
}

/** A small promise wrapper around one IndexedDB database. */
export function openStore(
  indexedDB = globalThis.indexedDB,
  storage = globalThis.navigator?.storage,
) {
  const disk = diskStore(storage);
  disk.sweep();
  return new Promise((resolve, reject) => {
    const request = indexedDB.open(DB_NAME, DB_VERSION);
    request.onupgradeneeded = () => {
      const db = request.result;
      if (!db.objectStoreNames.contains(SAVES)) db.createObjectStore(SAVES);
      if (!db.objectStoreNames.contains(TEXTS)) db.createObjectStore(TEXTS);
      if (!db.objectStoreNames.contains(FILES)) db.createObjectStore(FILES);
    };
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      const db = request.result;
      const run = (name, mode, work, writes) =>
        new Promise((done, fail) => {
          const tx = db.transaction(writes?.size ? [name, TEXTS] : name, mode);
          // A write that the browser stops (no room, or a value over its
          // limit: Chrome takes at most 127 MiB of bytes in one value)
          // ends here, not in `onerror`.
          tx.onabort = () =>
            fail(tx.error ?? new Error("Storage write aborted"));
          try {
            const result = work(tx.objectStore(name));
            for (const [key, value] of writes ?? [])
              tx.objectStore(TEXTS).put(value, key);
            tx.oncomplete = () => done(result.result);
          } catch (error) {
            // A synchronous clone error must also undo earlier requests.
            tx.abort();
            fail(error);
          }
        });
      resolve({
        close: () => db.close(),
        get: (key) =>
          run(SAVES, "readonly", (s) => s.get(key)).then((v) => v ?? null),
        // One transaction per group, independent of how many people share it.
        getMany: (keys) =>
          run(SAVES, "readonly", (s) => {
            const reads = keys.map((key) => s.get(key));
            return {
              get result() {
                return reads.map((r) => r.result ?? null);
              },
            };
          }),
        // A stale confirmation must not overwrite another tab's pause.
        replace: (key, previous, value) =>
          run(SAVES, "readwrite", (s) => {
            const read = s.get(key);
            read.onsuccess = () => {
              if ((read.result ?? null) !== previous) s.transaction.abort();
              else s.put(value, key);
            };
            return read;
          }),
        put: (key, value, writes) =>
          run(SAVES, "readwrite", (s) => s.put(value, key), writes),
        // Inspect one consistent snapshot. getKey checks the verified
        // original without copying large files into the render path.
        evidence: (device, chat, seqs) =>
          new Promise((done, fail) => {
            const tx = db.transaction([TEXTS, FILES], "readonly");
            const texts = tx.objectStore(TEXTS);
            const files = tx.objectStore(FILES);
            const facts = new Map();
            tx.onabort = () => fail(tx.error);
            tx.oncomplete = () => done(facts);
            for (const seq of seqs) {
              const proof = texts.get(proofKey(device, chat, seq));
              const opened = texts.get(seqKey(chat, seq));
              opened.onsuccess = () => {
                const value = opened.result;
                if (value == null) return;
                const fact = {
                  hidden: value.hidden === true,
                  recoverable: false,
                };
                facts.set(seq, fact);
                // Older saves marked even discarded events as stored.
                if (fact.hidden) {
                  fact.recoverable = proof.result === "folded";
                  return;
                }
                if (proof.result !== true) return;
                if (!value.attachment) {
                  fact.recoverable = true;
                  return;
                }
                const blob = value.attachment.blob;
                if (!blob) return;
                const original = files.getKey(blob);
                original.onsuccess = () => {
                  fact.recoverable = original.result !== undefined;
                };
              };
            }
          }),
        getText: (key) =>
          run(TEXTS, "readonly", (s) => s.get(key)).then((v) => v ?? null),
        putText: (key, value) =>
          run(TEXTS, "readwrite", (s) => s.put(value, key)),
        pending: (prefix) =>
          run(FILES, "readonly", (s) =>
            s.getAll(IDBKeyRange.bound(prefix, `${prefix}\uffff`)),
          ),
        removeFile: (key) => run(FILES, "readwrite", (s) => s.delete(key)),
        getFile: async (key) => {
          const value = await run(FILES, "readonly", (s) => s.get(key));
          return value == null || isOnDisk(value) ? disk.getFile(key) : value;
        },
        putFile: (key, value, updateOnly = false) =>
          run(FILES, "readwrite", (s) => {
            if (!updateOnly) return s.put(value, key);
            // A retry or late failure in another tab cannot resurrect a
            // removed transfer. Check and write in the same transaction.
            const existing = s.getKey(key);
            existing.onsuccess = () => {
              if (existing.result !== undefined) s.put(value, key);
            };
            return existing;
          }),
        writeFile: disk.writeFile,
      });
    };
  });
}

/**
 * The device API with an access token that the LiveView gives (`api-token`).
 * The token stays in this closure: never in storage, never in the DOM. On a
 * 401 the page asks for a new one and tries one more time.
 */
export function deviceApi(
  askToken,
  fetchFn = globalThis.fetch.bind(globalThis),
) {
  let token = null;
  // A body of bytes goes as it is; `{ bytes: true }` reads the answer as
  // bytes (a blob segment). Everything else is JSON.
  const call = async (method, path, body, { bytes = false } = {}) => {
    if (!token) token = await askToken();
    const raw = body instanceof Uint8Array;
    const response = await fetchFn(path, {
      method,
      headers: {
        accept: bytes ? "application/octet-stream" : "application/json",
        authorization: `Bearer ${token}`,
        ...(body
          ? {
              "content-type": raw
                ? "application/octet-stream"
                : "application/json",
            }
          : {}),
      },
      body: body ? (raw ? body : JSON.stringify(body)) : undefined,
      credentials: "omit",
    });
    if (bytes && response.status === 200)
      return {
        status: 200,
        body: new Uint8Array(await response.arrayBuffer()),
      };
    const text = await response.text();
    return { status: response.status, body: text ? JSON.parse(text) : null };
  };
  return async (method, path, body, options) => {
    const reply = await call(method, path, body, options);
    if (reply.status !== 401) return reply;
    token = null;
    return call(method, path, body, options);
  };
}

const seqKey = (conversationId, seq) => `${conversationId}:seq:${seq}`;
// Same transaction as this device's MLS state and the opened row.
// Older unscoped history alone cannot certify a different device.
const proofKey = (device, chat, seq) => `${device}:saved:${chat}:${seq}`;
const ownKey = (conversationId, cid) => `${conversationId}:own:${cid}`;
// A message whose file follows, by its client message id: `{ seq, sender }`.
const waitKey = (conversationId, cid) => `${conversationId}:waits:${cid}`;
// What a `follow` or `piece` event shows: nothing. What it brings goes on
// its message.
const NOT_SHOWN = { hidden: true };
// The pieces of a movie's display copy (video loops V7, V11). The copy
// itself is piece 0; pieces 1 to `ORIGINAL_AFTER` go part by part; each
// piece after them goes when it holds this many bytes, 1.5 times as many
// for each next one, so no movie needs more than `MAX_PIECES` (the core's
// limit).
const PIECE_MIN = 128 * 1024;
/** The original starts when the piece with this index has gone. */
const ORIGINAL_AFTER = 2;
const MAX_PIECES = 16;
// An empty MP4 part (`free`): the last piece when every byte has gone.
/** Each piece is at least this many times the size of the one before. */
const PIECE_GROWTH = 1.5;
/** True when `part` (whole top-level MP4 parts) has a `moof`. */
function hasSamples(part) {
  const view = new DataView(part.buffer, part.byteOffset, part.byteLength);
  for (let at = 0; at + 8 <= part.length; ) {
    if (view.getUint32(at + 4) === 0x6d6f6f66) return true;
    const size = view.getUint32(at);
    if (size < 8) return false;
    at += size;
  }
  return false;
}
const FREE_PART = new Uint8Array([0, 0, 0, 8, 0x66, 0x72, 0x65, 0x65]);

function joined(parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const part of parts) {
    out.set(part, at);
    at += part.length;
  }
  return out;
}

/**
 * Starts the encrypted side for one conversation. `page` gives what the
 * hook knows: ids, `askToken`, and `fill(seq, text)` / `sent(cid)` /
 * `stopped(report)`.
 *
 * One device has one core. Each tab of this browser is the same device, so
 * only one tab (the one that holds the Web Lock of the device) runs the
 * core. Every tab, that one too, asks it for work by a BroadcastChannel and
 * hears what it shows on the same channel.
 */
/**
 * A store that lives only in this page: for a browser that keeps no site
 * data. The device then works until the page closes. (It cannot come back:
 * the server keeps the first signature key of a device. Slice 6 lets a
 * person add the browser again as a new device.)
 */
export function memoryStore() {
  const saves = new Map();
  const texts = new Map();
  const files = new Map();
  return {
    get: async (key) => saves.get(key) ?? null,
    put: async (key, value, writes) => {
      saves.set(key, value);
      for (const [k, v] of writes ?? []) texts.set(k, v);
    },
    getText: async (key) => texts.get(key) ?? null,
    putText: async (key, value) => void texts.set(key, value),
    volatile: true,
    pending: async () => [],
    removeFile: async (key) => void files.delete(key),
    getFile: async (key) => files.get(key) ?? null,
    putFile: async (key, value) => void files.set(key, value),
  };
}

export async function startEncryptedChat(page) {
  // Photos are packed and unpacked in a worker: load it while the page opens.
  if (globalThis.Worker) warm();
  // The play worker takes this page over now, not when a movie comes.
  player.playWorker();
  const store = await openStore().catch(() => memoryStore());
  // Uploads and downloads run in the tab that asks: only the core's steps
  // go to the tab that leads.
  let api = null;
  const tabApi = () => (api ??= deviceApi(page.askToken));
  const id = page.conversationId;
  const name = `famichat-core:${page.deviceId}`;
  const bus = new BroadcastChannel(name);
  const ask = (request) =>
    bus.postMessage({
      ...request,
      conversationId: request.conversationId ?? id,
    });

  const pendingKey = `outbox:${page.userId}:${page.deviceId}:${id}:`;
  const transfers = new Map();
  const postMedia = async (cid, value) => {
    const key = ownKey(id, cid);
    const existing = await store.getText(key);
    if (!existing) await store.putText(key, value);
    await postSaved(cid, existing ?? value);
  };
  // A BroadcastChannel send is neither durable nor an acknowledgement.
  // Re-ask the current leader with the same id until Phoenix accepts it.
  const postSaved = async (cid, saved) => {
    const type = saved.follow
      ? "send_follow"
      : saved.piece
        ? "send_piece"
        : "send_file";
    const post = () => ask({ ...saved, type, clientMessageId: cid });
    let timer;
    try {
      await new Promise((resolve, reject) => {
        transfers.set(cid, { resolve, reject, post });
        post();
        timer = setInterval(post, 10000);
      });
    } finally {
      clearInterval(timer);
      transfers.delete(cid);
    }
  };
  // A chat can render before the leader has persisted its first roster.
  // This signal only gates timing. The comparing tab still reads local pins
  // and checks a fresh roster itself, including on confirmation.
  let markReady;
  const firstRoster = new Promise((resolve) => {
    markReady = resolve;
  });
  const hear = (message) => {
    if (message.type === "leader_ready") {
      for (const pending of transfers.values()) pending.post();
      return;
    }
    if (message.conversationId !== id) return;
    const cid = message.clientMessageId;
    if (message.type === "contact_state") {
      markReady();
      page.contactState?.(message.paused, message.onlyDevice);
    }
    if (message.type === "admitted") page.admitted?.();
    if (message.type === "unverified") page.unverified?.();
    if (message.type === "original_saved") page.saved?.();
    if (message.type === "fill") page.fill(message.seq, message.text);
    if (message.type === "sent") page.sent(cid);
    if (message.type === "sent" || message.type === "accepted")
      transfers.get(cid)?.resolve();
    if (message.type === "rejected") {
      transfers.get(cid)?.reject(new Error(message.reason));
      page.rejected(cid, message.reason);
    }
    if (message.type === "stopped") page.stopped(message.report);
  };
  bus.addEventListener("message", (event) => hear(event.data));

  // The leader hears requests on its own bus object too, so that it handles
  // its own page in the same way.
  const lead = async () => {
    const core = await loadCore();
    const api = deviceApi(page.askToken);
    const self = new BroadcastChannel(name);
    // Every tab hears it on its bus, this one too (`self` is another object).
    const tell = (message) => self.postMessage(message);
    const device = await openDevice({
      core,
      store,
      api,
      now: () => Math.floor(Date.now() / 1000),
      deviceId: page.deviceId,
      userId: page.userId,
      on: {
        pair: page.pair,
        conversationId: id,
        missingKeys: page.missingKeys,
        waiting: page.waiting,
        enrolled: page.enrolled,
        contactState: (conversationId, paused, onlyDevice) =>
          tell({ type: "contact_state", conversationId, paused, onlyDevice }),
        admitted: (conversationId) =>
          tell({ type: "admitted", conversationId }),
        unverified: (conversationId) =>
          tell({ type: "unverified", conversationId }),
        stage: async (conversationId, row, writes) => {
          const seq = row.message_seq;
          const cid = row.client_message_id;
          const own = row.type === "sent";
          const sender = own ? page.deviceId : row.sender_device_id;
          const value = own
            ? await store.getText(ownKey(conversationId, cid))
            : row;
          const fills = [];
          const putText = (position, opened) => {
            // Store and broadcast the same revision after commit. A follow
            // or piece changes an earlier message at this row's position.
            const text =
              position === seq ? opened : { ...opened, revision: seq };
            writes.set(seqKey(conversationId, position), text);
            // A hidden row earns delivery only when it updates its parent
            // in this same transaction. The display marker alone is lossy.
            if (opened !== NOT_SHOWN)
              writes.set(
                proofKey(page.deviceId, conversationId, seq),
                position === seq ? true : "folded",
              );
            fills.push({ type: "fill", conversationId, seq: position, text });
          };
          // The receiving core classifies non-messages. The sending
          // device also replays locally saved parts without a hidden flag.
          if (value?.hidden || value?.follow || value?.piece) {
            putText(seq, NOT_SHOWN);
            if (value.follow)
              await follow(conversationId, value.follow, sender, putText);
            else if (value.piece)
              await piece(conversationId, value.piece, sender, putText);
          } else if (value?.attachment) {
            if (value.attachment.blob === null)
              writes.set(waitKey(conversationId, cid), { seq, sender });
            putText(seq, { text: value.text, attachment: value.attachment });
          } else {
            const text = own ? value : value?.text;
            if (typeof text === "string") putText(seq, text);
          }
          // Broadcast and start downloads only after the transaction commits.
          return () => {
            for (const fill of fills) {
              tell(fill);
              if (fill.text.attachment && (!own || fill.seq !== seq))
                fetchAll(api, core, store, fill.text.attachment)
                  .then(() => tell({ type: "original_saved", conversationId }))
                  .catch((error) => console.error("[core] file", error));
            }
            if (own)
              tell({ type: "sent", conversationId, clientMessageId: cid });
          };
        },
        accepted: (conversationId, clientMessageId) =>
          tell({ type: "accepted", conversationId, clientMessageId }),
        rejected: (conversationId, clientMessageId, reason) =>
          tell({ type: "rejected", conversationId, clientMessageId, reason }),
        stopped: (conversationId, report) =>
          tell({ type: "stopped", conversationId, report }),
      },
    });

    // A message whose file follows, and what follows it (`follow`: its
    // display copy, its file, or both). Only the device that sent the
    // message fills it, and each part once (the core's fold: the author).
    const follow = async (
      conversationId,
      { target, display, file },
      sender,
      putText,
    ) => {
      const waiting = await store.getText(waitKey(conversationId, target));
      if (waiting === null || waiting.sender !== sender) return;
      const value = await store.getText(seqKey(conversationId, waiting.seq));
      if (!value?.attachment) return;
      // The core's rule (ATT-10): each part once, the first that comes, and
      // a packed file only where packing fits the type.
      const filled = core.followInto(
        JSON.stringify(value.attachment),
        JSON.stringify({ display, file }),
      );
      if (filled === undefined) return;
      // The pieces are the page's own field: the core's attachment has none.
      const attachment = {
        ...JSON.parse(filled),
        ...(value.attachment.pieces ? { pieces: value.attachment.pieces } : {}),
      };
      putText(waiting.seq, { ...value, attachment });
    };

    // One more piece of a movie's display copy (video loop V7): the same
    // sender only, each index once (the core's rule, `pieceInto`).
    const piece = async (
      conversationId,
      { target, ...given },
      sender,
      putText,
    ) => {
      const waiting = await store.getText(waitKey(conversationId, target));
      if (waiting === null || waiting.sender !== sender) return;
      const value = await store.getText(seqKey(conversationId, waiting.seq));
      if (!value?.attachment) return;
      const filled = core.pieceInto(
        JSON.stringify(value.attachment.pieces ?? []),
        JSON.stringify(given),
      );
      if (filled === undefined) return;
      const attachment = { ...value.attachment, pieces: JSON.parse(filled) };
      putText(waiting.seq, { ...value, attachment });
    };

    const opened = new Set();
    const open = async (conversationId) => {
      if (opened.has(conversationId)) return;
      opened.add(conversationId);
      // No group yet: this device makes it. Otherwise the core looks for
      // its Welcome on its first tick.
      const roster = await api(
        "GET",
        `/api/v1/conversations/${conversationId}/roster`,
      );
      if (roster.status === 200 && roster.body.data.security_epoch === null) {
        await device.start(conversationId);
      }
    };
    const handle = async ({
      type,
      conversationId,
      clientMessageId,
      text,
      attachment,
      follow,
      piece,
      row,
    }) => {
      await open(conversationId);
      if (type === "send")
        await device.send(conversationId, clientMessageId, text);
      if (type === "send_file")
        await device.sendFile(conversationId, clientMessageId, attachment);
      if (type === "send_follow")
        await device.sendFollow(conversationId, clientMessageId, follow);
      if (type === "send_piece")
        await device.sendPiece(conversationId, clientMessageId, piece);
      if (type === "row") await device.row(conversationId, row);
      if (type === "pull") await device.pull(conversationId);
      if (type === "tick") await device.tick(conversationId);
    };
    self.addEventListener("message", (event) => {
      handle(event.data).catch((error) => console.error("[core]", error));
    });
    tell({ type: "leader_ready" });
    // A verification pause or a network error must not release the lock
    // while this tab still handles requests from the other tabs.
    await handle({ type: "tick", conversationId: id }).catch((error) =>
      console.error("[core]", error),
    );
    // Hold the lock while this page lives.
    return new Promise(() => {});
  };

  const startupFailed = (error) => {
    page.unavailable?.();
    console.error("[core]", error);
  };
  if (globalThis.navigator?.locks) {
    navigator.locks.request(name, lead).catch(startupFailed);
  } else {
    // No Web Locks (an old browser): this tab runs the core.
    lead().catch(startupFailed);
  }
  ask({ type: "tick" });

  return {
    async compare(user) {
      let timer;
      try {
        await Promise.race([
          firstRoster,
          new Promise((_, reject) => {
            timer = setTimeout(
              () => reject(new Error("Roster unavailable")),
              8000,
            );
          }),
        ]);
      } finally {
        clearTimeout(timer);
      }
      const core = await loadCore();
      const device = core.Core.load(
        await store.get(`famichat:core:${page.deviceId}`),
      );
      try {
        const me = JSON.parse(device.identity());
        if (me.device_id !== page.deviceId || me.user_id !== page.userId)
          throw new Error("Device changed");
        return await contactCheck(store, me, user, async () => {
          const reply = await tabApi()(
            "GET",
            `/api/v1/conversations/${id}/roster`,
          );
          if (reply.status !== 200) throw new Error("Roster unavailable");
          return reply.body.data;
        });
      } finally {
        device.free();
      }
    },
    // Read a snapshot in this tab. No signing request travels over the bus.
    approve: async (code) => {
      const core = await loadCore();
      const device = core.Core.load(
        await store.get(`famichat:core:${page.deviceId}`),
      );
      try {
        return approveRequest(device, code);
      } finally {
        device.free();
      }
    },
    pendingFiles: () => store.pending(pendingKey),
    pendingFile: (cid) => store.getFile(pendingKey + cid),
    savePending: async (entry, updateOnly) => {
      if (store.volatile) throw new Error("No durable storage");
      await store.putFile(pendingKey + entry.cid, entry, updateOnly);
    },
    removePending: (cid) => store.removeFile(pendingKey + cid),
    /** Sends a text. A sender cannot open its own message, so it keeps it. */
    send: async (clientMessageId, text) => {
      await store.putText(ownKey(id, clientMessageId), text);
      ask({ type: "send", clientMessageId, text });
    },
    /**
     * Sends a file with an optional caption: prepares it (metadata removed;
     * a preview and, for a large picture, a display copy), seals the file
     * and the display copy each with a new key in the core, uploads the
     * sealed bytes, then sends the message that holds the keys. The server
     * never gets a key or a file.
     */
    sendFile: async (
      clientMessageId,
      file,
      caption = "",
      announced = () => {},
    ) => {
      // If a tab closed between upload and acceptance, reuse the exact
      // envelope. Re-sealing and overwriting the sender's copy would make
      // it point to a different blob from the one in the log.
      const prior = await store.getText(ownKey(id, clientMessageId));
      const partKey = (part) => `${id}:part:${clientMessageId}:${part}`;
      // A photo's display and original are ordered, separate messages.
      // Replay each saved envelope before allocating any new blobs. An ID
      // alone can survive a crash before the envelope was written.
      const replay = async (part) => {
        const cid = await store.getText(partKey(part));
        if (!cid) return false;
        const saved = await store.getText(ownKey(id, cid));
        if (!saved) return false;
        await postSaved(cid, saved);
        return true;
      };
      const resumePhoto = prior?.attachment?.mime?.startsWith("image/");
      let displaySent = false;
      if (prior?.attachment?.blob || resumePhoto) {
        await postSaved(clientMessageId, prior);
        announced();
        if (prior.attachment.blob) return;
        displaySent =
          Boolean(prior.attachment.display) || (await replay("display"));
        if (await replay("original")) return;
      }
      // Follow and piece ids survive recovery just like their parent.
      const sendPart = async (part, value) => {
        const key = partKey(part);
        let partId = await store.getText(key);
        if (!partId) {
          partId = crypto.randomUUID();
          await store.putText(key, partId);
        }
        await postMedia(partId, value);
      };
      // Marks for the photo loop's timing (photo.js reads them).
      performance.mark("famichat:file:start");
      const core = await loadCore();
      const ready = await prepare(file, core, undefined, pack);
      performance.mark("famichat:file:prepared");
      const fields = {
        mime: ready.mime,
        name: ready.name,
        width: ready.width,
        height: ready.height,
        duration_ms: ready.duration_ms ?? 0,
        preview: base64.encode(ready.preview),
        caption,
      };
      const inline = (ready.inline?.length ?? 0) > 0;
      if (!resumePhoto && !inline && !ready.display) {
        const packed = await ready.packed;
        // A file with no preview must be readable even if the tab closes
        // immediately after the server accepts the message.
        const { ref } = await sealAndUpload(
          core,
          tabApi(),
          id,
          packed ?? ready.bytes,
        );
        const attachment = {
          ...ref,
          ...fields,
          display: null,
          packing: packed ? "lepton" : null,
        };
        await store.putFile(ref.blob, ready.bytes);
        await postMedia(clientMessageId, { text: caption, attachment });
        announced();
        performance.mark("famichat:file:sent");
        performance.mark("famichat:file:uploaded");
        return;
      }
      // A picture with a display copy. The message goes first, with the
      // blur and the inline copy (photo loop round 8); the display copy and
      // the file follow, each in a `follow` event as soon as it is up.
      // Without an inline copy, the message waits for the display copy
      // (round 6).
      const followUp = async (part) => {
        const follow = {
          target: clientMessageId,
          display: null,
          file: null,
          ...part,
        };
        await sendPart(part.display ? "display" : "original", { follow });
      };
      const sendMessage = async (display) => {
        const attachment = {
          ...NO_FILE,
          ...fields,
          inline: inline ? base64.encode(ready.inline) : "",
          display,
        };
        await postMedia(clientMessageId, { text: caption, attachment });
        announced();
        performance.mark("famichat:file:sent");
      };
      // A movie's display copy goes in pieces while its encoder runs
      // (video loop V7): the copy's first part as the display copy, as soon
      // as a second part shows that it is not the last; then each piece
      // with all that came while the one before uploaded.
      // While a piece of the copy uploads, the original waits before its
      // next segment: the pieces go first on the uplink, so the receiver's
      // playback does not stop for the original (video loop V8).
      let pieceUp = false;
      let pieceDown = () => {};
      const pieceGoes = (up) => {
        pieceUp = up;
        if (!up) pieceDown();
      };
      const afterPiece = async () => {
        while (pieceUp)
          await new Promise((done) => {
            pieceDown = done;
          });
      };
      // Done when the first pieces of the copy have gone (or the copy ended).
      let copyAhead = () => {};
      const copyIsAhead = new Promise((done) => {
        copyAhead = done;
      });
      const sendCopy = async () => {
        const queue = [];
        let ended = false;
        let wake = null;
        const making = ready
          .copy((bytes) => {
            queue.push(bytes);
            wake?.();
          })
          .finally(() => {
            ended = true;
            wake?.();
          });
        const held = () => queue.reduce((n, p) => n + p.length, 0);
        for (let index = 0; ; index++) {
          // The first piece goes as soon as it has samples (a `moof`): the
          // receiver's first frame waits for nothing more. Each next piece
          // goes as soon as it is large enough; the last one takes what
          // is left when the encoder ends.
          const first = index === 0;
          // The first pieces go part by part (0.5 s, 0.5 s, 1 s of the
          // copy): the receiver has little in hand yet.
          const least =
            index <= ORIGINAL_AFTER
              ? 1
              : PIECE_MIN * PIECE_GROWTH ** (index - ORIGINAL_AFTER - 1);
          const enough = () =>
            first
              ? queue.some(hasSamples)
              : index < MAX_PIECES && held() >= least;
          while (!ended && !enough())
            await new Promise((done) => {
              wake = done;
            });
          // No samples came (the encoder stopped at once): no copy.
          if (first && !enough()) break;
          // The first piece has no last flag: a piece after it ends the copy.
          const last = ended && !first;
          const parts = queue.splice(0, queue.length);
          if (parts.length === 0) {
            // Every byte has gone before the end: an empty part ends the
            // copy.
            parts.push(FREE_PART);
          }
          const bytes = joined(parts);
          performance.mark(`famichat:file:made${index}`);
          pieceGoes(true);
          try {
            await sealAndUpload(core, tabApi(), id, bytes, async (ref) => {
              await store.putFile(ref.blob, bytes);
              if (index === 0) {
                const display = {
                  ...ref,
                  mime: "video/mp4",
                  ...moviePicture(bytes),
                  packing: null,
                };
                await followUp({ display });
                performance.mark("famichat:file:copy");
                return;
              }
              const piece = {
                target: clientMessageId,
                index,
                last,
                file: { ...ref, packing: null },
              };
              await sendPart(`piece:${index}`, { piece });
            });
            performance.mark(`famichat:file:piece${index}`);
          } finally {
            pieceGoes(false);
          }
          // One segment of the original (1 MiB) holds the uplink for about
          // 0.8 s on a phone: it starts only when the receiver has the
          // first 2 s of the copy (pieces 0 to 2), so the next piece never
          // waits behind it while the receiver runs out (video loop V11).
          if (index === ORIGINAL_AFTER) copyAhead();
          if (last) break;
        }
        await making;
        performance.mark("famichat:file:uploaded");
      };
      if (inline && !resumePhoto) await sendMessage(null);
      // The original starts when the receiver has the first pieces of the
      // copy (`ORIGINAL_AFTER`), and then gives way to each next piece
      // (`afterPiece`): the receiver's playback does not wait for the
      // original (video loops V7, V8, V11).
      let copyError;
      const copying =
        inline && ready.copy
          ? sendCopy()
              .catch((error) => {
                copyError = error;
              })
              .finally(copyAhead)
          : null;
      if (copying) await copyIsAhead;
      // The original of a movie is read, cleaned and sealed apart from the
      // page (the seal worker, video loop V8). It starts only now: while
      // it runs it takes the processor from the copy's encoder (video loop
      // V11: the second piece came 0.9 s late, and playback stopped).
      const apart =
        inline && ready.bytes === null && ready.sealed
          ? ready.sealed().catch(() => null)
          : null;
      const copy = await ready.display;
      if (copy && !displaySent) {
        const displayOf = (ref) => ({
          ...ref,
          mime: copy.mime,
          width: copy.width,
          height: copy.height,
          packing: null,
        });
        const { ref } = await sealAndUpload(core, tabApi(), id, copy.bytes);
        await store.putFile(ref.blob, copy.bytes);
        if (inline || resumePhoto) await followUp({ display: displayOf(ref) });
        else await sendMessage(displayOf(ref));
        performance.mark("famichat:file:uploaded");
      }

      const packed = await ready.packed;
      const prepared = await apart;
      if (prepared) {
        const fileOf = (blob) => ({
          blob,
          key: base64.encode(prepared.key),
          sha256: base64.encode(prepared.sha256),
          size: prepared.size,
          packing: null,
        });
        try {
          // Published when its last segment is stored, as every part.
          const blob = await upload(
            tabApi(),
            id,
            prepared.blob,
            undefined,
            afterPiece,
          );
          // This device keeps the movie that the worker sealed (a Blob:
          // the page never holds the movie's bytes).
          keepWhenSent(store, blob, prepared.kept);
          await followUp({ file: fileOf(blob) });
          performance.mark("famichat:file:followed");
        } catch (error) {
          // The worker lets go of the movie; who waits for it here fails.
          prepared.drop();
          throw error;
        }
      } else {
        // A movie with a first frame is read and cleaned only now.
        const bytes = ready.bytes ?? (await ready.later());
        const { ref } = await sealAndUpload(
          core,
          tabApi(),
          id,
          packed ?? bytes,
        );
        await store.putFile(ref.blob, bytes);
        await followUp({ file: { ...ref, packing: packed ? "lepton" : null } });
        performance.mark("famichat:file:followed");
      }
      performance.mark("famichat:file:original");
      await copying;
      if (copyError) throw copyError;
      performance.mark("famichat:file:done");
    },
    /** A log row that the channel pushed. */
    row: (row) => ask({ type: "row", row }),
    pull: () => ask({ type: "pull" }),
    tick: () => ask({ type: "tick" }),
    /**
     * What this device has for the message at `seq`: its text, or
     * `{ text, attachment }` for a file, or null.
     */
    text: (seq) => store.getText(seqKey(id, seq)),
    evidence: (seqs) =>
      store.volatile ? new Map() : store.evidence(page.deviceId, id, seqs),
    /**
     * The bytes of a file or a display copy (`{ blob, key, sha256, size }`):
     * from this device, or downloaded and opened.
     */
    file: async (ref) => {
      const bytes = await fetchFile(tabApi(), await loadCore(), store, ref);
      page.saved?.();
      return bytes;
    },
    /**
     * The URL a <video> plays the movie `ref` from while it downloads
     * (video loop V4), or null when this browser cannot.
     */
    play: (ref) => player.playUrl(ref, "video/mp4"),
    /**
     * The URL that plays a movie's display copy and its pieces as one
     * movie while they come (video loop V7). Call it again when a piece
     * came.
     */
    playCopy: async (attachment) => {
      const core = await loadCore();
      const pieces = attachment.pieces ?? [];
      const chain = await player.playChain(
        attachment.display,
        pieces.map((p) => ({ ...p.file, index: p.index, last: p.last })),
        "video/mp4",
      );
      if (!chain) return null;
      // The worker gets the bytes of each new blob from its download (or
      // from this device's store).
      for (const ref of chain.fresh)
        fetchFile(tabApi(), core, store, ref)
          .then((bytes) => player.have(ref.blob, bytes))
          .catch((error) => console.error("[core] file", error));
      return {
        url: chain.url,
        whole: chain.done,
        stream: Boolean(chain.stream),
        managed: chain.stream?.managed ?? false,
      };
    },
    /** The blur of a preview (`{ width, height, rgba }`), or null. */
    blur: async (preview) => {
      const bytes = base64.decode(preview || "");
      if (bytes.length === 0) return null;
      try {
        return blurOf((await loadCore()).previewPixels(bytes));
      } catch {
        return null;
      }
    },
  };
}

// Seals bytes with a new key and uploads them: the reference that goes in
// the message. Publish each part only after its last segment is stored.
async function sealAndUpload(core, api, conversationId, bytes, made) {
  const sealed = await sealFile(core, bytes);
  const ref = {
    blob: await upload(api, conversationId, sealed.blob),
    key: base64.encode(sealed.key),
    sha256: base64.encode(sealed.sha256),
    size: sealed.size,
  };
  if (made) await made(ref);
  return { ref };
}

// One download at a time per blob: the arrival and the page can ask for the
// same file together.
const fetching = new Map();

// A movie that this device sends from the seal worker: `kept` is a promise
// of its Blob (null when the upload failed).
function keepWhenSent(store, blob, kept) {
  const work = kept.then(async (file) => {
    if (!file) throw new Error("the file did not go up");
    await store.putFile(blob, file);
    return file;
  });
  fetching.set(blob, work);
  work.finally(() => fetching.delete(blob)).catch(() => {});
}

// True for the file of an attachment that the page does not show as a
// picture (a movie, a document): the page never needs its bytes, only a
// link that saves it or a player that gets its segments. A display copy
// and a piece of one (no name) are held as bytes.
function keptApart(ref) {
  return (
    typeof ref.name === "string" &&
    !ref.packing &&
    !PICTURES.includes(ref.mime) &&
    typeof Blob !== "undefined"
  );
}

/**
 * A file: kept on this device, or downloaded and opened. Its bytes, or a
 * Blob for a file that the page does not show as a picture (`keptApart`).
 */
export function fetchFile(api, core, store, ref) {
  const running = fetching.get(ref.blob);
  if (running) return running;
  const work = (async () => {
    const kept = await store.getFile(ref.blob);
    if (kept) {
      // A movie that this device sent is kept as a Blob, not as bytes
      // (media round M4): a link saves it without a copy in the page.
      if (kept instanceof Blob) await player.kept(ref.blob, kept);
      else player.finished(ref.blob, true, kept);
      return kept;
    }
    // Each segment is opened as it comes (video loop V3b): the whole
    // blob's hash is checked at the end, before the file is used.
    const opener = fileOpener(
      core,
      base64.decode(ref.key),
      base64.decode(ref.sha256),
      ref.size,
    );
    // A file that the page only saves or plays is never held whole (media
    // round M5): each opened segment goes into a Blob, which the browser
    // keeps outside the page's memory. A picture is held as bytes: the
    // page reads its type and size before it shows it.
    const apart = keptApart(ref);
    // Where the browser can, each segment goes to a file on the disk
    // (media round M6); else into a Blob.
    const disk = apart ? ((await store.writeFile?.(ref.blob)) ?? null) : null;
    const opened = apart ? null : new Uint8Array(ref.size);
    const parts = [];
    let at = 0;
    try {
      await download(
        api,
        ref.blob,
        core.blobSegments(ref.size),
        async (part, n) => {
          const plain = await opener.push(part);
          // A player may show it now (Z decision DV2); see player.js. A
          // file with a display copy is never played itself.
          if (plain.length > 0 && !(apart && ref.display))
            player.opened(ref.blob, n, plain);
          if (disk) await disk.write(plain);
          else if (apart) parts.push(new Blob([plain]));
          else opened.set(plain, at);
          at += plain.length;
        },
      );
      // Nothing of the file is used before this passes (but what a player
      // showed while it came).
      opener.finish();
      if (at !== ref.size) throw new Error("the file is not whole");
      player.finished(ref.blob, true);
    } catch (error) {
      // The player stops: a segment did not open, or the hash is wrong.
      player.finished(ref.blob, false);
      await disk?.drop();
      throw error;
    } finally {
      opener.free();
    }
    // The file on the disk gets its name only now.
    if (disk) {
      const file = await disk.keep();
      await store.putFile(ref.blob, ON_DISK);
      return file;
    }
    // A packed blob is kept unpacked, so it shows at once next time.
    const file = apart
      ? new Blob(parts)
      : ref.packing === "lepton"
        ? await unpack(opened)
        : opened;
    if (file === null) throw new Error("the file cannot be unpacked");
    // A device with no room keeps nothing, and still shows the file: it
    // is here and checked.
    await store
      .putFile(ref.blob, file)
      .catch((error) => console.error("[core] file not kept", error));
    return file;
  })();
  fetching.set(ref.blob, work);
  work.finally(() => fetching.delete(ref.blob)).catch(() => {});
  return work;
}

// Asks for a file once in this page (a piece of a movie's display copy):
// the player gets its segments as they come.
const asked = new Set();
function fetchOnce(api, core, store, ref) {
  if (asked.has(ref.blob)) return;
  asked.add(ref.blob);
  fetchFile(api, core, store, ref).catch((error) =>
    console.error("[core] file", error),
  );
}

// The display copy, then its pieces in order (a movie's copy, video loop
// V7), then the file (when it is not still to follow).
async function fetchAll(api, core, store, attachment) {
  if (attachment.display) await fetchFile(api, core, store, attachment.display);
  for (const piece of attachment.pieces ?? [])
    fetchOnce(api, core, store, piece.file);
  if (attachment.blob !== null) await fetchFile(api, core, store, attachment);
}

// The file fields of an attachment whose file follows.
const NO_FILE = {
  blob: null,
  key: null,
  sha256: null,
  size: null,
  packing: null,
};

// The binding is small and is in app.js; the WebAssembly comes from the
// server only on the chat page (see esbuild.config.mjs).
const CORE_WASM = "/js/core/famichat_mls_core_bg.wasm";

let loading = null;

function loadCore() {
  loading ??= (async () => {
    const core = await import("../wasm/core/famichat_mls_core.js");
    await core.default({ module_or_path: CORE_WASM });
    return core;
  })();
  return loading;
}
