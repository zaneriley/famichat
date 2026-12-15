const assert = require("node:assert/strict");
const test = require("node:test");
const { simulate, resolveTap } = require("./decision");

const post = {
  status: 201,
  chat: "family",
  sender: "A",
  id: "first",
  kind: "application",
};
const phone = {
  person: "B",
  device: "phone",
  chat: "family",
  deviceActive: true,
  optedIn: true,
  joinedByEntry: true,
  memberNow: true,
  messagePresent: true,
  unexpired: true,
  muted: false,
  onlineHere: false,
};

test("compare today's envelope with an honest eligibility hint", () => {
  // The event name stays on the sending device. Only the simulation
  // receives the proposed boolean, separately from the opaque post.
  const events = [
    ["text", true],
    ["reply", true],
    ["attachment", true],
    ["edit", false],
    ["reaction", false],
    ["unknown", undefined],
  ];

  function alerts(requireHint) {
    const admit = simulate({ requireHint });
    return events
      .filter(([, hint], i) => admit({ ...post, id: i }, phone, hint)?.(phone))
      .map(([name]) => name);
  }
  assert.deepEqual(
    alerts(false),
    events.map(([name]) => name),
  );
  assert.deepEqual(alerts(true), ["text", "reply", "attachment"]);
});

test("a positive hint cannot prove what an encrypted event contains", () => {
  const admit = simulate({ requireHint: true });
  // A mislabeled reaction is indistinguishable from an eligible text.
  assert.deepEqual(admit(post, phone, true)(phone), {
    title: "FamiChat",
    body: "New message",
  });
  for (const change of [
    { follows: true },
    { kind: "commit" },
    { kind: "unknown" },
    { status: 413 },
    { sender: "B" },
  ]) {
    const fresh = simulate({ requireHint: true });
    assert.equal(fresh({ ...post, ...change }, phone, true), undefined);
  }
});

test("an original send gets one decision per device, scoped to its conversation", () => {
  const admit = simulate({ requireHint: true });
  const retry = { ...post, status: 200 };
  assert.equal(admit(retry, phone, true), undefined);
  const dispatch = admit(post, phone, true);
  assert.equal(admit(post, phone, true), undefined);
  assert.ok(dispatch(phone));
  assert.equal(dispatch(phone), undefined);
  assert.equal(admit(retry, phone, true), undefined);
  const tablet = { ...phone, device: "tablet" };
  assert.ok(admit(post, tablet, true)(tablet));
  const other = { ...phone, chat: "direct" };
  assert.ok(admit({ ...post, chat: "direct" }, other, true)(other));
});

test("a retry cannot upgrade a silent or missing hint", () => {
  for (const hint of [undefined, false, null, 1, "true"]) {
    const admit = simulate({ requireHint: true });
    assert.equal(admit(post, phone, hint), undefined);
    assert.equal(admit({ ...post, status: 200 }, phone, true), undefined);
    assert.equal(admit(post, phone, true), undefined);
  }
});

test("dispatch is bound to the original person, device and chat", () => {
  for (const change of [
    { person: "C" },
    { device: "other" },
    { chat: "other" },
  ]) {
    const send = simulate({ requireHint: true })(post, phone, true);
    assert.equal(send({ ...phone, ...change }), undefined);
    assert.equal(send(phone), undefined);
  }
});

test("changes in access, mute or foreground state can cancel but never revive an alert", () => {
  // Include removal followed by rejoining (memberNow but no access at
  // the entry), an erased message, and the app opening just before dispatch.
  const controls = [
    "deviceActive",
    "optedIn",
    "joinedByEntry",
    "memberNow",
    "messagePresent",
    "unexpired",
    "muted",
    "onlineHere",
  ];
  const states = Array.from({ length: 2 ** controls.length }, (_, mask) => {
    const target = { ...phone };
    controls.forEach((key, i) => {
      if (mask & (1 << i)) target[key] = !phone[key];
    });
    return target;
  });
  for (const requireHint of [false, true]) {
    // Only the all-clear state admits work. A denial has no dispatch phase.
    for (const before of states.slice(1)) {
      const admit = simulate({ requireHint });
      assert.equal(admit(post, before, true), undefined);
      assert.equal(admit(post, phone, true), undefined);
    }
    for (const after of states) {
      const admit = simulate({ requireHint });
      const dispatch = admit(post, phone, true);
      assert.equal(Boolean(dispatch(after)), after === states[0]);
      assert.equal(dispatch(phone), undefined);
      assert.equal(admit(post, phone, true), undefined);
    }
  }
});

test("an old tap can only open its original, still accessible message", () => {
  const current = { ...phone, id: post.id, onlineHere: true };
  assert.deepEqual(resolveTap(post, phone, current), {
    chat: post.chat,
    id: post.id,
  });
  for (const change of [
    { person: "C" },
    { device: "other" },
    { chat: "other" },
    { id: "other" },
    { deviceActive: false },
    { memberNow: false },
    { joinedByEntry: false },
    { messagePresent: false },
    { unexpired: false },
  ]) {
    assert.equal(resolveTap(post, phone, { ...current, ...change }), undefined);
  }
});
