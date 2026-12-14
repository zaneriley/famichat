// Run from backend. Never log the synthetic client saves sent through stdin.
import assert from "node:assert/strict";
import { createHash, createHmac } from "node:crypto";
import { readFileSync } from "node:fs";
import { execFileSync, spawnSync } from "node:child_process";
import {
  ALICE,
  BOB,
  PHONE,
  LAPTOP,
  CONVERSATION,
  server,
  host,
} from "../assets/tests/js/fixture-core.mjs";
import { Core, initSync } from "../assets/wasm/core/famichat_mls_core.js";

const artifact = "assets/wasm/core/famichat_mls_core_bg.wasm";
const probe = process.argv[2];
const revision = process.argv[3];
assert.match(revision, /^[0-9a-f]{40}$/);
assert.ok(probe, "pass the compiled suite_probe path");
const sha256 = (path) =>
  createHash("sha256").update(readFileSync(path)).digest("hex");
const now = () => Math.floor(Date.now() / 1000);
initSync({ module: readFileSync(artifact) });

function native(request) {
  const result = spawnSync(probe, [], {
    input: JSON.stringify(request),
    encoding: "utf8",
  });
  assert.equal(
    result.status,
    0,
    "native core or validator refused the fixture",
  );
  return JSON.parse(result.stdout);
}

class Native {
  constructor(device, user) {
    this.state = native({
      device,
      user,
      now: now(),
      conversation: CONVERSATION,
    });
  }
  step(conversation, time, event) {
    this.state = native({
      saved: this.state.saved,
      conversation,
      now: time,
      event,
    });
    return this.state.output;
  }
  identity() {
    return this.state.identity;
  }
  recipients() {
    return this.state.recipients;
  }
}

function exchange(nativeStarts) {
  const peers = [
    [PHONE, ALICE],
    [LAPTOP, BOB],
  ];
  const srv = server(peers);
  const cores = {},
    keys = {};
  for (const [device, user] of peers) {
    const local = (device === PHONE) === nativeStarts;
    const core = (cores[device] = local
      ? new Native(device, user)
      : new Core(device, user));
    const pkg = local ? core.state.output : core.keyPackage(now(), false);
    const bytes = Buffer.from(pkg, "base64");
    // MLSMessage version, KeyPackage wire format, package version, suite.
    assert.equal(bytes.subarray(0, 8).toString("hex"), "000100050001004f");
    keys[device] = JSON.parse(core.identity()).signature_key;
    assert.equal(native({ package: pkg }), keys[device]);
    for (const other of [1, 0x10]) {
      bytes.writeUInt16BE(other, 6);
      assert.equal(native({ package: bytes.toString("base64") }), null);
    }
    srv.upload(device, [pkg]);
  }
  const h = host(srv, cores, { restart: false });
  h.step(PHONE, { type: "new_conversation" });
  h.settle();
  for (const [id, text, cid] of [
    [PHONE, "first", ALICE],
    [LAPTOP, "second", BOB],
  ]) {
    h.step(id, { type: "send", client_message_id: cid, text });
    h.settle();
  }
  assert.deepEqual(h.seen[PHONE], ["second"]);
  assert.deepEqual(h.seen[LAPTOP], ["first"]);
  assert.deepEqual(
    srv.log.map((r) => [r.kind, r.epoch]),
    [
      ["commit", 0],
      ["application", 1],
      ["application", 1],
    ],
  );
  for (const core of Object.values(cores)) {
    assert.deepEqual(
      JSON.parse(core.recipients(CONVERSATION)).sort(),
      Object.entries(keys).sort(),
    );
  }
  const first = srv.log[0];
  const summary = native({
    group_info: first.group_info,
    commit: first.ciphertext,
  });
  assert.deepEqual(summary, {
    before: [keys[PHONE]],
    after: [keys[PHONE], keys[LAPTOP]],
    added: [keys[LAPTOP]],
    removed: [],
    epochs: [0, 1],
  });
  return {
    creator: nativeStarts ? "native" : "wasm",
    epochs: summary.epochs,
    members: summary.after.length,
    delivered: 2,
  };
}

