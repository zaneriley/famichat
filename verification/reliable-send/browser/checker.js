#!/usr/bin/env node
// famichat send-history checker.
// Usage: node checker.js <history.jsonl> [--json]
// Exit code: 0 = no violations, 1 = violations, 2 = bad input.
//
// MODEL: one conversation = one append-only, totally ordered log (message_seq).
// This is the "total-order broadcast / append-only list with a final full read"
// model (like Jepsen's set-full and Kafka-queue checkers), NOT a register.
// Because the final read returns the whole order, checking is linear time;
// no Knossos-style search is needed.
//
// HISTORY FORMAT: one JSON object per line, in observation order (line order is
// the time order the checker uses; "t" is kept for people).
//   {"type":"invoke","f":"submit","op":"a1","user":"A","tab":"A1","text":"...","via":"enter"}
//       the driver pressed Enter / clicked send while it had typed "text".
//       optional "client_id" when the UI exposes the id it minted for this submit.
//   {"type":"ok","f":"submit","op":"a1"}    the sender's UI showed this message as SENT
//   {"type":"fail","f":"submit","op":"a1"}  the sender's UI showed it as FAILED (and will not retry by itself)
//   {"type":"info","f":"submit","op":"a1"}  no verdict from the UI. Same as no completion line.
//   {"type":"ok","f":"read-view","view":"A1","user":"A","settled":true,"final":false,
//        "composer":"text left in the input","items":[{"sender":"A","text":"...","state":"sent|pending|failed"}]}
//   {"type":"ok","f":"read-log","settled":true,"final":true,
//        "items":[{"seq":1,"sender":"A","text":"...","client_id":"..."}]}
//   {"type":"info","f":"offline|online|reload|kill-ws|lose-ack",...}   faults; kept for people only.
// "settled" = the driver saw a healthy network and no change for the settle time.
// "final"   = taken after end-of-run quiescence. Final observations are settled.

const fs = require('fs');
const norm = (s) => String(s ?? '').trim();

function parse(path) {
  const ev = [];
  fs.readFileSync(path, 'utf8').split('\n').forEach((line, i) => {
    if (!line.trim() || line.trim().startsWith('//')) return;
    let o;
    try { o = JSON.parse(line); } catch (e) { console.error(`line ${i + 1}: not JSON`); process.exit(2); }
    o.line = i + 1; o.idx = ev.length; ev.push(o);
  });
  return ev;
}

