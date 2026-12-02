#!/usr/bin/env node
// Writes a chat history for the agent walkthrough, in the format that
// verification/reliable-send/browser/checker.js reads. The checker, not the
// agent, gives the verdict on the chat journey.
//
//   node history.js <file> start <usernameA> <usernameB>
//       new history. A and B are the two people; usernames as in the database.
//   node history.js <file> invoke <op> <A|B> <text>
//       BEFORE the agent presses Enter. op is unique (a1, a2, b1...). text is
//       exactly what the agent typed and must be unique in the run.
//   <read-view.js output> | node history.js <file> view <A|B> [--final]
//       what that person's page shows. --final only after the end wait.
//   node history.js <file> log
//       reads the server log with $PSQL (a psql command for the app database)
//       and writes the final read-log line.
//   node history.js <file> check
//       runs the checker. Exit 0 = valid, 1 = violations, 2 = bad history.
const fs = require("fs");
const path = require("path");
const { execSync, spawnSync } = require("child_process");

const [file, cmd, ...rest] = process.argv.slice(2);
if (!file || !cmd) { console.error("usage: see the top of history.js"); process.exit(2); }
const meta = file + ".people.json";
const emit = (o) => fs.appendFileSync(file, JSON.stringify({ ...o, t: Date.now() }) + "\n");
const people = () => JSON.parse(fs.readFileSync(meta, "utf8"));
const other = (u) => (u === "A" ? "B" : "A");
const who = (u) => { if (u !== "A" && u !== "B") { console.error(`person must be A or B, got ${u}`); process.exit(2); } return u; };

if (cmd === "start") {
  const [a, b] = rest;
  if (!a || !b) { console.error("start needs two usernames"); process.exit(2); }
  fs.writeFileSync(file, "");
  fs.writeFileSync(meta, JSON.stringify({ A: a, B: b }));
  console.log(`history ${file}: A=${a} B=${b}`);
} else if (cmd === "invoke") {
  const [op, u, ...words] = rest;
  const text = words.join(" ");
  if (!op || !text) { console.error("invoke needs <op> <A|B> <text>"); process.exit(2); }
  emit({ type: "invoke", f: "submit", op, user: who(u), tab: u, text, via: "enter" });
  console.log(`recorded ${op}`);
} else if (cmd === "view") {
  const u = who(rest[0]);
  const final = rest.includes("--final");
  let raw = fs.readFileSync(0, "utf8").trim();
  // playwright-cli may wrap the value; take the outermost JSON object.
  const s = raw.indexOf("{"), e = raw.lastIndexOf("}");
  let v;
  try { v = JSON.parse(raw.slice(s, e + 1)); } catch (err) { console.error(`view: could not read JSON from input: ${raw.slice(0, 200)}`); process.exit(2); }
  if (v.composer === null) { console.error(`view: ${v.url} is not the chat page`); process.exit(2); }
  const items = v.items.map((it) => ({ sender: it.mine ? u : other(u), text: it.text, state: it.state, ...(it.client_id ? { client_id: it.client_id } : {}) }));
  emit({ type: "ok", f: "read-view", view: u, user: u, settled: final, final, composer: v.composer, items });
  console.log(`view ${u}: ${items.length} messages${final ? " (final)" : ""}${v.joined ? "" : " (channel not joined)"}`);
} else if (cmd === "log") {
  const p = people();
  const PSQL = process.env.PSQL;
  if (!PSQL) { console.error("set PSQL to a psql command for the app database"); process.exit(2); }
  const sql = "select coalesce(json_agg(json_build_object('seq', m.message_seq, 'sender', u.username, 'text', m.content, 'client_id', m.client_message_id) order by m.message_seq), '[]') from messages m join users u on u.id = m.sender_id where u.username in ('" + p.A.replace(/'/g, "") + "', '" + p.B.replace(/'/g, "") + "')";
  const rows = JSON.parse(execSync(`${PSQL} -At -c "${sql}"`, { encoding: "utf8" }));
  const map = (name) => (name.toLowerCase() === p.A.toLowerCase() ? "A" : "B");
  emit({ type: "ok", f: "read-log", settled: true, final: true, items: rows.map((m) => ({ ...m, sender: map(m.sender) })) });
  console.log(`log: ${rows.length} messages`);
} else if (cmd === "check") {
  const checker = path.join(__dirname, "..", "reliable-send", "browser", "checker.js");
  const r = spawnSync("node", [checker, file], { stdio: "inherit" });
  process.exit(r.status);
} else { console.error(`unknown command ${cmd}`); process.exit(2); }
