import { beforeAll, describe, expect, it } from "vitest";
import { openDevice } from "../../js/core_client.js";
import { contactCheck } from "../../js/device_trust.js";
import * as core from "../../wasm/core/famichat_mls_core.js";
import wasmBytes from "../../wasm/core/famichat_mls_core_bg.wasm";

/**
 * The page's host of the client core (`js/core_client.js`) against a small
 * stand-in for the device API. The real API is the one `Famichat.CoreHost`
 * drives in ExUnit with the same JSON.
 */

beforeAll(() => {
  core.initSync({ module: wasmBytes });
});

const CONVERSATION = "6f0e1c4a-2b9d-4e57-8a31-0c5d7e9f1a23";
const ALICE = "0b1c2d3e-4f50-4617-8293-a4b5c6d7e8f9";
const BOB = "1c2d3e4f-5061-4728-93a4-b5c6d7e8f9a0";
const PHONE = "2d3e4f50-6172-4839-a4b5-c6d7e8f9a0b1";
const LAPTOP = "3e4f5061-7283-494a-b5c6-d7e8f9a0b1c2";
const now = () => Math.floor(Date.now() / 1000);

/** The device API, as far as two devices in order need it. */
function standInServer(devices) {
  const log = [];
  const keyPackages = {};
  const keys = {};
  const lastResort = {};
  let epoch = null;
  const base = `/api/v1/conversations/${CONVERSATION}`;
  const state = () => ({
    security_epoch: epoch,
    roster_version: 1,
    device_keys: keys,
    roster: devices
      .filter(([id]) => keys[id])
      .map(([device_id, user_id]) => ({ device_id, user_id })),
    group_orphaned: false,
    latest_message_seq: log.length,
  });
  const ok = (body, status = 200) => ({ status, body: { data: body } });

  const api = (device) => async (method, path, body) => {
    const [route, query] = path.split("?");
    const params = new URLSearchParams(query ?? "");
    if (method === "GET" && route === "/api/v1/me/key_packages") {
      return ok({
        available: (keyPackages[device] ?? []).length,
        last_resort: Boolean(lastResort[device]),
      });
    }
    if (method === "POST" && route === "/api/v1/me/key_packages") {
      keyPackages[device] = [
        ...(keyPackages[device] ?? []),
        ...body.key_packages,
      ];
      if (body.last_resort_key_package)
        lastResort[device] = body.last_resort_key_package;
      return ok({}, 201);
    }
    if (method === "GET" && route === `${base}/roster`) return ok(state());
    if (method === "GET" && route === `${base}/messages`) {
      const after = Number(params.get("after") ?? 0);
      return ok(log.filter((row) => row.message_seq > after));
    }
    if (method === "POST" && route === `${base}/messages`) {
      const isCommit = body.kind === "commit";
      const rowEpoch = isCommit ? (epoch ?? 0) : epoch;
      log.push({
        ...body,
        message_seq: log.length + 1,
        epoch: rowEpoch,
        sender_device_id: device,
      });
      if (isCommit) epoch = rowEpoch + 1;
      return ok({}, 201);
    }
    if (method === "POST" && route === `${base}/key_packages/claim`) {
      return ok(
        body.device_ids.map((device_id) => ({
          device_id,
          key_package: keyPackages[device_id].shift() ?? lastResort[device_id],
        })),
      );
    }
    if (method === "GET" && route === `${base}/welcomes`) {
      const after = Number(params.get("after") ?? 0);
      return ok(
        log
          .filter(
            (row) =>
              row.welcome &&
              row.welcome_device_ids.includes(device) &&
              row.message_seq > after,
          )
          .map(({ message_seq, welcome }) => ({ message_seq, welcome })),
      );
    }
    throw new Error(`stand-in server: no route ${method} ${path}`);
  };
  return { api, log, keys, keyPackages, state };
}

