/**
 * A small world around the real outbox (the WebAssembly file, through
 * `js/outbox.js`): one sender, a model
 * server, and a connection that can drop. `explore` walks every order of
 * events inside the bounds (breadth first), so the first failure it returns
 * is the shortest one.
 *
 * Faults in the model:
 *   - disconnect: replies in flight are lost. Requests in flight become
 *     "ghosts": the server can still store them later, or never.
 *   - timeout: the sender gives up the wait and sends again, while the first
 *     request is still on its way.
 *   - reject: the server refuses one chosen message every time.
 *
 * The model server stores a message once per client message id (the unique
 * index in Postgres) and replies only after it stored the message.
 */
import { initialState, step as realStep } from "../../js/outbox.js";

const indexOf = (cid) => Number.parseInt(cid, 10);

export function initialWorld() {
  return {
    outbox: initialState(),
    submitted: 0,
    inflight: [], // requests on the live connection, oldest first
    replies: [], // replies on the live connection, oldest first
    ghosts: [], // one queue of requests per dead connection
    log: [], // the server's conversation log: [{ cid }]
    shown: 0, // how many log rows the sender's server list shows
    faults: { disconnect: 0, timeout: 0 },
  };
}

function dispatch(world, event, step) {
  const { state, effects } = step(world.outbox, event);
  const sends = effects
    .filter((effect) => effect.type === "send")
    .map(({ cid, body }) => ({ cid, body }));
  return { ...world, outbox: state, inflight: [...world.inflight, ...sends] };
}

function store(world, request, options) {
  const known = world.log.some((row) => row.cid === request.cid);
  if (known && options.serverDedupes) return world;
  return { ...world, log: [...world.log, { cid: request.cid }] };
}

/** Every step that can happen next: [{ label, world }]. */
export function nextSteps(world, options) {
  const { step, messages, budget, rejectIndex } = options;
  const steps = [];
  const add = (label, next) => steps.push({ label, world: next });
  const rejected = (cid) => indexOf(cid) === rejectIndex;

  if (world.submitted < messages) {
    const cid = String(world.submitted);
    const typed = { ...world, submitted: world.submitted + 1 };
    add(
      `submit ${cid}`,
      dispatch(typed, { type: "submit", cid, body: `text ${cid}` }, step),
    );
  }

  if (!world.outbox.online) {
    add("connect", dispatch(world, { type: "online" }, step));
  } else {
    if (world.faults.disconnect < budget.disconnect) {
      const dropped = {
        ...world,
        ghosts:
          world.inflight.length > 0
            ? [...world.ghosts, world.inflight]
            : world.ghosts,
        inflight: [],
        replies: [],
        faults: { ...world.faults, disconnect: world.faults.disconnect + 1 },
      };
      add("disconnect", dispatch(dropped, { type: "offline" }, step));
    }

    if (world.inflight.length > 0) {
      const [request, ...rest] = world.inflight;
      const base = { ...world, inflight: rest };
      if (rejected(request.cid)) {
        add(`server rejects ${request.cid}`, {
          ...base,
          replies: [...base.replies, { type: "reject", cid: request.cid }],
        });
      } else {
        const stored = store(base, request, options);
        add(`server stores ${request.cid}`, {
          ...stored,
          replies: [...stored.replies, { type: "ack", cid: request.cid }],
        });
      }
    }

    if (world.replies.length > 0) {
      const [reply, ...rest] = world.replies;
      add(
        `reply ${reply.type} ${reply.cid}`,
        dispatch(
          { ...world, replies: rest },
          { ...reply, reason: "refused" },
          step,
        ),
      );
    }

    const sending = world.outbox.entries.find(
      (entry) => entry.status === "sending",
    );
    if (sending && world.faults.timeout < budget.timeout) {
      const waited = {
        ...world,
        faults: { ...world.faults, timeout: world.faults.timeout + 1 },
      };
      add(
        `timeout ${sending.cid}`,
        dispatch(waited, { type: "timeout", cid: sending.cid }, step),
      );
    }

    if (world.shown < world.log.length) {
      const row = world.log[world.shown];
      add(
        `list shows ${row.cid}`,
        dispatch(
          { ...world, shown: world.shown + 1 },
          { type: "shown", cid: row.cid },
          step,
        ),
      );
    }
  }

  world.ghosts.forEach((queue, at) => {
    const [request, ...rest] = queue;
    const ghosts = world.ghosts
      .map((other, index) => (index === at ? rest : other))
      .filter((other) => other.length > 0);
    const base = { ...world, ghosts };
    if (!rejected(request.cid)) {
      add(
        `late request ${request.cid} is stored`,
        store(base, request, options),
      );
    }
    add(`late request ${request.cid} is lost`, base);
  });

  return steps;
}

