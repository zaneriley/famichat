#!/usr/bin/env bash

# Proves that `./run lint:lexicon` (the naming check) fails on retired names
# and passes on a clean tree. Each case plants a change in a temporary copy of
# the repo (never the real tree) and runs the real lint:lexicon body from
# backend/run there. The planted names are built from pieces so that this
# file does not hold them whole.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
repo_dir="$(cd "${backend_dir}/.." && pwd)"
work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT

lint_body="$(awk '
  /^function lint:lexicon \{/ { inside = 1; next }
  inside && /^\}/ { exit }
  inside { print }
' "${backend_dir}/run")"
if [[ -z "${lint_body}" ]]; then
  printf 'tooling test failed: lint:lexicon not found in backend/run\n' >&2
  exit 1
fi

# The retired names used below, in pieces.
old_family="house""hold"
mls_word="ep""och"
suffix_module="Planted""Service"

fresh_copy() {
  rm -rf "${work_dir}/repo"
  mkdir -p "${work_dir}/repo"
  tar -C "${repo_dir}" \
    --exclude=node_modules --exclude=target --exclude=_build --exclude=deps \
    --exclude=pkg --exclude=static \
    -cf - docs .github backend/lib backend/test backend/config backend/priv \
    backend/assets/js backend/assets/tests backend/infra backend/scripts \
    backend/lint-baseline backend/run |
    tar -C "${work_dir}/repo" -xf -
}

# Runs lint:lexicon in the copy; sets $status and $output.
run_lint() {
  set +e
  output="$(cd "${work_dir}/repo/backend" &&
    bash -c "set -o pipefail; function lint:lexicon {
${lint_body}
}; lint:lexicon" 2>&1)"
  status=$?
  set -e
}

failures=0
expect() {
  local name="$1" want="$2" needle="$3"
  run_lint
  local shown
  shown="$(grep -F -- "${needle}" <<<"${output}" | head -n 2 || true)"
  printf 'case %s: exit %s (want %s)\n' "${name}" "${status}" "${want}"
  [[ -n "${shown}" ]] && printf '  %s\n' "${shown//$'\n'/$'\n'  }"
  if [[ "${want}" == "0" && "${status}" -ne 0 ]] ||
    [[ "${want}" != "0" && "${status}" -eq 0 ]] ||
    [[ -z "${shown}" ]]; then
    printf 'tooling test failed: case %s\n%s\n' "${name}" "${output}" >&2
    failures=$((failures + 1))
  fi
}

lexicon="${work_dir}/repo/docs/ia-lexicon.md"

fresh_copy
expect "clean tree passes" 0 "ratchet lexicon-ui: ok"

fresh_copy
printf 'defmodule Famichat.Chat.Planted do\n  def owner(%s_id), do: %s_id\nend\n' \
  "${old_family}" "${old_family}" >"${work_dir}/repo/backend/lib/famichat/chat/planted.ex"
expect "new retired code identifier fails" 1 "backend/lib/famichat/chat/planted.ex|${old_family}"

fresh_copy
printf '# Planted\n\nEach %s gets one space.\n' "${old_family}" >"${work_dir}/repo/docs/planted.md"
expect "retired word in a new doc fails" 1 "docs/planted.md|${old_family}"

fresh_copy
printf '<p>{gettext("Your %s changed")}</p>\n' "${mls_word}" \
  >"${work_dir}/repo/backend/lib/famichat_web/components/planted.html.heex"
expect "MLS word in a gettext() string fails" 1 "planted.html.heex|"

fresh_copy
printf '\nmsgid "Key package updated"\nmsgstr ""\n' \
  >>"${work_dir}/repo/backend/priv/gettext/en/LC_MESSAGES/default.po"
expect "MLS word in a .po msgid fails" 1 "default.po|KeyPackage"

fresh_copy
printf 'defmodule Famichat.Chat.%s do\n  @moduledoc "A service that sends things."\nend\n' \
  "${suffix_module}" >"${work_dir}/repo/backend/lib/famichat/chat/planted_module.ex"
