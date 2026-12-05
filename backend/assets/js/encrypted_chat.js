/**
 * The chat page's encrypted side: the client core of this browser's device
 * (`core_client.js`), the device API with a short-lived token, and the
 * texts this device has opened.
 *
 * MLS opens each message one time only. So the texts that the core shows
 * are kept on this device (IndexedDB, next to the core's save) and the page
 * shows them again from there. The server and the LiveView never get them.
 */

import { openDevice } from "./core_client";

const DB_NAME = "famichat-device";
const DB_VERSION = 1;
const SAVES = "saves";
const TEXTS = "texts";

/** A small promise wrapper around one IndexedDB database. */
export function openStore(indexedDB = globalThis.indexedDB) {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open(DB_NAME, DB_VERSION);
    request.onupgradeneeded = () => {
      const db = request.result;
      if (!db.objectStoreNames.contains(SAVES)) db.createObjectStore(SAVES);
      if (!db.objectStoreNames.contains(TEXTS)) db.createObjectStore(TEXTS);
    };
    request.onerror = () => reject(request.error);
    request.onsuccess = () => {
      const db = request.result;
      const run = (name, mode, work) =>
        new Promise((done, fail) => {
          const tx = db.transaction(name, mode);
          const result = work(tx.objectStore(name));
          tx.oncomplete = () => done(result.result);
          tx.onerror = () => fail(tx.error);
        });
      resolve({
        get: (key) =>
          run(SAVES, "readonly", (s) => s.get(key)).then((v) => v ?? null),
        put: (key, value) => run(SAVES, "readwrite", (s) => s.put(value, key)),
        getText: (key) =>
          run(TEXTS, "readonly", (s) => s.get(key)).then((v) => v ?? null),
        putText: (key, value) =>
          run(TEXTS, "readwrite", (s) => s.put(value, key)),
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
  const call = async (method, path, body) => {
    if (!token) token = await askToken();
    const response = await fetchFn(path, {
      method,
      headers: {
        accept: "application/json",
        authorization: `Bearer ${token}`,
        ...(body ? { "content-type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      credentials: "omit",
    });
    const text = await response.text();
    return { status: response.status, body: text ? JSON.parse(text) : null };
  };
  return async (method, path, body) => {
    const reply = await call(method, path, body);
    if (reply.status !== 401) return reply;
    token = null;
    return call(method, path, body);
  };
}

const seqKey = (conversationId, seq) => `${conversationId}:seq:${seq}`;
const ownKey = (conversationId, cid) => `${conversationId}:own:${cid}`;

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
  return {
    get: async (key) => saves.get(key) ?? null,
    put: async (key, value) => void saves.set(key, value),
    getText: async (key) => texts.get(key) ?? null,
    putText: async (key, value) => void texts.set(key, value),
  };
}

export async function startEncryptedChat(page) {
  const store = await openStore().catch(() => memoryStore());
  const id = page.conversationId;
  const name = `famichat-core:${page.deviceId}`;
  const bus = new BroadcastChannel(name);
  const ask = (request) =>
    bus.postMessage({
      ...request,
      conversationId: request.conversationId ?? id,
    });

  const hear = (message) => {
    if (message.conversationId !== id) return;
    if (message.type === "fill") page.fill(message.seq, message.text);
    if (message.type === "sent") page.sent(message.clientMessageId);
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
        show: async (conversationId, shown) => {
          await store.putText(
            seqKey(conversationId, shown.message_seq),
            shown.text,
          );
          tell({
            type: "fill",
            conversationId,
            seq: shown.message_seq,
            text: shown.text,
          });
        },
        // A sender cannot open its own message: it kept the text when it sent.
        sent: async (conversationId, sent) => {
          const cid = sent.client_message_id;
          tell({ type: "sent", conversationId, clientMessageId: cid });
          const text = await store.getText(ownKey(conversationId, cid));
          if (text === null) return;
          await store.putText(seqKey(conversationId, sent.message_seq), text);
          tell({ type: "fill", conversationId, seq: sent.message_seq, text });
        },
        stopped: (conversationId, report) =>
          tell({ type: "stopped", conversationId, report }),
      },
    });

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
    const handle = async ({ type, conversationId, clientMessageId, text }) => {
      await open(conversationId);
      if (type === "send")
        await device.send(conversationId, clientMessageId, text);
      if (type === "pull") await device.pull(conversationId);
      if (type === "tick") await device.tick(conversationId);
    };
    self.addEventListener("message", (event) => {
      handle(event.data).catch((error) => console.error("[core]", error));
    });
    await handle({ type: "tick", conversationId: id });
    // Hold the lock while this page lives.
    return new Promise(() => {});
  };

  if (globalThis.navigator?.locks) {
    navigator.locks
      .request(name, lead)
      .catch((error) => console.error("[core]", error));
  } else {
    // No Web Locks (an old browser): this tab runs the core.
    lead().catch((error) => console.error("[core]", error));
  }
  ask({ type: "tick" });

  return {
    /** Sends a text. A sender cannot open its own message, so it keeps it. */
    send: async (clientMessageId, text) => {
      await store.putText(ownKey(id, clientMessageId), text);
      ask({ type: "send", clientMessageId, text });
    },
    pull: () => ask({ type: "pull" }),
    tick: () => ask({ type: "tick" }),
    /** The text this device has for the message at `seq`, or null. */
    text: (seq) => store.getText(seqKey(id, seq)),
  };
}

// The binding is small and is in app.js; the WebAssembly comes from the
// server only on the chat page (see esbuild.config.mjs).
const CORE_WASM = "/js/core/famichat_mls_core_bg.wasm";

async function loadCore() {
  const core = await import("../wasm/core/famichat_mls_core.js");
  await core.default({ module_or_path: CORE_WASM });
  return core;
}
