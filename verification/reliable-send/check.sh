#!/usr/bin/env bash
# Runs every reliable-send check that needs no running app:
#   1. the design model (TLA+, with planted bugs)
#   2. the outbox model check (the real outbox.js, every order of events)
#   3. the self-test of the browser history checker
# Needs Java 11 or later, Node, and `npm ci` done in backend/assets.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"

echo "== 1. Design model (TLA+) =="
"$here/tla/check.sh" "$@"

echo "== 2. Outbox model check (vitest) =="
(cd "$here/../../backend/assets" && npx vitest run --project unit \
  tests/js/outbox_model.test.js tests/js/message_channel_hook.test.ts)

echo "== 3. History checker self-test =="
(cd "$here/browser" && node selftest.js)