function memoryStore() {
  const items = new Map();
  return {
    items,
    replace: async (key, before, value) => {
      if ((items.get(key) ?? null) !== before) throw new Error("stale");
      items.set(key, value);
    },
    get: async (key) => items.get(key) ?? null,
    put: async (key, value) => {
      items.set(key, value);
    },
  };
}

function recorder() {
  const shown = [];
  const sent = [];
  const stopped = [];
  return {
    shown,
    sent,
    stopped,
    on: {
      show: (_c, s) => shown.push(s.text),
      sent: (_c, output) => sent.push(output.client_message_id),
      stopped: (_c, report) => stopped.push(report),
    },
  };
}

async function open(srv, store, rec, deviceId, userId) {
  if (!srv.keys[deviceId]) {
    const key = `famichat:core:${deviceId}`;
    if (!store.items.has(key)) {
      const seed = new core.Core(deviceId, userId);
      await store.put(key, seed.save());
      seed.free();
    }
    srv.keys[deviceId] = {
      signature_key: JSON.parse(store.items.get(key)).signature_key,
      approval: null,
    };
  }
  return openDevice({
    core,
    api: srv.api(deviceId),
    store,
    now,
    on: rec.on,
    deviceId,
    userId,
    wait: (fn) => fn(),
  });
}

async function settle(devices) {
  for (let round = 0; round < 10; round++) {
    for (const device of devices) {
      await device.tick(CONVERSATION);
      await device.idle();
    }
  }
}

describe("the page's host of the client core", () => {
  it("two devices exchange messages; the log holds no text", async () => {
    const srv = standInServer([
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ]);
    const [phoneRec, laptopRec] = [recorder(), recorder()];
    const phone = await open(srv, memoryStore(), phoneRec, PHONE, ALICE);
    const laptop = await open(srv, memoryStore(), laptopRec, LAPTOP, BOB);

    await phone.start(CONVERSATION);
    await settle([phone, laptop]);
    await phone.send(
      CONVERSATION,
      "4a5b6c7d-8e9f-4a0b-9c1d-2e3f4a5b6c7d",
      "hello from the phone",
    );
    await settle([phone, laptop]);
    await laptop.send(
      CONVERSATION,
      "5b6c7d8e-9f0a-4b1c-8d2e-3f4a5b6c7d8e",
      "hello from the laptop",
    );
    await settle([phone, laptop]);

    expect(laptopRec.shown).toEqual(["hello from the phone"]);
    expect(phoneRec.shown).toEqual(["hello from the laptop"]);
    expect(phoneRec.sent).toEqual(["4a5b6c7d-8e9f-4a0b-9c1d-2e3f4a5b6c7d"]);
    expect(JSON.stringify(srv.log)).not.toContain("hello");
  });

  it("a page that opens again goes on from its save", async () => {
    const srv = standInServer([
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ]);
    const laptopStore = memoryStore();
    const [phoneRec, laptopRec] = [recorder(), recorder()];
    const phone = await open(srv, memoryStore(), phoneRec, PHONE, ALICE);
    let laptop = await open(srv, laptopStore, laptopRec, LAPTOP, BOB);

    await phone.start(CONVERSATION);
    await settle([phone, laptop]);

    // The page closes and opens again: a new core from the save only.
    laptop = await open(srv, laptopStore, laptopRec, LAPTOP, BOB);
    await phone.send(
      CONVERSATION,
      "6c7d8e9f-0a1b-4c2d-9e3f-4a5b6c7d8e9f",
      "after the reload",
    );
    await settle([phone, laptop]);

    expect(laptopRec.shown).toEqual(["after the reload"]);
    expect(laptopRec.stopped).toEqual([]);
  });

  it("uploads KeyPackages only when few are left", async () => {
    const srv = standInServer([[PHONE, ALICE]]);
    const store = memoryStore();
    const calls = [];
    const api = srv.api(PHONE);
    const counting = async (method, path, body) => {
      calls.push(`${method} ${path}`);
      return api(method, path, body);
    };
    const rec = recorder();
    await openDevice({
      core,
      api: counting,
      store,
      now,
      on: rec.on,
      deviceId: PHONE,
      userId: ALICE,
    });
    await openDevice({
      core,
      api: counting,
      store,
      now,
      on: rec.on,
      deviceId: PHONE,
      userId: ALICE,
    });
    expect(
      calls.filter((c) => c === "POST /api/v1/me/key_packages"),
    ).toHaveLength(1);
  });
});