expect "module named *Service fails" 1 "planted_module.ex|Service"

fresh_copy
printf '# Planted\n\nThe push service sends a message to each device.\n' \
  >"${work_dir}/repo/docs/planted.md"
printf 'defmodule Famichat.Chat.Planted do\n  @moduledoc "The service that sends a push."\nend\n' \
  >"${work_dir}/repo/backend/lib/famichat/chat/planted.ex"
expect "the word service in prose passes" 0 "ratchet lexicon-code: ok"

fresh_copy
first_key="$(head -n 1 "${work_dir}/repo/backend/lint-baseline/lexicon-code.txt")"
rm "${work_dir}/repo/${first_key%%|*}"
expect "fixed old violation asks for a baseline line removal" 1 "fixed, delete these lines"

fresh_copy
# A file that already has old uses gets one more: the count goes up, so it fails.
# The term is any lower-case retired name still in the code baseline.
old_key="$(grep -m 1 -E '\.ex\|[a-z_]+\|' "${work_dir}/repo/backend/lint-baseline/lexicon-code.txt")"
old_file="${old_key%%|*}"
old_term="${old_key#*|}"
old_term="${old_term%%|*}"
printf '\n# planted: one more %s use\n' "${old_term}" >>"${work_dir}/repo/${old_file}"
expect "one more use in a baselined file fails" 1 "${old_file}|${old_term}|"

fresh_copy
printf '# Planted\n\nOne %s per line, lexicon:allow %s planted test of the allow comment.\n' \
  "${old_family}" "${old_family}" >"${work_dir}/repo/docs/planted.md"
expect "allow comment with a reason passes" 0 "ratchet lexicon-docs: ok"

fresh_copy
printf 'defmodule Planted do\n  # lexicon:allow %s planted test of a comment above\n  def a, do: :%s\nend\n' \
  "${old_family}" "${old_family}" >"${work_dir}/repo/backend/lib/famichat/chat/planted.ex"
expect "allow comment on the line above passes" 0 "ratchet lexicon-code: ok"

fresh_copy
printf 'defmodule Planted do\n  # lexicon:allow %s planted test\n  def a, do: :ok\n  def b, do: :%s\nend\n' \
  "${old_family}" "${old_family}" >"${work_dir}/repo/backend/lib/famichat/chat/planted.ex"
expect "allow comment two lines above does not count" 1 "planted.ex|"

fresh_copy
printf 'defmodule Famichat.Chat.Planted do\n  def run(widget_ledger), do: widget_ledger\nend\n' \
  >"${work_dir}/repo/backend/lib/famichat/chat/planted.ex"
expect "a name not yet retired passes" 0 "ratchet lexicon-code: ok"
python3 -I - "${lexicon}" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
anchor = "|---|---|---|\n"
assert anchor in text, "separator row not found"
text = text.replace(anchor, anchor + "| `widget_ledger` | `ledger` | code |\n", 1)
open(path, "w", encoding="utf-8").write(text)
PY
expect "a row added to the lexicon table is picked up" 1 "planted.ex|widget_ledger"

fresh_copy
python3 -I - "${lexicon}" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
new, count = re.subn(r"^(\| `household` \| `family` )\| code, docs, ui \|$", r"\1|", text, count=1, flags=re.M)
assert count == 1, "household row not found"
open(path, "w", encoding="utf-8").write(new)
PY
expect "a row with a missing column fails loudly" 1 "expected 3 columns"

fresh_copy
python3 -I - "${lexicon}" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
text = text.replace("| Retired | Use instead | Applies to |", "| Retired | Applies to |", 1)
open(path, "w", encoding="utf-8").write(text)
PY
expect "a header with a missing column fails loudly" 1 "header must be"

if [[ "${failures}" -ne 0 ]]; then
  printf 'lexicon check tooling tests failed (%s case(s))\n' "${failures}" >&2
  exit 1
fi
printf 'lexicon check tooling tests passed\n'
