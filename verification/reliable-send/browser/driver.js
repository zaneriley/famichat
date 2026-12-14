#!/usr/bin/env node
// Browser driver for the send-history check. It drives the real app in real
// Chromium with real key events and faults, and writes a history file for
// checker.js.
//
// Usage (the app must run with an EMPTY database, so that first-run setup is
// open; see README.md):
//   node driver.js --base http://localhost:8101 --seed 7 --steps 25 \
//        --faults all|none|<list> [--two-tabs] --out h.jsonl
//   or:  --scenario lost-last-update|lost-reply|storage-off|receive-abort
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
const scenario = arg("scenario", null);
// Fixed steps for one fault each, where the random walk rarely hits the case.
//   lost-last-update  the reader misses the live update of the LAST message;
//                     no later message reveals the gap.
//   lost-reply        the server stores a message, the sender gets no reply.
//   storage-off       person A's browser blocks site data. The page must say
//                     so, and must ask before it closes with unsent text.
//   receive-abort     interrupt B's second text write and reload. The final
//                     history must include all three texts on both devices.
const SCENARIOS = {
  "lost-last-update": [["send", "A1"], ["settle"], ["lose-update", "B"], ["send", "A1"]],
  "lost-reply": [["lose-reply", "A"], ["send", "A1"], ["settle"], ["send", "A1"]],
  "storage-off": [["offline", "A"], ["send", "A1"], ["check-storage-off", "A1"]],
  "receive-abort": [["send", "A1"], ["settle"], ["interrupt-receive", "B1"], ["send", "A1"]],
};
if (scenario && !SCENARIOS[scenario]) { console.error(`unknown scenario ${scenario}`); process.exit(2); }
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
  async open(ctx, user, { invite = true, followInvite = false } = {}) {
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
      if (invite) {
        await p.getByRole("button", { name: /invite/i }).click(); await p.waitForTimeout(800);
        this.invite = (await p.locator("input[type=text]").first().inputValue()).replace(/^https?:\/\/[^/]+/, base);
      }
    } else {
      await p.goto(this.invite, { waitUntil: "networkidle" });
      await p.locator("#username").fill(NAMES.B);
      await p.locator("form button").first().click(); await p.waitForTimeout(1500);
      await p.getByRole("button", { name: /passkey/i }).click();
      if (followInvite) {
        await p.waitForSelector("[data-conversation-type][data-channel-state=joined]");
        return p;
      }
      await p.waitForTimeout(3500);
    }
    await p.goto(`${base}/en`, { waitUntil: "networkidle" });
    this.pages[user] = p;
    return p;
  },
  // Runs in the page. The server list holds sent messages; the outbox holds
  // the sender's own messages that are pending or failed.
  extract: ([me, other]) => {
    const text = (el) => (el.querySelector("[data-message-body], .ac-chat-bubble")?.innerText || "").trim();
    // The second selector reads the page as it was before the fix, so that
    // the check can run on the old code as a control.
    // The old page has no #messages-list. An empty new list has no rows.
    const rows = document.querySelector("#messages-list")
      ? document.querySelectorAll("#messages-list [data-role=message]")
      : document.querySelectorAll('#messages-scroll-container > div[id^="messages-"]');
    // Older control builds only expose visual classes.
    const side = (el) => el.dataset.side ?? (el.classList.contains("self-center") ? "system" : el.classList.contains("self-end") ? "outgoing" : "incoming");
    const sent = [...rows]
      .filter((el) => side(el) !== "system")
      .map((el) => ({ sender: side(el) === "outgoing" ? me : other, text: text(el), state: "sent", ...(el.dataset.clientId ? { client_id: el.dataset.clientId } : {}) }));
    const outbox = [...document.querySelectorAll("#outbox [data-client-id]")]
      .map((el) => ({ sender: me, text: text(el), state: el.dataset.sendState, client_id: el.dataset.clientId }));
    const state = document.querySelector("[data-channel-state]")?.dataset.channelState;
    const joined = state === undefined || state === "joined"; // undefined: the old page
    return { composer: document.querySelector("#message-input")?.value ?? "", joined, items: [...sent, ...outbox] };
  },
  readLog() {
    const sql = "select coalesce(json_agg(json_build_object('seq', m.message_seq, 'sender', u.username, 'text', m.content, 'client_id', to_jsonb(m)->>'client_message_id') order by m.message_seq), '[]') from messages m join users u on u.id = m.sender_id where m.kind in ('plain', 'application')";
    const raw = execSync(`${PSQL} -At -c "${sql}"`, { encoding: "utf8" });
    return JSON.parse(raw).map((m) => ({ ...m, sender: m.sender.toLowerCase() === NAMES.A.toLowerCase() ? "A" : "B" }));
  },
  // Both websockets pass through here: the LiveView one (/live) and the
  // message channel (/socket), and so do the posts of the client core to the
  // log. The driver can close a socket, or lose one message:
  //   lose-request  an encrypted message post (the server never gets it)
  //   lose-reply    the answer to that post (the server stored it; the
  //                 sender does not know)
  //   lose-update   an incoming new_msg push (a reader misses it)
  // The channel takes no text, so an outgoing new_msg frame (an old page)
  // is lost the same way. Frames are Phoenix JSON arrays:
  // [join_ref, ref, topic, event, payload].
  async faultHooks(page, st) {
    await page.route(/\/api\/v1\/conversations\/[^/]+\/messages$/, async (route) => {
      const request = route.request();
      let body = {};
      try { body = JSON.parse(request.postData() || "{}"); } catch { body = {}; }
      if (request.method() === "POST" && body.kind === "application") {
        if (st.dropOut > 0) {
          st.dropOut -= 1;
          emit({ type: "info", f: "post-lost", cid: body.client_message_id });
          return route.abort("connectionreset");
        }
        if (st.dropReply > 0) {
          st.dropReply -= 1;
          const answer = await route.fetch().catch(() => null);
          emit({ type: "info", f: "answer-lost", cid: body.client_message_id, status: answer?.status() ?? null });
          return route.abort("connectionreset");
        }
      }
      return route.continue();
    });
    st.sockets = st.sockets || [];
    st.replyRefs = st.replyRefs || new Set();
    const frame = (m) => { try { const f = JSON.parse(String(m)); return Array.isArray(f) ? f : null; } catch { return null; } };
    await page.routeWebSocket(/\/(live|socket)\/websocket/, (ws) => {
      const server = ws.connectToServer();
      st.sockets.push({ ws, url: ws.url() });
      ws.onMessage((m) => {
        const f = frame(m);
        if (f && f[3] === "new_msg") {
          if (st.dropOut > 0) { st.dropOut -= 1; return; }
          if (st.dropReply > 0) { st.dropReply -= 1; st.replyRefs.add(f[1]); }
        }
        server.send(m);
      });
      server.onMessage((m) => {
        const f = frame(m);
        if (f && f[3] === "phx_reply" && st.replyRefs.has(f[1])) { st.replyRefs.delete(f[1]); return; }
        if (f && f[3] === "new_msg" && st.dropUpdate > 0) { st.dropUpdate -= 1; return; }
        ws.send(m);
      });
    });
  },
  async killSocket(st, which) {
    for (const k of st.sockets.filter((x) => x.url.includes(which))) await k.ws.close({ code: 1006 }).catch(() => {});
    st.sockets = st.sockets.filter((x) => !x.url.includes(which));
  },
};