describe("the page's host when the network fails", () => {
  it("rolls back the live cursor after a failed display commit and retries without reloading", async () => {
    const srv = standInServer([
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ]);
    const phone = await open(srv, memoryStore(), recorder(), PHONE, ALICE);
    const store = memoryStore();
    const rec = recorder();
    const published = [];
    rec.on.stage = async (_, row, writes) => {
      writes.set(row.message_seq, row.text);
      return () => published.push(row.text);
    };
    const laptop = await open(srv, store, rec, LAPTOP, BOB);
    await phone.start(CONVERSATION);
    await settle([phone, laptop]);
    await phone.send(
      CONVERSATION,
      "7d8e9f0a-1b2c-4d3e-8f4a-5b6c7d8e9f0a",
      "keep this",
    );
    const put = store.put;
    store.put = async (key, value, writes) => {
      if (writes?.size) throw new Error("aborted");
      return put(key, value);
    };
    await expect(laptop.tick(CONVERSATION)).rejects.toThrow("aborted");
    expect(published).toEqual([]);
    expect(rec.shown).toEqual([]);
    store.put = put;
    await settle([phone, laptop]);
    expect(published).toEqual(["keep this"]);
    expect(rec.shown).toEqual(published);
  });

  it.each([
    [413, "message_too_large", true],
    [422, "invalid_request", true],
    [429, "rate_limited", false],
    [503, "unavailable", false],
  ])(
    "handles HTTP %i across a device restart",
    async (status, code, permanent) => {
      const srv = standInServer([
        [PHONE, ALICE],
        [LAPTOP, BOB],
      ]);
      const store = memoryStore();
      const rec = recorder();
      const rejected = [];
      rec.on.rejected = (conversation, cid, reason) =>
        rejected.push([conversation, cid, reason]);
      const cid = "7d8e9f0a-1b2c-4d3e-8f4a-5b6c7d8e9f0a";
      const invoke = srv.api(PHONE);
      const api = async (method, path, body) =>
        body?.client_message_id === cid
          ? { status, body: { error: { code } } }
          : invoke(method, path, body);
      const phone = await open(
        { ...srv, api: () => api },
        store,
        rec,
        PHONE,
        ALICE,
      );
      const reader = recorder();
      const laptop = await open(srv, memoryStore(), reader, LAPTOP, BOB);
      await phone.start(CONVERSATION);
      await settle([phone, laptop]);
      await phone.send(CONVERSATION, cid, "first");
      expect(rejected).toEqual(permanent ? [[CONVERSATION, cid, code]] : []);
      const reopened = await open(srv, store, rec, PHONE, ALICE);
      await settle([reopened, laptop]);
      await reopened.send(
        CONVERSATION,
        "8d8e9f0a-1b2c-4d3e-8f4a-5b6c7d8e9f0a",
        "next",
      );
      await settle([reopened, laptop]);
      expect(reader.shown).toEqual(permanent ? ["next"] : ["first", "next"]);
    },
  );

  it("retires a repeated post even when its original row is behind the cursor", async () => {
    const srv = standInServer([
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ]);
    const cid = "7d8e9f0a-1b2c-4d3e-8f4a-5b6c7d8e9f0a";
    const invoke = srv.api(PHONE);
    let posts = 0;
    const api = async (method, path, body) => {
      if (body?.client_message_id === cid) {
        posts++;
        const payload = srv.log.find((row) => row.client_message_id === cid);
        if (payload) return { status: 200, body: { data: { payload } } };
      }
      return invoke(method, path, body);
    };
    const phone = await open(
      { ...srv, api: () => api },
      memoryStore(),
      recorder(),
      PHONE,
      ALICE,
    );
    const reader = recorder();
    const laptop = await open(srv, memoryStore(), reader, LAPTOP, BOB);
    await phone.start(CONVERSATION);
    await settle([phone, laptop]);
    for (let i = 0; i < 2; i++) {
      await phone.send(CONVERSATION, cid, "retry");
      await settle([phone, laptop]);
    }
    expect(posts).toBe(2);
    expect(reader.shown).toEqual(["retry"]);
  });

  it("takes more work after a request fails", async () => {
    const srv = standInServer([
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ]);
    let down = false;
    const flaky = (device) => {
      const api = srv.api(device);
      return async (method, path, body) => {
        if (down) throw new TypeError("Failed to fetch");
        return api(method, path, body);
      };
    };
    const [phoneRec, laptopRec] = [recorder(), recorder()];
    const server = { ...srv, api: flaky };
    const phone = await open(server, memoryStore(), phoneRec, PHONE, ALICE);
    const laptop = await open(server, memoryStore(), laptopRec, LAPTOP, BOB);
    await phone.start(CONVERSATION);
    await settle([phone, laptop]);

    down = true;
    await expect(phone.tick(CONVERSATION)).rejects.toThrow("Failed to fetch");
    down = false;
    await phone.send(
      CONVERSATION,
      "7d8e9f0a-1b2c-4d3e-8f4a-5b6c7d8e9f0a",
      "after the outage",
    );
    await settle([phone, laptop]);

    expect(laptopRec.shown).toEqual(["after the outage"]);
  });
});