function check(ev) {
  const V = [];
  const add = (kind, msg, extra = {}) => V.push({ kind, msg, ...extra });
  const ops = new Map();
  for (const e of ev) {
    if (e.f !== 'submit') continue;
    if (e.type === 'invoke') {
      if (ops.has(e.op)) { console.error(`line ${e.line}: op ${e.op} invoked twice`); process.exit(2); }
      ops.set(e.op, { op: e.op, user: e.user, tab: e.tab || e.user, text: norm(e.text), raw: e.text, client_id: e.client_id,
        invoke: e.idx, line: e.line, outcome: 'info', done: null });
    } else if (ops.has(e.op)) {
      const o = ops.get(e.op);
      if (e.type === 'ok' || e.type === 'fail') { o.outcome = e.type; o.done = e.idx; }
      if (e.client_id) o.client_id = e.client_id;
    }
  }
  // The client id of a submit, from the sender's own views (the outbox and
  // its own rows carry it). An encrypted log entry is tied to a submit only
  // by this id.
  for (const e of ev) {
    if (e.f !== 'read-view' || !Array.isArray(e.items)) continue;
    for (const it of e.items) {
      if (!it.client_id) continue;
      for (const o of ops.values()) {
        if (!o.client_id && o.user === it.sender && o.text !== '' && norm(it.text) === o.text) o.client_id = it.client_id;
      }
    }
  }
  const byText = new Map(), byCid = new Map(), textClash = new Set();
  for (const o of ops.values()) {
    if (o.client_id) byCid.set(o.client_id, o);
    if (o.text === '') continue;
    if (byText.has(o.text)) textClash.add(o.text); else byText.set(o.text, o);
  }
  if (textClash.size) { console.error(`bad history: submit texts must be unique per run: ${[...textClash].join(' | ')}`); process.exit(2); }

  const logs = ev.filter((e) => e.f === 'read-log');
  const views = ev.filter((e) => e.f === 'read-view');
  const finalLog = logs.filter((e) => e.final).pop() || logs[logs.length - 1];
  if (!finalLog) { console.error('bad history: no read-log'); process.exit(2); }
  const log = [...finalLog.items].sort((a, b) => a.seq - b.seq);

  // 1. map log entries to submits. phantom, duplicate, wrong text (by client id).
  const hits = new Map(); // op -> [log entry]
  for (const m of log) {
    let o = m.client_id ? byCid.get(m.client_id) : undefined;
    // An encrypted entry has no text on the server (`text` is null). Only its
    // client id ties it to a submit; the text is the one the user typed.
    if (m.text === null || m.text === undefined) {
      if (o) m.text = o.raw;
      else {
        add('phantom', `log seq ${m.seq} (encrypted, from ${m.sender}) matches no submit in the history`, { seq: m.seq });
        continue;
      }
    }
    if (o && norm(m.text) !== o.text)
      add('wrong-text-sent', `log seq ${m.seq} carries client id of submit ${o.op} but text "${m.text}"; the user typed "${o.raw}"`, { op: o.op, seq: m.seq });
    if (!o) o = byText.get(norm(m.text));
    if (!o || (o.user && m.sender && o.user !== m.sender)) {
      add('phantom', `log seq ${m.seq} ("${m.text}" from ${m.sender}) matches no submit in the history`, { seq: m.seq });
      continue;
    }
    if (!hits.has(o.op)) hits.set(o.op, []);
    hits.get(o.op).push(m);
  }
  for (const [op, ms] of hits)
    if (ms.length > 1) add('duplicate', `submit ${op} ("${ops.get(op).raw}") is in the log ${ms.length} times (seq ${ms.map((m) => m.seq).join(', ')})`, { op });
  const seqOf = (o) => (hits.has(o.op) ? hits.get(o.op)[0].seq : null);

  // helpers over observations
  const has = (obs, o) => obs.items.some((it) => norm(it.text) === o.text || (o.client_id && it.client_id === o.client_id));
  const trace = (obs, o) => obs.f === 'read-view' && obs.user === o.user &&
    obs.items.some((it) => norm(it.text) === o.text && (it.state === 'pending' || it.state === 'failed'));
  const finalViews = views.filter((v) => v.final);

  for (const o of ops.values()) {
    if (o.text === '') continue; // blank submit: must be a no-op; any effect shows up as phantom or wrong-text
    const inLog = hits.has(o.op);
    // 2. lost / fail-but-sent / silent drop
    if (o.outcome === 'ok' && !inLog) add('lost', `submit ${o.op} ("${o.raw}") was shown to ${o.user} as sent but is not in the final log`, { op: o.op });
    if (o.outcome === 'fail' && inLog) add('failed-but-sent', `submit ${o.op} ("${o.raw}") was shown as failed but is in the log at seq ${seqOf(o)}`, { op: o.op });
    if (o.outcome === 'info' && !inLog) {
      const mine = finalViews.filter((v) => v.user === o.user);
      const shown = mine.some((v) => trace(v, o) || norm(v.composer) === o.text);
      if (!shown) add('silent-drop', `submit ${o.op} ("${o.raw}") was never confirmed, is not in the final log, and no final view of ${o.user} shows it as pending, failed or still in the input`, { op: o.op });
    }
    // 3. settled observations taken after the submit
    const after = ev.filter((e) => (e.f === 'read-view' || e.f === 'read-log') && e.idx > o.invoke);
    const miss = after.filter((e) => e.settled && !e.final && !has(e, o) && !after.some((x) => x.idx <= e.idx && trace(x, o)));
    if (miss.length && o.outcome !== 'fail') {
      const first = miss[0];
      add('unsent-at-settle', `submit ${o.op} ("${o.raw}") was absent at a settled observation (line ${first.line}, ${first.f} ${first.view || ''}) with no pending or failed mark`, { op: o.op });
      if (inLog) {
        const last = miss[miss.length - 1];
        const seen = after.find((e) => e.idx > last.idx && has(e, o));
        const trig = [...ops.values()].filter((y) => y.user === o.user && y.op !== o.op && y.invoke > last.idx && (!seen || y.invoke < seen.idx)).pop();
        if (trig) add('wrong-text-sent', `submit ${trig.op} (typed "${trig.raw}") put the text of the earlier submit ${o.op} ("${o.raw}") into the log (seq ${seqOf(o)}); ${o.op} had been absent at settled line ${last.line}`, { op: trig.op, sent_text_of: o.op });
        else add('late-send', `submit ${o.op} ("${o.raw}") entered the log after it was absent at settled line ${last.line}, with no retry visible to the user`, { op: o.op });
      }
    }
  }

  // 4. order. per sender tab (FIFO) and real time (X shown as sent before Y was submitted).
  const present = [...ops.values()].filter((o) => hits.has(o.op));
  const tabs = new Map();
  for (const o of present) { const k = `${o.user}/${o.tab}`; if (!tabs.has(k)) tabs.set(k, []); tabs.get(k).push(o); }
  for (const [k, list] of tabs) {
    list.sort((a, b) => a.invoke - b.invoke);
    for (let i = 1; i < list.length; i++)
      if (seqOf(list[i - 1]) > seqOf(list[i]))
        add('sender-order', `${k}: submit ${list[i - 1].op} came before ${list[i].op} but the log has seq ${seqOf(list[i - 1])} after seq ${seqOf(list[i])}`, { ops: [list[i - 1].op, list[i].op] });
  }
  for (const x of present) for (const y of present)
    if (x.outcome === 'ok' && x.done < y.invoke && seqOf(x) > seqOf(y) && `${x.user}/${x.tab}` !== `${y.user}/${y.tab}`)
      add('realtime-order', `submit ${x.op} was shown as sent before ${y.op} was submitted, but the log puts ${x.op} (seq ${seqOf(x)}) after ${y.op} (seq ${seqOf(y)})`, { ops: [x.op, y.op] });

  // 5. views. phantom in any view; final views must equal the log.
  const key = (it) => `${it.sender}\u0001${norm(it.text)}`;
  const logKeys = log.map(key);
  for (const v of views) {
    for (const it of v.items)
      if (!byText.has(norm(it.text))) add('phantom-in-view', `view ${v.view} (line ${v.line}) shows "${it.text}" which no one submitted`, { view: v.view });
    if (!v.final) continue;
    const vk = v.items.filter((it) => it.state !== 'failed').map(key);
    const diffs = [];
    for (const k of new Set(logKeys)) if (!vk.includes(k)) diffs.push(`missing "${k.split('\u0001')[1]}"`);
    for (const k of new Set(vk)) {
      const nv = vk.filter((x) => x === k).length, nl = logKeys.filter((x) => x === k).length;
      if (nl === 0) diffs.push(`extra "${k.split('\u0001')[1]}"`);
      else if (nv > nl) diffs.push(`"${k.split('\u0001')[1]}" shown ${nv} times, log has ${nl}`);
    }
    const common = vk.filter((k) => logKeys.includes(k));
    const logCommon = logKeys.filter((k) => vk.includes(k));
    if (!diffs.length && common.join('\u0002') !== logCommon.join('\u0002')) {
      const i = common.findIndex((k, j) => k !== logCommon[j]);
      diffs.push(`order differs at position ${i + 1}: view has "${common[i].split('\u0001')[1]}", log has "${logCommon[i].split('\u0001')[1]}"`);
    }
    if (diffs.length) add('view-log-divergence', `final view ${v.view} (line ${v.line}) differs from the log: ${diffs.join('; ')}`, { view: v.view });
    for (const it of v.items) if (it.state === 'pending') add('stuck-pending', `final view ${v.view} still shows "${it.text}" as pending after quiescence`, { view: v.view });
  }

  const all = [...ops.values()];
  const stats = { submits: all.length, blank: all.filter((o) => o.text === '').length,
    ok: all.filter((o) => o.outcome === 'ok').length, fail: all.filter((o) => o.outcome === 'fail').length,
    info: all.filter((o) => o.outcome === 'info' && o.text !== '').length, log_entries: log.length, final_views: finalViews.length };
  return { stats, violations: V };
}

if (require.main === module) {
  const path = process.argv[2];
  if (!path) { console.error('usage: node checker.js <history.jsonl> [--json]'); process.exit(2); }
  const r = check(parse(path));
  if (process.argv.includes('--json')) console.log(JSON.stringify(r, null, 1));
  else {
    console.log(`history: ${path}`);
    console.log(`stats: ${JSON.stringify(r.stats)}`);
    if (!r.violations.length) console.log('RESULT: valid (0 violations)');
    else {
      console.log(`RESULT: INVALID (${r.violations.length} violations)`);
      r.violations.forEach((v, i) => console.log(`  ${i + 1}. [${v.kind}] ${v.msg}`));
    }
  }
  process.exit(r.violations.length ? 1 : 0);
}
module.exports = { check, parse };
