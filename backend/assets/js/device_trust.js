// DEV-07. A roster describes membership. Only this local view can authenticate
// an additional device. Pins span conversations and survive a core restart.
export class UnverifiedDevice extends Error {
  constructor() {
    super("Device approval required");
  }
}

function requireTrust(ok) {
  if (!ok) throw new UnverifiedDevice();
}

const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
function identity({ device_id, user_id, signature_key }) {
  requireTrust(
    typeof device_id === "string" &&
      typeof user_id === "string" &&
      uuid.test(device_id) &&
      uuid.test(user_id),
  );
  requireTrust(
    typeof signature_key === "string" &&
      /^[A-Za-z0-9+/]{43}=$/.test(signature_key) &&
      btoa(atob(signature_key)) === signature_key,
  );
  return { device_id, user_id, signature_key };
}

function pin(pins, entry) {
  const id = entry.device_id;
  const known = pins.get(id);
  if (known) {
    requireTrust(
      known.user_id === entry.user_id &&
        known.signature_key === entry.signature_key,
    );
    return;
  }
  for (const prior of pins.values())
    requireTrust(prior.signature_key !== entry.signature_key);
  pins.set(id, entry);
}

function verifies(device, signer, target, signature) {
  return (
    typeof signature === "string" &&
    signature.length === 88 &&
    device.verifies(JSON.stringify(signer), JSON.stringify(target), signature)
  );
}

// Only call in response to a local user gesture on the approving device.
// Do not accept requests over the network or the chat BroadcastChannel.
export function approveRequest(device, request) {
  const target = identity(JSON.parse(request));
  const signer = JSON.parse(device.identity());
  const signature = device.approve(JSON.stringify(target));
  return JSON.stringify({ signer, signature });
}

// Contact decisions are local to this browser and apply across chats.
// Include both people's full active device sets, independent of roster order.
// A name, account session or approval alone never marks anyone as checked.
function binding(me, user, members) {
  const entries = [...members.values()].filter(
    (p) => p.user_id === me.user_id || p.user_id === user,
  );
  requireTrust(user !== me.user_id && entries.some((p) => p.user_id === user));
  entries.sort((a, b) => (a.device_id < b.device_id ? -1 : 1));
  return JSON.stringify([
    "famichat-contact-v1",
    entries.map((p) => [p.user_id, p.device_id, p.signature_key]),
  ]);
}

const recordKey = (me, user) =>
  `famichat:contact:${me.user_id}:${me.device_id}:${user}`;

// Called only by a local gesture. Recheck the exact displayed identities on
// confirmation. A mismatch must still be recordable when the network is down.
export async function contactCheck(store, me, user, readRoster) {
  requireTrust(!store.volatile && uuid.test(user) && user !== me.user_id);
  const key = recordKey(me, user);
  const readBinding = async () => {
    const pins = new Map(
      JSON.parse(
        (await store.get(`famichat:trust:${me.user_id}:${me.device_id}`)) ??
          "[]",
      ).map((p) => [p.device_id, identity(p)]),
    );
    pin(pins, identity(me));
    const state = await readRoster();
    const members = new Map();
    for (const row of state.roster) {
      if (row.user_id !== me.user_id && row.user_id !== user) continue;
      const entry = identity({
        ...row,
        signature_key: state.device_keys?.[row.device_id]?.signature_key,
      });
      requireTrust(pins.has(entry.device_id) && !members.has(entry.device_id));
      pin(pins, entry);
      members.set(entry.device_id, entry);
    }
    requireTrust(members.has(me.device_id));
    return binding(me, user, members);
  };
  const before = await store.get(key);
  const snapshot = await readBinding();
  const bytes = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(snapshot),
  );
  const code = Array.from(new Uint8Array(bytes), (n) =>
    n.toString(16).padStart(2, "0"),
  )
    .join("")
    .toUpperCase();
  const qr = (sender) => `famichat-contact-v1:${sender}:${code}`;
  return {
    code,
    qr: qr(me.user_id),
    matches: (value) => value === qr(user),
    status:
      before == null
        ? "unchecked"
        : before === snapshot
          ? "checked"
          : before.startsWith("paused:")
            ? "paused"
            : "changed",
    pause: () => store.put(key, `paused:${crypto.randomUUID()}`),
    async confirm() {
      requireTrust((await readBinding()) === snapshot);
      await store.replace(key, before, snapshot);
    },
  };
}