describe("independent device approval (DEV-07)", () => {
  it("refuses a new unsigned device or a replaced key even after a restart", async () => {
    const devices = [
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ];
    const srv = standInServer(devices);
    const first = memoryStore();
    const phone = await open(srv, first, recorder(), PHONE, ALICE);
    const laptop = await open(srv, memoryStore(), recorder(), LAPTOP, BOB);
    await phone.start(CONVERSATION);
    await settle([phone, laptop]);
    const count = srv.log.length;
    const extra = "4d3e4f50-6172-4839-a4b5-c6d7e8f9a0b1";
    devices.push([extra, BOB]);
    await open(srv, memoryStore(), recorder(), extra, BOB);
    const resumed = await open(srv, first, recorder(), PHONE, ALICE);
    await expect(resumed.tick(CONVERSATION)).rejects.toThrow(
      "Device approval required",
    );
    devices.pop();
    srv.keys[LAPTOP] = srv.keys[extra];
    await expect(resumed.send(CONVERSATION, extra, "private")).rejects.toThrow(
      "Device approval required",
    );
    expect(srv.log).toHaveLength(count);
  });

  it("rolls back a Welcome whose actual signer differs from the contact pin", async () => {
    const srv = standInServer([
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ]);
    const phone = await open(srv, memoryStore(), recorder(), PHONE, ALICE);
    const store = memoryStore();
    const laptop = await open(srv, store, recorder(), LAPTOP, BOB);
    await phone.start(CONVERSATION);
    await phone.tick(CONVERSATION);
    await phone.idle();
    expect(srv.log.some((row) => row.welcome)).toBe(true);
    const replacement = new core.Core(PHONE, ALICE);
    srv.keys[PHONE].signature_key = JSON.parse(
      replacement.identity(),
    ).signature_key;
    replacement.free();
    await expect(laptop.tick(CONVERSATION)).rejects.toThrow(
      "Device approval required",
    );
    const rolledBack = core.Core.load(
      store.items.get(`famichat:core:${LAPTOP}`),
    );
    expect(JSON.parse(rolledBack.recipients(CONVERSATION))).toEqual([]);
    rolledBack.free();
  });

  it("rejects a valid replacement KeyPackage for the same id before posting a Welcome", async () => {
    const srv = standInServer([
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ]);
    const warnings = [];
    const phone = await open(
      srv,
      memoryStore(),
      { on: { unverified: (c) => warnings.push(c) } },
      PHONE,
      ALICE,
    );
    await open(srv, memoryStore(), recorder(), LAPTOP, BOB);
    const other = new core.Core(LAPTOP, BOB);
    srv.keyPackages[LAPTOP] = [other.keyPackage(now(), false)];
    other.free();
    await phone.start(CONVERSATION);
    // The claim is made by the independent wait_elapsed turn.
    await phone.tick(CONVERSATION);
    await phone.idle();
    expect(warnings).toEqual([CONVERSATION]);
    expect(srv.log).toHaveLength(0);
  });
});

