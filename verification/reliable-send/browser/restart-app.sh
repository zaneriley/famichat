#!/usr/bin/env bash
# Gives the app an empty database and starts it again. CI uses this as the
# RESET command of run-seeds.sh. Run it from anywhere.
#
# Needs: mix, psql, curl, and the POSTGRES_* and PORT environment variables
# that the app reads (MIX_ENV=test). The server log goes to $APP_LOG.
set -euo pipefail
backend="$(cd "$(dirname "$0")/../../../backend" && pwd)"
pidfile="${APP_PIDFILE:-/tmp/famichat-browser-check.pid}"
log="${APP_LOG:-/tmp/famichat-browser-check.log}"
# With MIX_ENV=test the app adds "_test" to POSTGRES_DB (config/runtime.exs).
db="${POSTGRES_DB}_test"

case "${1:-}" in
  "") ;;
  --keep-data|--age-access) [[ "$MIX_ENV" == test && "$POSTGRES_DB" == browser ]] ;;
  *) exit 2 ;;
esac

if [ -f "$pidfile" ]; then
  kill "$(cat "$pidfile")" 2>/dev/null || true
  for _ in $(seq 1 50); do kill -0 "$(cat "$pidfile")" 2>/dev/null || break; sleep 0.2; done
  rm -f "$pidfile"
fi

cd "$backend"
server=(phx.server)
if [[ $# -eq 0 ]]; then
  PGPASSWORD="$POSTGRES_PASSWORD" psql -q -h "$POSTGRES_HOST" -p "$POSTGRES_PORT" \
    -U "$POSTGRES_USER" -d postgres \
    -c "DROP DATABASE IF EXISTS \"$db\" WITH (FORCE)" \
    -c "CREATE DATABASE \"$db\""
  mix ecto.migrate --quiet
elif [[ "$1" == --age-access ]]; then
  server=(run --no-start ../verification/session/browser/aged.exs)
fi
origin="http://localhost:$PORT"
curl_flags=(-s)
if [[ -n "${BROWSER_TLS_DIR:-}" ]]; then
  origin="https://localhost:$PORT"
  export WEBAUTHN_ORIGIN="$origin" URL_SCHEME=https URL_PORT="$PORT"
  server=(run --no-start ../verification/reliable-send/browser/https.exs)
  curl_flags+=("--cacert" "$BROWSER_TLS_DIR/local.crt")
fi
nohup mix "${server[@]}" >>"$log" 2>&1 &
echo $! >"$pidfile"

for _ in $(seq 1 60); do
  if [ "$(curl "${curl_flags[@]}" -o /dev/null -w '%{http_code}' "$origin/up")" = 200 ]; then
    exit 0
  fi
  sleep 1
done
echo "app did not start; see $log" >&2
exit 1
