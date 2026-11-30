#!/usr/bin/env bash
# Measures what the server track says it does, against a running system on a
# scratch database. See scripts/measure_server_track.exs.
#
#     scripts/measure_server_track.sh [out.json]
#
# With the dev stack (docker compose) up, from backend/ on the host:
#
#     ./run cmd scripts/measure_server_track.sh .tmp/measure_server_track.json
#
# (The path is inside the web container, relative to backend/. `.tmp/` is
# ignored by git and is on the bind mount, so the file is also on the host.)
#
# It runs in MIX_ENV=test: the test build has the real OpenMLS client of the
# harness (Famichat.MlsTestClient) and no code reloader in front of each
# request. It does not touch
# the test database: the script makes and drops its own.
set -o errexit
set -o pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

export MIX_ENV=test

# config/test.exs needs SECRET_KEY_BASE. A random value works for a scratch
# run.
if [[ -z "${SECRET_KEY_BASE:-}" ]]; then
  SECRET_KEY_BASE="$(head -c 48 /dev/urandom | base64 | tr -d '\n')"
  export SECRET_KEY_BASE
fi

exec mix run --no-start scripts/measure_server_track.exs "${@}"