// req: DEV-07
describe("independent first contact", () => {
  async function pair() {
    const srv = standInServer([
      [PHONE, ALICE],
      [LAPTOP, BOB],
    ]);
    const left = memoryStore(),
      right = memoryStore();
    const phone = await open(srv, left, recorder(), PHONE, ALICE);
    const laptop = await open(srv, right, recorder(), LAPTOP, BOB);
    await phone.start(CONVERSATION);
    await settle([phone, laptop]);
    const compare = (store, device, user, peer) =>
      contactCheck(
        store,
        {
          device_id: device,
          user_id: user,
          signature_key: srv.keys[device].signature_key,
        },
        peer,
        async () => srv.state(),
      );
    return {
      srv,
      left,
      phone,
      laptop,
      a: () => compare(left, PHONE, ALICE, BOB),
      b: () => compare(right, LAPTOP, BOB, ALICE),
    };
  }

  it("binds the same device sets on both screens and refuses self-scans", async () => {
    const { a, b } = await pair();
    const one = await a(),
      two = await b();
    expect(one.code).toBe(two.code);
    expect(one.matches(two.qr)).toBe(true);
    expect(one.matches(one.qr)).toBe(false);
    expect(one.matches(`${two.qr}0`)).toBe(false);
    await one.confirm();
    expect((await a()).status).toBe("checked");
    expect((await b()).status).toBe("unchecked");
  });

  it("pauses across restarts, rejects stale confirmation and releases only after rechecking", async () => {
    const { a, srv, left, phone, laptop } = await pair();
    const initial = await a();
    await (await a()).pause();
    await expect(initial.confirm()).rejects.toThrow();
    expect((await a()).status).toBe("paused");
    const count = srv.log.length;
    const id = "4a5b6c7d-8e9f-4a0b-9c1d-2e3f4a5b6c7d";
    await expect(phone.send(CONVERSATION, id, "held")).rejects.toThrow(
      "paused",
    );
    const again = await open(srv, left, recorder(), PHONE, ALICE);
    await expect(again.send(CONVERSATION, id, "held")).rejects.toThrow(
      "paused",
    );
    expect(srv.log).toHaveLength(count);
    await (await a()).confirm();
    await again.send(CONVERSATION, id, "held");
    await settle([again, laptop]);
    expect(srv.log).toHaveLength(count + 1);
  });

  it("a changed identity cannot be accepted through an open dialog or replace a pin", async () => {
    const { a, srv } = await pair();
    const first = await a();
    const saved = srv.keys[LAPTOP];
    const replacement = new core.Core(LAPTOP, BOB);
    srv.keys[LAPTOP] = {
      signature_key: JSON.parse(replacement.identity()).signature_key,
      approval: null,
    };
    replacement.free();
    await expect(first.confirm()).rejects.toThrow();
    await expect(a()).rejects.toThrow();
    srv.keys[LAPTOP] = saved;
    expect((await a()).status).toBe("unchecked");
  });
});
