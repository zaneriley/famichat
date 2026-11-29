#!/usr/bin/env node
// Checks the checker: each hand-made history must give exactly the expected violation kinds.
const { check, parse } = require('./checker.js');
const want = {
  'histories/clean.jsonl': {},
  'histories/observed-lint-run.jsonl': { 'unsent-at-settle': 2, 'wrong-text-sent': 1, 'silent-drop': 1 },
  'histories/planted-other-classes.jsonl': { 'wrong-text-sent': 1, phantom: 1, duplicate: 1, lost: 1, 'failed-but-sent': 1, 'sender-order': 1, 'realtime-order': 1, 'phantom-in-view': 2, 'view-log-divergence': 1, 'stuck-pending': 1 },
};
let bad = 0;
for (const [f, w] of Object.entries(want)) {
  const got = {}; check(parse(__dirname + '/' + f)).violations.forEach((v) => (got[v.kind] = (got[v.kind] || 0) + 1));
  const same = JSON.stringify(Object.entries(got).sort()) === JSON.stringify(Object.entries(w).sort());
  console.log(`${same ? 'PASS' : 'FAIL'} ${f} ${JSON.stringify(got)}`); if (!same) bad++;
}
process.exit(bad ? 1 : 0);
