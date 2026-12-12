// Shared test server for WASM and mixed native/WASM exchanges.
export const CONVERSATION = "6f0e1c4a-2b9d-4e57-8a31-0c5d7e9f1a23";
export const ALICE = "0b1c2d3e-4f50-4617-8293-a4b5c6d7e8f9";
export const BOB = "1c2d3e4f-5061-4728-93a4-b5c6d7e8f9a0";
export const PHONE = "2d3e4f50-6172-4839-a4b5-c6d7e8f9a0b1";
export const LAPTOP = "3e4f5061-7283-494a-b5c6-d7e8f9a0b1c2";

const now = () => Math.floor(Date.now() / 1000);

/** The server, as far as two devices in order need it. */
export function server(devices) {
  const log = [];
  const keyPackages = {};
  let epoch = null;
  return {
    upload(device, key_packages) {
      keyPackages[device] = [...key_packages];
    },
    state() {
      return {
        security_epoch: epoch,
        roster_version: 1,
        roster: devices.map(([device_id, user_id]) => ({ device_id, user_id })),
        group_orphaned: false,
        latest_message_seq: log.length,
      };
    },
    post(device, body) {
      const isCommit = body.kind === "commit";
      const rowEpoch = isCommit ? (epoch ?? 0) : epoch;
      log.push({
        ...body,
        message_seq: log.length + 1,
        epoch: rowEpoch,
        sender_device_id: device,
      });
      if (isCommit) epoch = rowEpoch + 1;
    },
    rows(after) {
      return log.filter((row) => row.message_seq > after);
    },
    claim(device_ids) {
      return device_ids.map((device_id) => ({
        device_id,
        key_package: keyPackages[device_id].shift() ?? null,
      }));
    },
    welcomes(device, after) {
      return log
        .filter(
          (row) =>
            row.welcome &&
            row.welcome_device_ids.includes(device) &&
            row.message_seq > after,
        )
        .map(({ message_seq, welcome }) => ({ message_seq, welcome }));
    },
    log,
  };
}

/** Moves JSON between the cores and the server until nothing is left. */
export function host(srv, cores, { restart = false } = {}) {
  const seen = {};
  const read = {};
  const welcomesRead = {};
  for (const id of Object.keys(cores)) {
    seen[id] = [];
    read[id] = 0;
    welcomesRead[id] = 0;
  }
  const queue = [];
  let progress = 0;

  const step = (id, event) => {
    const outputs = JSON.parse(
      cores[id].step(CONVERSATION, now(), JSON.stringify(event)),
    );
    if (restart) cores[id] = cores[id].constructor.load(cores[id].save());
    for (const output of outputs) queue.push([id, output]);
  };

  const giveRows = (id, after) => {
    for (const row of srv.rows(after)) {
      read[id] = Math.max(read[id], row.message_seq);
      progress++;
      step(id, { type: "row", row });
    }
  };

  const carryOut = (id, output) => {
    switch (output.type) {
      case "post":
        progress++;
        srv.post(id, output.body);
        break;
      case "claim_key_packages":
        step(id, {
          type: "key_packages",
          claimed: srv.claim(output.body.device_ids),
        });
        break;
      case "start_wait":
        step(id, { type: "wait_elapsed" });
        break;
      case "fetch_log":
        giveRows(id, output.after);
        break;
      case "fetch_roster":
        step(id, { type: "roster", state: srv.state() });
        break;
      case "fetch_welcome":
        for (const welcome of srv.welcomes(id, welcomesRead[id])) {
          welcomesRead[id] = welcome.message_seq;
          progress++;
          step(id, { type: "welcome", welcome });
        }
        break;
      case "show":
        progress++;
        seen[id].push(output.text);
        break;
      case "sent":
        progress++;
        break;
      default:
        throw new Error(`unexpected output ${JSON.stringify(output)}`);
    }
  };

  const run = () => {
    while (queue.length > 0) carryOut(...queue.shift());
  };

  const settle = () => {
    for (let round = 0; round < 50; round++) {
      run();
      const before = progress;
      for (const id of Object.keys(cores)) {
        giveRows(id, read[id]);
        step(id, { type: "retry" });
        step(id, { type: "roster", state: srv.state() });
      }
      run();
      if (progress === before) return;
    }
    throw new Error("no end after 50 ticks");
  };

  return { step, settle, seen };
}
