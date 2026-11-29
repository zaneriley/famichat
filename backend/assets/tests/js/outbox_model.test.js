import { beforeAll, describe, expect, it } from "vitest";
import { initialState, ready, step } from "../../js/outbox.js";
import { explore } from "./outbox_model.js";

/**
 * This file runs the outbox as the browser runs it: the WebAssembly file in
 * `wasm/`, through `js/outbox.js`. The same model, in Rust, checks the Rust
 * code directly (`infra/outbox/tests/model.rs`). Both must give the same
 * number of states.
 *
 * The properties (NO_DUPLICATE, ORDER, NO_DROP, SHOWN_ONCE, EVENTUALLY_*) are
 * stated in `outbox_model.js`. A person owns those statements.
 *
 * Part 1 checks the real outbox for every order of events inside the bounds.
 * Part 2 plants one bug at a time. Each planted bug MUST make a property
 * fail. If one passes, the model check is too weak to trust.
 */

beforeAll(() => ready);

describe("outbox, every order of events inside the bounds", () => {
  it.each([
    [
      "3 messages, 2 disconnects, 2 timeouts",
      { messages: 3, budget: { disconnect: 2, timeout: 2 } },
      10373,
    ],
    [
      "4 messages, 3 disconnects, 2 timeouts",
      { messages: 4, budget: { disconnect: 3, timeout: 2 } },
      87162,
    ],
    [
      "5 messages, 2 disconnects, 1 timeout",
      { messages: 5, budget: { disconnect: 2, timeout: 1 } },
      17306,
    ],
    [
      "4 messages, 2 disconnects, 1 timeout, the server refuses the second",
      { messages: 4, budget: { disconnect: 2, timeout: 1 }, rejectIndex: 1 },
      5542,
    ],
  ])(
    "%s",
    (_name, options, states) => {
      const result = explore(options);
      console.log(
        `  outbox model: ${_name}: ${result.states} states, ${result.violation ? `VIOLATION ${result.violation.property}` : "no violation"}`,
      );
      expect(result.violation).toBeUndefined();
      // The Rust model gives the same numbers (infra/outbox/tests/model.rs).
      expect(result.states).toBe(states);
    },
    120_000,
  );
});

// Each planted bug wraps the real `step` and breaks one rule.
const without = {
  // Rule 2 broken on the server: no unique index on the client message id.
  "server stores a repeated client message id": {
    options: { serverDedupes: false },
    expected: ["NO_DUPLICATE"],
  },

  // Rule 2 broken on the client: a retry gets a new id.
  "a retry uses a new client message id": {
    options: {
      step: (state, event) => {
        const result = step(state, event);
        if (!["timeout", "offline", "online"].includes(event.type))
          return result;
        const wasSending = new Set(
          state.entries.filter((e) => e.status === "sending").map((e) => e.cid),
        );
        const rename = (cid) => (wasSending.has(cid) ? `${cid}-again` : cid);
        return {
          state: {
            ...result.state,
            entries: result.state.entries.map((e) => ({
              ...e,
              cid: rename(e.cid),
            })),
          },
          effects: result.effects.map((e) => ({ ...e, cid: rename(e.cid) })),
        };
      },
    },
    expected: ["NO_DUPLICATE", "SHOWN_ONCE"],
  },

  // Rule 3 broken: all queued messages are sent at once.
  "more than one message is in flight": {
    options: {
      step: (state, event) => {
        const result = step(state, event);
        if (!result.state.online) return result;
        const queued = result.state.entries.filter(
          (e) => e.status === "queued",
        );
        return {
          state: {
            ...result.state,
            entries: result.state.entries.map((e) =>
              e.status === "queued" ? { ...e, status: "sending" } : e,
            ),
          },
          effects: [
            ...result.effects,
            ...queued.map(({ cid, body }) => ({ type: "send", cid, body })),
          ],
        };
      },
    },
    expected: ["ORDER"],
  },

  // Rule 4 broken: the entry is dropped when it is sent.
  "an entry is dropped when it is sent": {
    options: {
      step: (state, event) => {
        const result = step(state, event);
        return {
          ...result,
          state: {
            ...result.state,
            entries: result.state.entries.filter((e) => e.status !== "sending"),
          },
        };
      },
    },
    expected: ["NO_DROP"],
  },

  // Rule 4 broken: the entry is dropped at the reply, before the list shows it.
  "an entry is dropped at the reply": {
    options: {
      step: (state, event) => {
        const result = step(state, event);
        return {
          ...result,
          state: {
            ...result.state,
            entries: result.state.entries.filter((e) => e.status !== "acked"),
          },
        };
      },
    },
    expected: ["NO_DROP"],
  },

  // No retry: a message in flight at a disconnect is not sent again.
  "a message in flight at a disconnect is not sent again": {
    options: {
      step: (state, event) => {
        if (event.type !== "offline" && event.type !== "online")
          return step(state, event);
        return {
          state: { ...state, online: event.type === "online" },
          effects: [],
        };
      },
    },
    expected: ["EVENTUALLY_STORED", "OUTBOX_DRAINS"],
  },

  // A refused message disappears without a word.
  "a refused message is removed": {
    options: {
      rejectIndex: 0,
      step: (state, event) => {
        const result = step(state, event);
        return {
          ...result,
          state: {
            ...result.state,
            entries: result.state.entries.filter((e) => e.status !== "failed"),
          },
        };
      },
    },
    expected: ["NO_DROP", "REFUSED_STAYS_VISIBLE"],
  },
};

describe("planted bugs: each one must break a property", () => {
  it.each(Object.entries(without))(
    "%s",
    (name, { options, expected }) => {
      const result = explore({
        messages: 2,
        budget: { disconnect: 1, timeout: 1 },
        ...options,
      });
      console.log(
        `  planted bug: ${name}: ${result.violation ? `${result.violation.property} after ${result.violation.trace.length} steps: ${result.violation.trace.join(" -> ")}` : "NOT FOUND"}`,
      );
      expect(result.violation).toBeDefined();
      expect(expected).toContain(result.violation.property);
    },
    120_000,
  );
});

describe("outbox, single rules", () => {
  it("takes the text as an argument and ignores a blank text", () => {
    let { state } = step(initialState(), {
      type: "submit",
      cid: "a",
      body: "   ",
    });
    expect(state.entries).toEqual([]);
    ({ state } = step(state, { type: "submit", cid: "a", body: "hello" }));
    expect(state.entries).toEqual([
      { cid: "a", body: "hello", at: undefined, status: "queued" },
    ]);
  });

  it("keeps a restored entry in front of a new one and sends it again", () => {
    let { state } = step(initialState(), {
      type: "submit",
      cid: "new",
      body: "new",
    });
    ({ state } = step(state, {
      type: "restore",
      entries: [{ cid: "old", body: "old", status: "sending" }],
    }));
    const { state: online, effects } = step(state, { type: "online" });
    expect(effects).toEqual([{ type: "send", cid: "old", body: "old" }]);
    expect(online.entries.map((e) => e.cid)).toEqual(["old", "new"]);
  });
});
