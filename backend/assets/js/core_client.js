/**
 * The client core of this browser's device, and the work around it: the
 * page's side of the JSON interface of `famichat_mls_core::host`.
 *
 * This host verifies device approval before publishing core outputs via the
 * same device API that a native device uses (and that
 * `Famichat.CoreHost` drives in ExUnit). It gives the core the time and
 * keeps the device's saved form: after each step the save is written before
 * any output is carried out, so a page that closes in the middle starts
 * again from a state the core knows.
 *
 * Everything outside is passed in, so that tests can give stand-ins:
 *   core     { Core } from the WebAssembly binding
 *   api      async (method, path, body) => { status, body }
 *   store    { get(key) => Promise<string|null>, put(key, value) => Promise }
 *   now      () => seconds since 1970
 *   wait     (fn) => calls fn later: the core's short wait before it closes
 *            a gap in the group (default: two seconds)
 *   on       { show(conversationId, shown), sent(conversationId, sent),
 *              stopped(conversationId, report) }
 */

import { deviceTrust, UnverifiedDevice } from "./device_trust";

const KEY_PACKAGES = 5;
const PAGE = 100;

// Only a definitive refusal ends an application send. Never infer failure
// from a dropped reply, a rate limit, or a stale roster.
function refused(status, code) {
  return (
    (status === 413 && code === "message_too_large") ||
    (status === 422 && code === "invalid_request") ||
    (status === 409 && code === "conversation_closed") ||
    (status === 404 && code === "not_found") ||
    (status === 403 &&
      ["device_not_active", "device_not_enrolled"].includes(code))
  );
}

/**
 * Opens the device: loads its save, or makes a new core and uploads its
 * KeyPackages. Tops up KeyPackages when few are left.
 */
