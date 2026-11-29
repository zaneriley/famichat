#!/usr/bin/env node
// Browser driver for the send-history check. It drives the real app in real
// Chromium with real key events and faults, and writes a history file for
// checker.js.
//
// Usage (the app must run with an EMPTY database, so that first-run setup is
// open; see README.md):
//   node driver.js --base http://localhost:8101 --seed 7 --steps 25 \
//        --faults all|none [--two-tabs] --out h.jsonl
//   node checker.js h.jsonl
//
// PSQL must hold a command that runs psql against the app's database, for
// example: PSQL="docker exec pg psql -U famichat -d rs_test". The driver reads
// the conversation log with it. The log is the judge, not the page.
//
// The same seed gives the same SCHEDULE of actions. It does not give the same
// interleaving: browser, server and network timing are not controlled. So a
// green run is evidence for that run only. Run many seeds.
const { chromium } = require("playwright");
const { execSync } = require("node:child_process");
const fs = require("node:fs");

const arg = (k, d) => { const i = process.argv.indexOf(`--${k}`); return i < 0 ? d : process.argv[i + 1] && !process.argv[i + 1].startsWith("--") ? process.argv[i + 1] : true; };
const base = arg("base", "http://localhost:8101"), seed = Number(arg("seed", 1)), steps = Number(arg("steps", 25));
const faults = arg("faults", "all"), twoTabs = !!arg("two-tabs", false), out = arg("out", `history-${seed}.jsonl`);
const SETTLE = Number(arg("settle", 1500));
// The product promise the checker holds the app to: when the network is good
// and quiet for this long, each message is sent or is marked as failed.
// It is the send timeout (10 s) plus one reconnect (up to 10 s) plus margin.
const FINAL_WAIT = Number(arg("final-wait", 30000));
const PSQL = process.env.PSQL || "docker exec pg psql -U famichat -d rs_test";

let s = seed >>> 0;
const rnd = () => { s |= 0; s = (s + 0x6d2b79f5) | 0; let t = Math.imul(s ^ (s >>> 15), 1 | s); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
const pick = (xs) => xs[Math.floor(rnd() * xs.length)];
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const lines = [];
const emit = (o) => { lines.push(JSON.stringify({ ...o, t: Date.now() })); };
const INPUT = "#message-input", BUTTON = "#send-message-button";
const NAMES = { A: "Mum", B: "Grandpa" };

const app = {
  pages: {},
  async open(ctx, user) {
    const p = await ctx.newPage();
    const cdp = await ctx.newCDPSession(p);
    await cdp.send("WebAuthn.enable");
    await cdp.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true } });
    if (this.pages[user]) { await p.goto(`${base}/en`, { waitUntil: "networkidle" }); return p; } // second tab: already signed in
    if (user === "A") {
      await p.goto(`${base}/`, { waitUntil: "networkidle" });
      await p.locator("input[type=text]").nth(0).fill(NAMES.A);
      await p.locator("input[type=text]").nth(1).fill("The Rileys");
      await p.locator("form button").first().click(); await p.waitForTimeout(1500);
      await p.getByRole("button", { name: /passkey/i }).click(); await p.waitForTimeout(3000);
      await p.getByRole("button", { name: /invite/i }).click(); await p.waitForTimeout(800);
      this.invite = (await p.locator("input[type=text]").first().inputValue()).replace(/^https?:\/\/[^/]+/, base);
    } else {
      await p.goto(this.invite, { waitUntil: "networkidle" });
      await p.locator("#username").fill(NAMES.B);
      await p.locator("form button").first().click(); await p.waitForTimeout(1500);
      await p.getByRole("button", { name: /passkey/i }).click(); await p.waitForTimeout(3500);
    }
    await p.goto(`${base}/en`, { waitUntil: "networkidle" });
    this.pages[user] = p;
    return p;
  },
  // Runs in the page. The server list holds sent messages; the outbox holds
  // the sender's own messages that are pending or failed.
  extract: ([me, other]) => {
    const text = (el) => (el.querySelector(".ac-chat-bubble")?.innerText || "").trim();
    // The second selector reads the page as it was before the fix, so that
    // the check can run on the old code as a control.
    // The old page has no #messages-list. An empty new list has no rows.
    const rows = document.querySelector("#messages-list")
      ? document.querySelectorAll("#messages-list [data-role=message]")
      : document.querySelectorAll('#messages-scroll-container > div[id^="messages-"]');
    const sent = [...rows]
      .filter((el) => !el.classList.contains("self-center"))
      .map((el) => ({ sender: el.classList.contains("self-end") ? me : other, text: text(el), state: "sent", ...(el.dataset.clientId ? { client_id: el.dataset.clientId } : {}) }));
    const outbox = [...document.querySelectorAll("#outbox [data-client-id]")]
      .map((el) => ({ sender: me, text: text(el), state: el.dataset.sendState, client_id: el.dataset.clientId }));
    const state = document.querySelector("[data-channel-state]")?.dataset.channelState;
    const joined = state === undefined || state === "joined"; // undefined: the old page
    return { composer: document.querySelector("#message-input")?.value ?? "", joined, items: [...sent, ...outbox] };
  },
  readLog() {
    const sql = "select coalesce(json_agg(json_build_object('seq', m.message_seq, 'sender', u.username, 'text', m.content, 'client_id', to_jsonb(m)->>'client_message_id') order by m.message_seq), '[]') from messages m join users u on u.id = m.sender_id";
    const raw = execSync(`${PSQL} -At -c "${sql}"`, { encoding: "utf8" });
    return JSON.parse(raw).map((m) => ({ ...m, sender: m.sender.toLowerCase() === NAMES.A.toLowerCase() ? "A" : "B" }));
  },
  // Both websockets pass through here: the LiveView one (/live) and the
  // message channel (/socket). The driver can close one, or swallow one
  // outgoing new_msg frame (the server never gets it; the sender gets no reply).
  async faultHooks(page, st) {
    st.sockets = st.sockets || [];
    await page.routeWebSocket(/\/(live|socket)\/websocket/, (ws) => {
      const server = ws.connectToServer();
      st.sockets.push({ ws, url: ws.url() });
      ws.onMessage((m) => { if (st.dropOut > 0 && /"new_msg"/.test(String(m))) { st.dropOut -= 1; return; } server.send(m); });
      server.onMessage((m) => ws.send(m));
    });
  },
  async killSocket(st, which) {
    for (const k of st.sockets.filter((x) => x.url.includes(which))) await k.ws.close({ code: 1006 }).catch(() => {});
    st.sockets = st.sockets.filter((x) => !x.url.includes(which));
  },
};