export async function deviceTrust(store, me) {
  const key = `famichat:trust:${me.user_id}:${me.device_id}`;
  let pins = new Map(
    JSON.parse((await store.get(key)) ?? "[]").map((p) => [p.device_id, p]),
  );
  pin(pins, identity(me));
  const active = new Map();

  async function persist(next) {
    if (next.size === pins.size) return;
    await store.put(key, JSON.stringify([...next.values()]));
    pins = next;
  }

  return {
    // The response is read directly from the other screen. Never take
    // the parent's identity from a server assertion on this new device.
    async accept(device, response, enroll) {
      const { signer, signature } = JSON.parse(response);
      const parent = identity(signer);
      requireTrust(verifies(device, parent, me, signature));
      const next = new Map(pins);
      pin(next, parent);
      // The physical exchange authenticates the parent independently of
      // Phoenix. A lost enrollment reply must not strand us without its pin.
      await persist(next);
      await enroll({ by: parent.device_id, signature });
    },

    async roster(device, conversationId, state) {
      requireTrust(
        Array.isArray(state?.roster) &&
          Number.isSafeInteger(state.roster_version),
      );
      const prior = active.get(conversationId);
      if (prior && state.roster_version < prior.version) return;
      const next = new Map(pins);
      const members = new Map();
      const pending = new Set();
      const seen = new Set([...pins.values()].map((p) => p.user_id));
      for (const row of state.roster) {
        const proof = state.device_keys?.[row?.device_id];
        requireTrust(row && proof && !members.has(row.device_id));
        const entry = identity({ ...row, signature_key: proof.signature_key });
        members.set(entry.device_id, entry);
        if (pins.has(entry.device_id)) {
          pin(next, entry);
        } else if (proof.approval === null) {
          // First contact only. Never turn a replacement, a second unsigned
          // root, or an empty roster into a new trust anchor for a known user.
          requireTrust(!seen.has(entry.user_id));
          seen.add(entry.user_id);
          pin(next, entry);
        } else {
          pending.add(entry);
        }
      }
      requireTrust(members.has(me.device_id));
      // Resolve chains independently of row order. Unknown signers, cycles
      // and absent/revoked approvers cannot authenticate new leaves.
      while (pending.size) {
        const before = pending.size;
        for (const entry of pending) {
          const approval = state.device_keys[entry.device_id].approval;
          const signer = next.get(approval?.by);
          if (!signer || !members.has(signer.device_id)) continue;
          requireTrust(verifies(device, signer, entry, approval.signature));
          pin(next, entry);
          pending.delete(entry);
        }
        requireTrust(pending.size < before);
      }
      await persist(next);
      active.set(conversationId, { members, version: state.roster_version });
    },

    // Read through to storage so a pause in a different tab also stops
    // retries. Never suppress a membership commit needed to reconcile devices.
    async paused(conversationId) {
      const members = active.get(conversationId)?.members;
      requireTrust(members);
      const users = new Set([...members.values()].map((p) => p.user_id));
      users.delete(me.user_id);
      const peers = [...users];
      const keys = peers.map((user) => recordKey(me, user));
      const records = store.getMany
        ? await store.getMany(keys)
        : await Promise.all(keys.map((key) => store.get(key)));
      return records.some(
        (saved, i) => saved != null && saved !== binding(me, peers[i], members),
      );
    },

    // A forged claim response can have a perfectly valid KeyPackage with
    // the right device id but a different key. Inspect the real MLS tree.
    check(device, conversationId, sending) {
      const recipients = JSON.parse(device.recipients(conversationId));
      const allowed = sending ? active.get(conversationId)?.members : pins;
      if (sending) requireTrust(recipients.length > 0);
      const unique = new Set();
      for (const [id, key] of recipients) {
        requireTrust(
          allowed?.get(id)?.signature_key === key && !unique.has(id),
        );
        unique.add(id);
      }
      return recipients.some(([id]) => id === me.device_id);
    },
    block: (id) => active.delete(id),
    ready: (conversationId) => active.has(conversationId),
  };
}