/** The properties that must hold in every state. Returns a name or null. */
export function brokenProperty(world, options) {
  const logged = world.log.map((row) => indexOf(row.cid));

  // NO DUPLICATE: the log holds each submitted message at most once.
  if (new Set(logged).size !== logged.length) return "NO_DUPLICATE";

  // ORDER: the log holds one sender's messages in the order of submit.
  for (let i = 1; i < logged.length; i += 1) {
    if (logged[i] < logged[i - 1]) return "ORDER";
  }

  // NO DROP: each submitted message is on the screen in every state, in the
  // server list or in the outbox. ONCE: and not in both.
  const inList = new Set(logged.slice(0, world.shown));
  const inOutbox = world.outbox.entries.map((entry) => indexOf(entry.cid));
  for (let i = 0; i < world.submitted; i += 1) {
    const copies =
      (inList.has(i) ? 1 : 0) + inOutbox.filter((x) => x === i).length;
    if (copies === 0) return "NO_DROP";
    if (copies > 1) return "SHOWN_ONCE";
  }

  // NOTHING SENT WHILE OFFLINE.
  if (!world.outbox.online && world.inflight.length > 0) return "SEND_OFFLINE";

  void options;
  return null;
}

/**
 * EVENTUALLY: when the faults stop, every message that the server does not
 * refuse gets into the log and into the server list, and the outbox holds
 * only refused messages. Checked from every state that `explore` reaches.
 */
export function brokenAfterHeal(world, options) {
  const calm = { ...options, budget: { disconnect: 0, timeout: 0 } };
  let current = { ...world, submitted: world.submitted };
  const noMoreTyping = { ...calm, messages: world.submitted };

  for (let round = 0; round < 200; round += 1) {
    const broken = brokenProperty(current, calm);
    if (broken) return broken;
    // Late requests arrive first: the worst case for order and duplicates.
    const steps = nextSteps(current, noMoreTyping);
    const next =
      steps.find((candidate) => candidate.label.endsWith("is stored")) ||
      steps.find((candidate) => !candidate.label.endsWith("is lost"));
    if (!next) break;
    current = next.world;
  }

  const logged = new Set(current.log.map((row) => indexOf(row.cid)));
  for (let i = 0; i < current.submitted; i += 1) {
    if (i !== options.rejectIndex && !logged.has(i)) return "EVENTUALLY_STORED";
  }
  if (current.shown !== current.log.length) return "EVENTUALLY_SHOWN";
  const left = current.outbox.entries.filter(
    (entry) => entry.status !== "failed",
  );
  if (left.length > 0) return "OUTBOX_DRAINS";
  const failed = current.outbox.entries.map((entry) => indexOf(entry.cid));
  if (
    options.rejectIndex !== undefined &&
    options.rejectIndex < current.submitted &&
    !failed.includes(options.rejectIndex)
  ) {
    return "REFUSED_STAYS_VISIBLE";
  }
  return null;
}

/** Walk every reachable state. Returns { states, violation? }. */
export function explore(custom = {}) {
  const options = {
    step: realStep,
    serverDedupes: true,
    messages: 2,
    budget: { disconnect: 1, timeout: 1 },
    rejectIndex: undefined,
    checkHeal: true,
    ...custom,
  };

  const start = initialWorld();
  const seen = new Set([JSON.stringify(start)]);
  let frontier = [{ world: start, trace: [] }];

  while (frontier.length > 0) {
    const nextFrontier = [];
    for (const { world, trace } of frontier) {
      const broken =
        brokenProperty(world, options) ||
        (options.checkHeal ? brokenAfterHeal(world, options) : null);
      if (broken)
        return { states: seen.size, violation: { property: broken, trace } };

      for (const { label, world: next } of nextSteps(world, options)) {
        const key = JSON.stringify(next);
        if (seen.has(key)) continue;
        seen.add(key);
        nextFrontier.push({ world: next, trace: [...trace, label] });
      }
    }
    frontier = nextFrontier;
  }

  return { states: seen.size };
}