export async function openDevice({
  core,
  api,
  store,
  now,
  on,
  deviceId,
  userId,
  wait = (fn) => setTimeout(fn, 2000),
}) {
  const saveKey = `famichat:core:${deviceId}`;
  const saved = await store.get(saveKey);
  let device = saved ? core.Core.load(saved) : new core.Core(deviceId, userId);

  const me = JSON.parse(device.identity());
  if (me.device_id !== deviceId || me.user_id !== userId)
    throw new UnverifiedDevice();
  const trust = await deviceTrust(store, me);

  const read = new Map(); // conversation id -> last seq given to the core
  const welcomesRead = new Map();
  const retryAfter = new Map();
  let queue = Promise.resolve();

  const base = (id) => `/api/v1/conversations/${id}`;

  async function uploadKeyPackages(count, lastResort) {
    const time = now();
    const body = {
      key_packages: Array.from({ length: count }, () =>
        device.keyPackage(time, false),
      ),
    };
    if (lastResort)
      body.last_resort_key_package = device.keyPackage(time, true);
    await store.put(saveKey, device.save());
    let reply = await api("POST", "/api/v1/me/key_packages", body);
    if (
      reply.status === 409 &&
      reply.body?.error?.code === "approval_required" &&
      on.pair
    ) {
      await on.pair(device.identity(), async (response) => {
        await trust.accept(device, response, async (approval) => {
          reply = await api("POST", "/api/v1/me/key_packages", {
            ...body,
            approval,
          });
          if (reply.status !== 201) throw new UnverifiedDevice();
        });
      });
    }
    if (reply.status !== 201) throw new Error(`key packages: ${reply.status}`);
  }

  // MLS can open a row only once. Persist everything needed to display it
  // in the same transaction as the cursor, before any observable effects.
  async function step(conversationId, event) {
    if (!device) device = core.Core.load(await store.get(saveKey));
    let outputs;
    let admitted = false;
    const writes = new Map();
    const publish = [];
    try {
      let rosterHeld;
      const verifyRoster = async () => {
        const reply = await api("GET", `${base(conversationId)}/roster`);
        if (reply.status !== 200) throw new UnverifiedDevice();
        rosterHeld = await trust.roster(
          device,
          conversationId,
          reply.body.data,
        );
      };
      if (event.type === "roster" || event.type === "stale") {
        rosterHeld = await trust.roster(device, conversationId, event.state);
      } else if (!trust.ready(conversationId)) {
        await verifyRoster();
      }
      outputs = JSON.parse(
        device.step(conversationId, now(), JSON.stringify(event)),
      );
      const sending = outputs.some(
        (o) => o.type === "post" && o.body.kind === "application",
      );
      if (
        outputs.some((o) => o.type === "post") ||
        event.type === "welcome" ||
        event.type === "key_packages" ||
        // The server labels rows. Only the decrypted MLS content determines
        // whether a row actually changed the tree.
        event.type === "row"
      ) {
        try {
          admitted = trust.check(device, conversationId, sending);
        } catch (error) {
          if (!(error instanceof UnverifiedDevice)) throw error;
          // A commit can arrive before its roster update.
          await verifyRoster();
          admitted = trust.check(device, conversationId, sending);
        }
      }
      if (sending || event.type === "roster" || event.type === "stale") {
        // Always re-read before sending, including retries from another tab.
        const paused =
          sending || rosterHeld == null
            ? await trust.paused(conversationId)
            : rosterHeld;
        on.contactState?.(
          conversationId,
          paused,
          trust.onlyDevice(conversationId),
        );
        if (sending && paused) throw new Error("Contact comparison paused");
      }
      for (const output of outputs) {
        if (on.stage && (output.type === "show" || output.type === "sent"))
          publish.push(await on.stage(conversationId, output, writes));
      }
      await store.put(saveKey, device.save(), writes);
    } catch (error) {
      // An abort rolls back IndexedDB, but not the live WASM instance.
      // Never let a subsequent step checkpoint the advanced cursor.
      if (error instanceof UnverifiedDevice) {
        trust.block(conversationId);
        on.unverified?.(conversationId);
      }
      device.free();
      device = null;
      device = core.Core.load(await store.get(saveKey));
      throw error;
    }
    if (admitted) on.admitted?.(conversationId);
    for (const notify of publish) notify();
    for (const output of outputs) await carryOut(conversationId, output);
  }

  async function readRows(conversationId, after) {
    for (;;) {
      const query =
        after > 0 ? `after=${after}&limit=${PAGE}` : `limit=${PAGE}`;
      const reply = await api(
        "GET",
        `${base(conversationId)}/messages?${query}`,
      );
      if (reply.status !== 200) return;
      const rows = reply.body.data;
      for (const row of rows) await giveRow(conversationId, row);
      if (rows.length < PAGE) return;
      after = rows[rows.length - 1].message_seq;
    }
  }

  async function giveRow(conversationId, row) {
    await step(conversationId, { type: "row", row });
    const last = read.get(conversationId) ?? 0;
    if (row.message_seq > last) read.set(conversationId, row.message_seq);
  }

  async function carryOut(conversationId, output) {
    switch (output.type) {
      case "post": {
        const { kind, client_message_id: cid } = output.body;
        if ((retryAfter.get(conversationId) ?? 0) > now()) return;
        const reply = await api(
          "POST",
          `${base(conversationId)}/messages`,
          output.body,
        );
        const code = reply.body?.error?.code;
        if (reply.status === 409 && code === "stale") {
          await step(conversationId, {
            type: "stale",
            state: reply.body.error.details,
          });
        } else if (reply.status === 429) {
          const wait = reply.body?.error?.details?.retry_in;
          if (Number.isSafeInteger(wait) && wait > 0)
            retryAfter.set(conversationId, now() + wait);
        } else if (kind === "application" && refused(reply.status, code)) {
          await step(conversationId, {
            type: "rejected",
            client_message_id: cid,
          });
          on.rejected?.(conversationId, cid, code);
        } else if (
          kind === "application" &&
          (reply.status === 200 || reply.status === 201)
        ) {
          // A deduplicated post gets its old row back, without a second
          // broadcast. The device can already be past this position.
          const row = reply.body?.data?.payload;
          if (reply.status === 200 && row?.client_message_id === cid)
            await giveRow(conversationId, row);
          on.accepted?.(conversationId, cid);
        }
        return;
      }
      case "claim_key_packages": {
        const reply = await api(
          "POST",
          `${base(conversationId)}/key_packages/claim`,
          output.body,
        );
        if (reply.status === 200) {
          await step(conversationId, {
            type: "key_packages",
            claimed: reply.body.data,
          });
        }
        return;
      }
      case "start_wait":
        wait(() =>
          enqueue(conversationId, { type: "wait_elapsed" }).catch(() => {}),
        );
        return;
      case "fetch_log":
        return readRows(conversationId, output.after);
      case "fetch_roster":
        return fetchRoster(conversationId);
      case "fetch_welcome": {
        const after = welcomesRead.get(conversationId) ?? 0;
        const reply = await api(
          "GET",
          `${base(conversationId)}/welcomes?after=${after}`,
        );
        if (reply.status !== 200) return;
        for (const welcome of reply.body.data) {
          await step(conversationId, { type: "welcome", welcome });
          welcomesRead.set(conversationId, welcome.message_seq);
        }
        return;
      }
      case "show":
        return on.show?.(conversationId, output);
      case "sent":
        return on.sent?.(conversationId, output);
      case "stopped":
        return on.stopped(conversationId, output.report);
      case "welcome_refused":
        return;
      default:
        throw new Error(`unknown output ${output.type}`);
    }
  }

  async function fetchRoster(conversationId) {
    const reply = await api("GET", `${base(conversationId)}/roster`);
    if (reply.status === 200) {
      await step(conversationId, { type: "roster", state: reply.body.data });
    }
  }

  // Work runs one piece at a time, in the order it came. A piece that fails
  // (the network is down) fails for its caller only; the next one still runs,
  // and the core asks again on its own timer.
  function run(work) {
    const done = queue.then(work);
    queue = done.catch(() => {});
    return done;
  }

  function enqueue(conversationId, event) {
    return run(() => step(conversationId, event));
  }

  const supply = await api("GET", "/api/v1/me/key_packages");
  if (supply.status !== 200) throw new Error(`key packages: ${supply.status}`);
  const { available, last_resort, signature_key, linked } = supply.body.data;
  if (signature_key && !saved) {
    // Do not write a replacement identity into a copied browser profile.
    if (!store.volatile) on.missingKeys?.();
    throw new UnverifiedDevice();
  }
  if (signature_key && signature_key !== me.signature_key)
    throw new UnverifiedDevice();
  if (available < 2 || !last_resort) {
    await uploadKeyPackages(KEY_PACKAGES, !last_resort);
  }
  // Presentation only. The roster and MLS checks still guard every send.
  if (linked && on.waiting && !trust.check(device, on.conversationId, false))
    on.waiting();
  else on.enrolled?.();

  return {
    /** Starts the group of a conversation that has none. */
    start: (conversationId) =>
      enqueue(conversationId, { type: "new_conversation" }),
    /** Sends `text`; `clientMessageId` makes a repeat safe. */
    send: (conversationId, clientMessageId, text) =>
      enqueue(conversationId, {
        type: "send",
        client_message_id: clientMessageId,
        text,
      }),
    /** Sends a file: `attachment` holds its blob id, key and fields. */
    sendFile: (conversationId, clientMessageId, attachment) =>
      enqueue(conversationId, {
        type: "send",
        client_message_id: clientMessageId,
        attachment,
      }),
    /** Sends what follows an earlier attachment: its display copy or file. */
    sendFollow: (conversationId, clientMessageId, follow) =>
      enqueue(conversationId, {
        type: "send",
        client_message_id: clientMessageId,
        follow,
      }),
    /** Sends one more piece of an earlier attachment's display copy. */
    sendPiece: (conversationId, clientMessageId, piece) =>
      enqueue(conversationId, {
        type: "send",
        client_message_id: clientMessageId,
        piece,
      }),
    /** A log row that the channel pushed. */
    row: (conversationId, row) => run(() => giveRow(conversationId, row)),
    /**
     * The timer tick: rows not read yet, a retry, and the roster (the server
     * does not push roster changes yet).
     */
    tick: (conversationId) =>
      run(async () => {
        await readRows(conversationId, read.get(conversationId) ?? 0);
        await step(conversationId, { type: "retry" });
        await fetchRoster(conversationId);
      }),
    /** Reads the rows after the last one read (the channel said there are more). */
    pull: (conversationId) =>
      run(() => readRows(conversationId, read.get(conversationId) ?? 0)),
    /** Waits until every step asked for so far is done. */
    idle: () => queue,
  };
}