// OpenMLS b792393d8a710632c42cce2a6462d99cac48363c, openmls/test_vectors/
// key-schedule-pq.json, suite 79. Independently recompute the SHA-256 schedule
// only. No claim of KEM interoperability or of executing OpenMLS's internal KAT.
function schedule(vector) {
  const hex = (value) => Buffer.from(value, "hex");
  const mac = (key, data) => createHmac("sha256", key).update(data).digest();
  const expand = (key, label, context = Buffer.alloc(0)) => {
    const bytes = Buffer.from("MLS 1.0 " + label);
    // Both contexts here fit in a single or two-byte MLS variable length.
    const n = context.length;
    assert.ok(n < 16384 && bytes.length < 64);
    const length = Buffer.from(n < 64 ? [n] : [64 + (n >> 8), n & 255]);
    return mac(
      key,
      Buffer.concat([
        Buffer.from([0, 32, bytes.length]),
        bytes,
        length,
        context,
        Buffer.of(1),
      ]),
    );
  };
  assert.equal(vector.cipher_suite, 79);
  assert.equal(vector.epochs.length, 2);
  let init = hex(vector.initial_init_secret);
  for (const [index, e] of vector.epochs.entries()) {
    const ctx = hex(e.group_context);
    assert.equal(ctx.readUInt16BE(2), 79);
    assert.deepEqual(
      ctx.subarray(5, 5 + hex(vector.group_id).length),
      hex(vector.group_id),
    );
    assert.equal(
      ctx.readBigUInt64BE(5 + hex(vector.group_id).length),
      BigInt(index),
    );
    const join = expand(mac(init, hex(e.commit_secret)), "joiner", ctx);
    assert.deepEqual(join, hex(e.joiner_secret));
    const member = mac(join, hex(e.psk_secret));
    assert.deepEqual(expand(member, "welcome"), hex(e.welcome_secret));
    const epoch = expand(member, "epoch", ctx);
    for (const [field, label] of Object.entries({
      init_secret: "init",
      sender_data_secret: "sender data",
      encryption_secret: "encryption",
      exporter_secret: "exporter",
      epoch_authenticator: "authentication",
      external_secret: "external",
      confirmation_key: "confirm",
      membership_key: "membership",
      resumption_psk: "resumption",
    })) {
      assert.deepEqual(expand(epoch, label), hex(e[field]));
    }
    init = hex(e.init_secret);
  }
}
const vector = JSON.parse(readFileSync("scripts/fixtures/schedule-004f.json"));
schedule(vector);
const broken = structuredClone(vector);
broken.epochs[1].confirmation_key = "00".repeat(32);
assert.throws(() => schedule(broken), assert.AssertionError);
const command = (c, ...args) =>
  execFileSync(c, args, { encoding: "utf8" }).trim();
function features(pkg, target) {
  const lines = command(
    "cargo",
    "tree",
    "--manifest-path",
    "infra/Cargo.toml",
    "--locked",
    "-p",
    pkg,
    "--target",
    target,
    "-e",
    "normal",
    "--prefix",
    "none",
    "--format",
    "{p} {f}",
  ).split("\n");
  const crates = [
    ...new Set(
      lines
        .filter((l) => l.startsWith("openmls"))
        .map((l) => l.replace(/ \(\*\)$/, "")),
    ),
  ].sort();
  assert.ok(
    crates.some(
      (l) =>
        l.startsWith("openmls v0.10.0-rc.1 ") &&
        l.includes("draft-ietf-mls-pq-ciphersuites"),
    ),
  );
  return { target, crates };
}
const cpu = command("rustc", "-vV").match(/^host: (.+)$/m)[1];
console.log(
  JSON.stringify(
    {
      revision,
      suite: "MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519",
      wire: "0x004f",
      rust: command("rustc", "--version"),
      wasmBindgen: command("wasm-bindgen", "--version"),
      node: process.version,
      native: features("famichat_mls_test_client", cpu),
      wasm: features("famichat_mls_core", "wasm32-unknown-unknown"),
      validator: features("famichat_mls_validator", cpu),
      sha256: {
        nativeProbe: sha256(probe),
        wasm: sha256(artifact),
        binding: sha256(artifact.replace("_bg.wasm", ".js")),
        lock: sha256("infra/Cargo.lock"),
      },
      scheduleEpochs: vector.epochs.length,
      exchanges: [exchange(true), exchange(false)],
      limits:
        "Same OpenMLS implementation. Independent hybrid interoperability, 0x0010, KEM and signature vectors untested.",
    },
    null,
    2,
  ),
);