(async () => {
  const browser = await chromium.launch();
  const tabs = {}, ctxs = {}, st = {}, ops = [];
  const other = (u) => (u === "A" ? "B" : "A");
  for (const u of ["A", "B"]) { ctxs[u] = await browser.newContext({ viewport: { width: 420, height: 900 } }); st[u] = { dropOut: 0, offline: false, n: 0 }; }
  for (const [tab, u] of [["A1", "A"], ["B1", "B"], ...(twoTabs ? [["A2", "A"]] : [])]) {
    const page = await app.open(ctxs[u], u);
    await app.faultHooks(page, st[u]);
    tabs[tab] = { user: u, page };
  }
  // Load each page again, now that both people are in the family: the chat is
  // open, and the websockets pass through the fault hooks.
  for (const { page } of Object.values(tabs)) {
    await page.reload({ waitUntil: "networkidle" });
    await page.locator(INPUT).waitFor({ timeout: 15000 });
  }
  emit({ type: "info", f: "run", seed, steps, faults, twoTabs });
  const view = async (tab) => tabs[tab].page.evaluate(app.extract, [tabs[tab].user, other(tabs[tab].user)]).catch(() => null);

  // "ok" = the sender's own tab shows the message as sent. "fail" = as failed.
  let polling = true;
  const poller = (async () => {
    while (polling) {
      for (const tab of Object.keys(tabs)) {
        const v = await view(tab);
        if (!v) continue;
        for (const o of ops) {
          if (o.done || o.tab !== tab || !o.norm) continue;
          const mine = v.items.filter((it) => it.sender === o.user && it.text.trim() === o.norm);
          if (mine.some((it) => it.state === "sent")) { o.done = "ok"; emit({ type: "ok", f: "submit", op: o.op }); }
        }
      }
      await sleep(40);
    }
  })();

  const snapshot = async (flags) => {
    for (const tab of Object.keys(tabs)) { const v = await view(tab); if (v) emit({ type: "ok", f: "read-view", view: tab, user: tabs[tab].user, ...flags, ...v }); }
    emit({ type: "ok", f: "read-log", ...flags, items: app.readLog() });
  };
  const settle = async (ms, flags) => {
    for (const u of ["A", "B"]) if (st[u].offline) { await ctxs[u].setOffline(false); st[u].offline = false; emit({ type: "info", f: "online", user: u }); }
    let last = "", since = Date.now();
    const end = Date.now() + FINAL_WAIT;
    while (Date.now() < end) {
      const views = await Promise.all(Object.keys(tabs).map(view));
      const now = JSON.stringify(views);
      if (now !== last) { last = now; since = Date.now(); }
      // Not settled while a tab is still connecting again or a message is
      // pending: wait for both, up to the limit.
      if (Date.now() - since >= ms && !busy(views)) break;
      await sleep(100);
    }
    const views = await Promise.all(Object.keys(tabs).map(view));
    await snapshot({ settled: Date.now() - since >= ms && !busy(views), ...flags });
  };
  const busy = (views) => views.some((v) => !v || !v.joined || v.items.some((it) => it.state === "pending"));

  const send = async () => {
    const tab = pick(Object.keys(tabs));
    const { user, page } = tabs[tab];
    const blank = rnd() < 0.08;
    const text = blank ? "   " : `s${seed}-${user.toLowerCase()}${++st[user].n} ${pick(["hello", "ok", "on my way", "call me", "dinner at six"])}`;
    const via = rnd() < 0.75 ? "enter" : "click", delay = pick([0, 0, 10, 40, 120]), gap = pick([0, 0, 50, 200, 700]);
    const op = `${tab}.${ops.length + 1}`;
    const input = page.locator(INPUT);
    await input.click(); await page.keyboard.press("ControlOrMeta+A"); // a person replaces what is in the box
    await input.pressSequentially(text, { delay }); // real keydown, keypress, input, keyup for each character
    const o = { op, user, tab, norm: text.trim(), done: null };
    ops.push(o);
    emit({ type: "invoke", f: "submit", op, user, tab, text, via, key_delay_ms: delay, input_value: await input.inputValue() });
    if (via === "enter") await page.keyboard.press("Enter");
    // The Send button has no size in the current CSS build (a separate
    // defect), so a pointer click cannot reach it. el.click() runs the same
    // browser code path as a real click on a submit button.
    else await page.locator(BUTTON).evaluate((el) => el.click());
    await sleep(gap);
  };

  for (let i = 0; i < steps; i++) {
    const r = faults === "none" ? (rnd() < 0.8 ? 0 : rnd() < 0.5 ? 0.85 : 0.95) : rnd();
    const u = pick(["A", "B"]);
    if (r < 0.6) await send();
    else if (r < 0.7) { st[u].offline = !st[u].offline; await ctxs[u].setOffline(st[u].offline); emit({ type: "info", f: st[u].offline ? "offline" : "online", user: u }); }
    else if (r < 0.77) { const tab = pick(Object.keys(tabs)); if (st[tabs[tab].user].offline) continue; emit({ type: "info", f: "reload", view: tab }); await tabs[tab].page.reload({ waitUntil: "commit" }).catch(() => {}); await sleep(300); }
    else if (r < 0.81) { st[u].dropOut += 1; emit({ type: "info", f: "lose-request", user: u }); }
    else if (r < 0.86) { const which = pick(["/socket/", "/live/"]); emit({ type: "info", f: "kill-ws", user: u, which }); await app.killSocket(st[u], which); }
    else if (r < 0.93) await settle(SETTLE, {});
    else await sleep(100 + Math.floor(rnd() * 900));
  }

  // The end: heal everything, wait, read. Then load one tab again and read
  // again (a person must see their own messages after a reload).
  for (const u of ["A", "B"]) st[u].dropOut = 0;
  await settle(2 * SETTLE, { final: true });
  const tab = pick(Object.keys(tabs));
  emit({ type: "info", f: "reload", view: tab, note: "final reload" });
  await tabs[tab].page.reload({ waitUntil: "load" });
  await settle(2 * SETTLE, { final: true });
  polling = false; await poller;
  for (const o of ops) if (!o.done) emit({ type: "info", f: "submit", op: o.op });
  fs.writeFileSync(out, `${lines.join("\n")}\n`);
  console.log(`wrote ${out}: ${lines.length} events, ${ops.length} submits`);
  await browser.close();
})().catch((e) => { console.error(e); process.exit(2); });