// MSG-01: the first send in a family can precede its first invitation.
// Exercise the real outbox and MLS clients before the normal two-user setup.
async function firstFamily(browser) {
  const assert = require("node:assert/strict");
  const context = () => browser.newContext({ viewport: { width: 320, height: 600 } });
  const family = "[data-conversation-type=family][data-channel-state=joined]";
  const a = await app.open(await context(), "A", { invite: false });
  await a.waitForSelector(family);
  const first = "First family message";
  await a.fill(INPUT, first);
  await a.click(BUTTON);
  const waiting = a.locator("#outbox [data-outbox-when=waiting]");
  const queued = a.locator("#outbox [data-client-id]");
  await waiting.waitFor();
  const cid = await queued.getAttribute("data-client-id");
  assert.ok(cid);
  await a.reload();
  await a.waitForSelector(family);
  await waiting.waitFor();
  assert.equal(await queued.getAttribute("data-client-id"), cid);
  assert.equal(await queued.locator("[data-outbox-body]").innerText(), first);
  assert.equal(await queued.locator("[data-outbox-when=pending]").isVisible(), false);
  assert.deepEqual(app.readLog(), []);

  await a.getByRole("button", { name: "Invite a family member" }).click();
  const link = await a.locator("#invite-url-display").inputValue();
  const fits = await a.locator("#messages-scroll-container").evaluate(el => el.scrollWidth <= el.clientWidth);
  assert.ok(fits, "the invite and queued text must fit a narrow chat");
  app.invite = link.replace(/^https?:\/\/[^/]+/, base);
  // Follow the real post-registration redirect. A test-side navigation
  // here can conceal a new member landing in an empty direct chat.
  const b = await app.open(await context(), "B", { followInvite: true });
  assert.equal(await b.locator("[data-conversation-type]").first().getAttribute("data-conversation-type"), "family");
  assert.equal(await b.locator("#device-link[open]").count(), 0);
  await b.waitForSelector(family);
  const pages = [a, b];
  const visible = (page, text) => page.locator("#messages-list [data-message-body]").getByText(text, { exact: true }).waitFor();
  await Promise.all(pages.map((p) => visible(p, first)));
  await queued.waitFor({ state: "detached" });
  const reply = "I got it";
  await b.fill(INPUT, reply);
  await b.click(BUTTON);
  for (const page of pages) {
    await visible(page, reply);
    await page.reload();
    await page.waitForSelector(family);
    await visible(page, first);
    await visible(page, reply);
    assert.equal(await page.locator("#outbox [data-client-id]").count(), 0);
    assert.equal(await page.locator("#messages-list [data-message-body]").count(), 2);
  }
  const rows = app.readLog();
  assert.deepEqual(rows.map((r) => r.sender), ["A", "B"]);
  assert.equal(rows[0].client_id, cid);
  assert.ok(rows.every((r) => r.text === null));
  console.log("First family message survived reload, arrived once and received one encrypted reply.");
}

