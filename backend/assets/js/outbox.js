/**
 * Outbox: the sender's list of messages that the server has not yet shown.
 *
 * This module is pure. It has no DOM, no socket, no clock and no storage.
 * `step(state, event)` returns the next state and the effects to run. The hook
 * (`hooks/message_channel_hook.js`) runs the effects and feeds events back.
 * `tests/js/outbox_model.test.js` runs this same function against a model
 * server and a faulty network, for every order of events inside a bound.
 *
 * Rules (each one has a planted-bug test that fails without it):
 *   1. The text is an argument of `submit`. It is never read from a copy.
 *   2. Each message gets one client message id (`cid`) for its whole life.
 *      A retry sends the same `cid`, so the server stores it once.
 *   3. Only one message is in flight. The next one waits for the reply.
 *      Without this, a late request from a dead connection can break order.
 *   4. An entry leaves the outbox only when the server list shows it
 *      (`shown`), or when the person discards a failed entry.
 *
 * Entry status:
 *   queued   waiting for its turn or for the connection
 *   sending  sent on this connection, no reply yet
 *   acked    the server stored it; the server list does not show it yet
 *   failed   the server refused it; it stays visible until retry or discard
 */

export const initialState = () => ({ entries: [], online: false });

const replaceEntry = (entries, cid, change) =>
  entries.map((entry) => (entry.cid === cid ? { ...entry, ...change } : entry));

const requeueSending = (entries) =>
  entries.map((entry) =>
    entry.status === "sending" ? { ...entry, status: "queued" } : entry,
  );

function apply(state, event) {
  const { entries } = state;
  const entry = entries.find((candidate) => candidate.cid === event.cid);

  switch (event.type) {
    case "submit": {
      if (typeof event.body !== "string" || event.body.trim() === "") {
        return state;
      }
      if (entry) return state;
      return {
        ...state,
        entries: [
          ...entries,
          { cid: event.cid, body: event.body, at: event.at, status: "queued" },
        ],
      };
    }

    // Entries loaded from storage after a reload. They keep their order.
    case "restore": {
      const known = new Set(entries.map((candidate) => candidate.cid));
      const restored = event.entries
        .filter((candidate) => !known.has(candidate.cid))
        .map(({ cid, body, at, status, reason }) =>
          status === "failed"
            ? { cid, body, at, status, reason }
            : { cid, body, at, status: "queued" },
        );
      return { ...state, entries: [...restored, ...entries] };
    }

    case "online":
      return { online: true, entries: requeueSending(entries) };

    case "offline":
      return { online: false, entries: requeueSending(entries) };

    case "ack": {
      if (!entry || entry.status === "acked") return state;
      return {
        ...state,
        entries: replaceEntry(entries, event.cid, {
          status: "acked",
          reason: undefined,
        }),
      };
    }

    case "reject": {
      if (!entry || entry.status !== "sending") return state;
      return {
        ...state,
        entries: replaceEntry(entries, event.cid, {
          status: "failed",
          reason: event.reason,
        }),
      };
    }

    // No reply in time. Send the same cid again.
    case "timeout": {
      if (!entry || entry.status !== "sending") return state;
      return {
        ...state,
        entries: replaceEntry(entries, event.cid, { status: "queued" }),
      };
    }

    // The server list now shows this message, so the server has stored it.
    // This can come before the reply (after a reconnect, for example).
    case "shown": {
      if (!entry) return state;
      return {
        ...state,
        entries: entries.filter((candidate) => candidate.cid !== event.cid),
      };
    }

    case "retry": {
      if (!entry || entry.status !== "failed") return state;
      return {
        ...state,
        entries: replaceEntry(entries, event.cid, {
          status: "queued",
          reason: undefined,
        }),
      };
    }

    case "discard": {
      if (!entry || entry.status !== "failed") return state;
      return {
        ...state,
        entries: entries.filter((candidate) => candidate.cid !== event.cid),
      };
    }

    default:
      return state;
  }
}

// Rule 3: send the oldest queued entry, and only when nothing is in flight.
function pump(state) {
  if (!state.online) return { state, effects: [] };
  if (state.entries.some((entry) => entry.status === "sending")) {
    return { state, effects: [] };
  }

  const next = state.entries.find((entry) => entry.status === "queued");
  if (!next) return { state, effects: [] };

  return {
    state: {
      ...state,
      entries: replaceEntry(state.entries, next.cid, { status: "sending" }),
    },
    effects: [{ type: "send", cid: next.cid, body: next.body }],
  };
}

export function step(state, event) {
  return pump(apply(state, event));
}

/** The entries a person must still see below the server list. */
export const visibleEntries = (state) => state.entries;

/** The entries to keep across a reload. An acked entry is on the server. */
export const storedEntries = (state) =>
  state.entries.filter((entry) => entry.status !== "acked");
