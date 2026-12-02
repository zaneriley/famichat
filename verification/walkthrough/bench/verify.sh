#!/usr/bin/env bash
# Checks the answer key: every planted bug patch still applies to the code,
# and (with two running apps) the scripted detector sees 0 bugs on the clean
# build and all bugs on the bugged build.
#
#   ./verify.sh                       # patches apply? (no app needed)
#   CLEAN_URL=http://localhost:9001 CLEAN_PSQL="docker exec pg psql -U famichat -d clean_test" \
#   BUG_URL=http://localhost:9002   BUG_PSQL="docker exec pg psql -U famichat -d bug_test" ./verify.sh
#
# Each app needs a fresh, empty database (detect.js does first-run setup).
# Make the bugged build with: for p in bugs/*.patch; do patch -p1 < "$p"; done (from the repo root, in a copy).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
bad=0
for p in "$here"/bugs/*.patch; do
  if git -C "$root" apply --check "$p" 2>/dev/null; then echo "applies: $(basename "$p")"; else echo "STALE:   $(basename "$p")"; bad=1; fi
done
if [ -n "${CLEAN_URL:-}" ] && [ -n "${BUG_URL:-}" ]; then
  clean="$(PSQL="$CLEAN_PSQL" node "$here/detect.js" "$CLEAN_URL")" || bad=1
  bug="$(PSQL="$BUG_PSQL" node "$here/detect.js" "$BUG_URL")" || bad=1
  echo "clean build:"; echo "$clean"; echo "bugged build:"; echo "$bug"
  echo "$clean" | grep -q PRESENT && { echo "FAIL: clean build shows a planted bug"; bad=1; }
  echo "$bug" | grep -q ': absent' && { echo "FAIL: a planted bug is not visible on the bugged build"; bad=1; }
fi
[ $bad = 0 ] && echo "answer key OK" || echo "answer key NOT OK"
exit $bad