(async () => {
  const browser = await chromium.launch();
  if (arg("first-family", false)) {
    try { await firstFamily(browser); } finally { await browser.close(); }
    return;
  }
  const tabs = {}, ctxs = {}, st = {}, ops = [];
  const other = (u) => (u === "A" ? "B" : "A");
  for (const u of ["A", "B"]) { ctxs[u] = await browser.newContext({ viewport: { width: 420, height: 900 } }); st[u] = { dropOut: 0, dropReply: 0, dropUpdate: 0, offline: false, n: 0 }; }
  for (const [tab, u] of [["A1", "A"], ["B1", "B"], ...(twoTabs ? [["A2", "A"]] : [])]) {
    const page = await app.open(ctxs[u], u);
    await app.faultHooks(page, st[u]);
    tabs[tab] = { user: u, page };
  }
  // A browser that blocks site data throws when a page reads localStorage.
  if (scenario === "storage-off") {
    await ctxs.A.addInitScript(() => {
      Object.defineProperty(window, "localStorage", { get() { throw new DOMException("blocked", "SecurityError"); } });
    });
  }
  // Load each page again, now that both people are in the family: the chat is
  // open, and the websockets pass through the fault hooks.
  for (const { page } of Object.values(tabs)) {
    await page.reload({ waitUntil: "networkidle" });
    await page.locator(INPUT).waitFor({ timeout: 15000 });
  }
  emit({ type: "info", f: "run", seed, steps, faults, twoTabs, scenario });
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
      await sleep(250);
    }
    const views = await Promise.all(Object.keys(tabs).map(view));
    await snapshot({ settled: Date.now() - since >= ms && !busy(views), ...flags });
  };
  // Not settled while a tab is connecting, a message is pending, or a tab
  // shows fewer messages than the log holds (a lost live update must be
  // caught up within the wait; the app reads the log on a timer).
  const busy = (views) => {
    const logged = app.readLog().length;
    return views.some((v) => !v || !v.joined || v.items.some((it) => it.state === "pending") ||
      v.items.filter((it) => it.state === "sent").length < logged);
  };

  const send = async (forcedTab) => {
    const tab = forcedTab || pick(Object.keys(tabs));
    const { user, page } = tabs[tab];
    const blank = !forcedTab && rnd() < 0.08;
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

  // One step: a send, a fault, or a pause. `--faults` is "all", "none", or a
  // list such as "lose-update,lose-reply". A fault that is not allowed
  // becomes a send, so one seed gives the same order of random numbers.
  const kinds = [[0.6, "send"], [0.7, "offline"], [0.77, "reload"], [0.79, "lose-request"], [0.82, "lose-reply"],
    [0.85, "lose-update"], [0.88, "kill-ws"], [0.94, "settle"], [1, "sleep"]];
  const allowed = new Set(faults === "all" ? kinds.map(([, k]) => k) : ["send", "settle", "sleep", ...(faults === "none" ? [] : String(faults).split(","))]);
  const checks = [];
  const check = (name, pass, detail) => { checks.push({ name, pass }); emit({ type: "info", f: "check", name, pass, ...detail }); };
  for (const [kind, who] of scenario ? SCENARIOS[scenario] : []) {
    if (kind === "send") await send(who);
    else if (kind === "settle") await settle(SETTLE, {});
    else if (kind === "offline") { st[who].offline = true; await ctxs[who].setOffline(true); emit({ type: "info", f: "offline", user: who }); await sleep(500); }
    else if (kind === "lose-reply") { st[who].dropReply += 1; emit({ type: "info", f: "lose-reply", user: who }); }
    else if (kind === "lose-update") { st[who].dropUpdate += 1; emit({ type: "info", f: "lose-update", user: who }); }
    else if (kind === "interrupt-receive") {
      const { page } = tabs[who];
      // Abort one real IndexedDB transaction. If the cursor shares that
      // transaction, the next load can read the same row again.
      await page.evaluate(require("./interrupt"));
      await send("A1");
      // Fail the run if the fault never fired, even if the views agree.
      await page.waitForFunction(() => window.receiveAborted === true, null, { timeout: 15000 });
      emit({ type: "info", f: "receive-abort", view: who });
      await page.reload({ waitUntil: "networkidle" });
      await page.locator(INPUT).waitFor({ timeout: 15000 });
    }
    else if (kind === "check-storage-off") {
      const { page } = tabs[who];
      await sleep(500);
      const notice = await page.locator("#outbox-storage-off").isVisible().catch(() => false);
      check("storage-off notice is visible", notice);
      const asked = new Promise((resolve) => {
        const timer = setTimeout(() => resolve(false), 5000);
        page.once("dialog", async (dialog) => { clearTimeout(timer); const type = dialog.type(); await dialog.dismiss(); resolve(type); });
      });
      await page.close({ runBeforeUnload: true });
      const type = await asked;
      check("the page asks before it closes with unsent text", type === "beforeunload", { dialog: type || "none" });
      check("the page stays open after the person says stay", !page.isClosed());
    }
  }
  for (let i = 0; i < (scenario ? 0 : steps); i++) {
    const r = rnd();
    const u = pick(["A", "B"]);
    let kind = kinds.find(([limit]) => r < limit)[1];
    if (!allowed.has(kind)) kind = "send";
    if (kind === "send") await send();
    else if (kind === "offline") { st[u].offline = !st[u].offline; await ctxs[u].setOffline(st[u].offline); emit({ type: "info", f: st[u].offline ? "offline" : "online", user: u }); }
    else if (kind === "reload") { const tab = pick(Object.keys(tabs)); if (st[tabs[tab].user].offline) continue; emit({ type: "info", f: "reload", view: tab }); await tabs[tab].page.reload({ waitUntil: "commit" }).catch(() => {}); await sleep(300); }
    else if (kind === "lose-request") { st[u].dropOut += 1; emit({ type: "info", f: "lose-request", user: u }); }
    else if (kind === "lose-reply") { st[u].dropReply += 1; emit({ type: "info", f: "lose-reply", user: u }); }
    else if (kind === "lose-update") { st[u].dropUpdate += 1; emit({ type: "info", f: "lose-update", user: u }); }
    else if (kind === "kill-ws") { const which = pick(["/socket/", "/live/"]); emit({ type: "info", f: "kill-ws", user: u, which }); await app.killSocket(st[u], which); }
    else if (kind === "settle") await settle(SETTLE, {});
    else await sleep(100 + Math.floor(rnd() * 900));
  }

  // The end: heal everything, wait, read. Then load one tab again and read
  // again (a person must see their own messages after a reload).
  for (const u of ["A", "B"]) Object.assign(st[u], { dropOut: 0, dropReply: 0, dropUpdate: 0 });
  await settle(2 * SETTLE, { final: true });
  const tab = pick(Object.keys(tabs));
  emit({ type: "info", f: "reload", view: tab, note: "final reload" });
  await tabs[tab].page.reload({ waitUntil: "load" });
  await settle(2 * SETTLE, { final: true });
  // The browser encrypts: no message text is ever stored on the server.
  const withText = Number(execSync(`${PSQL} -At -c "select count(*) from messages where content is not null"`, { encoding: "utf8" }).trim());
  check("the server holds no message text", withText === 0, { rows_with_text: withText });
  polling = false; await poller;
  for (const o of ops) if (!o.done) emit({ type: "info", f: "submit", op: o.op });
  fs.writeFileSync(out, `${lines.join("\n")}\n`);
  console.log(`wrote ${out}: ${lines.length} events, ${ops.length} submits`);
  for (const c of checks) console.log(`check: ${c.pass ? "PASS" : "FAIL"} ${c.name}`);
  await browser.close();
  if (checks.some((c) => !c.pass)) process.exit(3);
})().catch((e) => { console.error(e); process.exit(2); });
