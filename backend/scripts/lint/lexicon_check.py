#!/usr/bin/env python3
"""Naming check: finds retired names from docs/ia-lexicon.md.

The word list is not copied here. The checker reads the "## Retired Terms"
table of docs/ia-lexicon.md each time it runs:

    | Retired | Use instead | Applies to |
    |---|---|---|
    | `household` | `family` | code, docs, ui |

Every retired name is in backticks. A row may end its names with a note in
parentheses. A row whose note says "suffix" lists module name suffixes (see
below). "Applies to" is any of code, docs, ui. A table that does not have this
shape stops the check with exit status 2: it never passes on a broken table.

Usage:
    python3 -I lexicon_check.py --scope code|docs|ui [--root DIR]
        [--lexicon FILE] [--baseline FILE] [--report all|new|none]

stdout: one key per finding, "path|term|n" (path from the repo root; n counts
        the lines in that file that use the term, so no line number),
        ready for scripts/lint/ratchet.sh.
stderr: a report with path:line for each finding (with --report new, only
        for keys that are not in --baseline).
Exit:   0 when the scan ran (the ratchet decides pass or fail), 2 when the
        lexicon table cannot be read.

Scopes
  code  backend/lib, backend/test, backend/config, backend/priv/repo (not
        migrations: a migration is history and cannot be renamed),
        backend/assets/js, backend/assets/tests, backend/infra/*/{src,tests,
        examples,js}, .github/workflows. Build output and vendored files are
        skipped (node_modules, target, pkg, _build, deps, priv/static, and
        binary files such as assets/wasm/*.wasm).
  docs  docs/**/*.md except history and the files that name retired words on
        purpose: docs/ia-lexicon.md, docs/ia-boundary-guardrails.md,
        docs/BACKLOG-ARCHIVE.md, and the ADRs up to number HISTORY_ADR_MAX
        (an ADR is a dated record; new ADRs are checked).
  ui    text a person sees: msgid and msgstr in backend/priv/gettext/**/*.po,
        and string literals passed to gettext(), ngettext(), dgettext() and
        their variants in backend/lib/**/*.ex and *.heex.

Matching
  A name with a capital letter or a dot (`SpaController`, `Famichat.Crypto.MLS`)
  is matched exactly, as an identifier: `ConversationCryptoTest` does not hit
  `ConversationCrypto`, but `Famichat.Crypto.MLS.Group` does hit.
  A lower-case name (`soft delete`, `last_acked_seq`, `purge`) is matched as
  words, ignoring case, with space, `_`, `-` or a camelCase join between the
  words: `soft delete`, `soft_delete`, `soft-delete`, `softDelete` and
  `SoftDelete` all hit. Word edges count, so `account` does not hit
  `accountable`. A plural of the last word hits too (`participants`,
  `households`); other endings do not (`redacted`, `purged`), because those
  forms are mostly another sense of the word (logs are "redacted").
  In the ui scope every name is matched as words, so `KeyPackage` also hits
  "key package".
  When one hit lies inside a longer hit on the same line, only the longer term
  counts.
  In docs, a name whose row does not apply to code is not matched inside
  `inline code`: there it names code (`Famichat.Accounts`), which the code
  scope governs.
  A matched line can be written with the term on two lines in prose; that is
  missed (the scan is per line).
  Library names that are not ours are skipped: LIBRARY_USES below.

Module name suffixes (the row whose note says "suffix")
  Only module and type names: Elixir `defmodule A.B.FooService`, and Rust
  `struct|enum|trait|type FooHelper` or `mod foo_utils`. The word "service"
  anywhere else does not hit. The key term is the suffix, e.g. `Service`.

Exceptions
  Put `lexicon:allow <term> <reason>` on the same line (in any comment), or
  in a comment-only line just above it (formatters move comments there). In a
  .po file, put it in a `#` comment above the entry. <term> is the retired
  name; spaces may be written as `_` or `-`. The reason is required.
"""

from __future__ import annotations

import argparse
import os
import re
import sys

HISTORY_ADR_MAX = 14
# Words a library or protocol owns, matched before the retired-name scan and
# blanked out. Keep this list short and give each a reason.
LIBRARY_USES = [
    re.compile(r"\bredact:\s*true\b"),  # Ecto schema field option
]
VALID_SCOPES = ("code", "docs", "ui")
SKIP_DIRS = {"node_modules", "target", "pkg", "_build", "deps", ".git", "static"}
CODE_EXTS = {
    ".ex", ".exs", ".heex", ".eex", ".leex",
    ".js", ".mjs", ".cjs", ".ts", ".tsx", ".jsx",
    ".rs", ".yml", ".yaml",
}
SUFFIX_MODULE_RE = re.compile(r"\bdefmodule\s+([A-Z][A-Za-z0-9_.]*)")
RUST_ITEM_RE = re.compile(
    r"^\s*(?:pub(?:\([^)]*\))?\s+)?(struct|enum|trait|type|mod)\s+([A-Za-z_][A-Za-z0-9_]*)"
)
COMMENT_LINE_RE = re.compile(r"\s*(#|//|<!--|--)")
ALLOW_RE = re.compile(r"lexicon:allow\s+(\S+)\s+\S")
GETTEXT_RE = re.compile(r"(?<![\w.:])(d?)(p?)(n?)gettext(?:_noop)?\s*\(?\s*")
STRING_RE = re.compile(r'"((?:[^"\\\n]|\\.)*)"')


class LexiconError(Exception):
    pass


# --------------------------------------------------------------------------
# Lexicon table
# --------------------------------------------------------------------------


def split_row(line: str) -> list[str]:
    line = line.strip()
    if not (line.startswith("|") and line.endswith("|")):
        raise LexiconError(f"table row does not start and end with '|': {line}")
    return [cell.strip() for cell in line[1:-1].split("|")]


def parse_names(cell: str, lineno: int) -> tuple[list[str], str]:
    """Returns the backticked names in a Retired cell and its note."""
    names = re.findall(r"`([^`]+)`", cell)
    rest = re.sub(r"`[^`]+`", "", cell)
    note = ""
    match = re.search(r"\(([^)]*)\)\s*$", rest)
    if match:
        note = match.group(1).strip()
        rest = rest[: match.start()]
    if not names:
        raise LexiconError(f"line {lineno}: no backticked name in Retired cell: {cell!r}")
    if rest.replace(",", "").strip():
        raise LexiconError(
            f"line {lineno}: text outside backticks in Retired cell: {rest.strip()!r}"
        )
    return [name.strip() for name in names], note


def parse_lexicon(path: str) -> list[dict]:
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except OSError as error:
        raise LexiconError(f"cannot read {path}: {error}") from error

    start = next(
        (i for i, line in enumerate(lines) if line.strip() == "## Retired Terms"), None
    )
    if start is None:
        raise LexiconError("no '## Retired Terms' heading")

    table_start = None
    for i in range(start + 1, len(lines)):
        if lines[i].startswith("## "):
            break
        if lines[i].lstrip().startswith("|"):
            table_start = i
            break
    if table_start is None:
        raise LexiconError("no table under '## Retired Terms'")

    header = [cell.lower() for cell in split_row(lines[table_start])]
    if header != ["retired", "use instead", "applies to"]:
        raise LexiconError(
            f"line {table_start + 1}: header must be | Retired | Use instead | Applies to |, got {header}"
        )
    if table_start + 1 >= len(lines) or not re.fullmatch(
        r"\|(\s*:?-+:?\s*\|){3}", lines[table_start + 1].strip()
    ):
        raise LexiconError(f"line {table_start + 2}: missing |---|---|---| separator row")

    rules = []
    for i in range(table_start + 2, len(lines)):
        line = lines[i]
        if not line.lstrip().startswith("|"):
            break
        cells = split_row(line)
        if len(cells) != 3:
            raise LexiconError(f"line {i + 1}: expected 3 columns, got {len(cells)}: {line}")
        names, note = parse_names(cells[0], i + 1)
        scopes = [s.strip().strip("`") for s in cells[2].split(",")]
        if not scopes or any(s not in VALID_SCOPES for s in scopes):
            raise LexiconError(
                f"line {i + 1}: Applies to must be a list of code, docs, ui; got {cells[2]!r}"
            )
        rules.append(
            {
                "names": names,
                "note": note,
                "suffix": "suffix" in note.lower(),
                "scopes": set(scopes),
                "use_instead": cells[1],
                "line": i + 1,
            }
        )
    if not rules:
        raise LexiconError("the Retired Terms table has no rows")
    return rules


# --------------------------------------------------------------------------
# Patterns
# --------------------------------------------------------------------------


def words_of(name: str) -> list[str]:
    name = re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", name)
    name = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1 \2", name)
    return [w.lower() for w in re.split(r"[\s_\-.]+", name) if w]


def word_pattern(name: str) -> str:
    words = words_of(name)
    last = words[-1]
    parts = [re.escape(w) for w in words[:-1]] + [re.escape(last) + "(?:s|es)?"]
    body = r"[\s_\-]?".join(parts)
    left = r"(?:(?<![A-Za-z0-9])|(?<=[a-z0-9])(?=[A-Z]))"
    right = r"(?![a-z0-9])"
    return left + "(?i:" + body + ")" + right


def exact_pattern(name: str) -> str:
    return r"(?<![A-Za-z0-9_])" + re.escape(name) + r"(?![a-z0-9_])"


def is_identifier_name(name: str) -> bool:
    return bool(re.search(r"[A-Z.]", name))


def build_matchers(rules: list[dict], scope: str) -> tuple[list, list[str]]:
    matchers = []
    suffixes = []
    for rule in rules:
        if scope not in rule["scopes"]:
            continue
        if rule["suffix"]:
            suffixes.extend(rule["names"])
            continue
        for name in rule["names"]:
            if scope != "ui" and is_identifier_name(name):
                pattern = exact_pattern(name)
            else:
                pattern = word_pattern(name)
            # A cheap substring test before the regex: the longest word.
            anchor = max(words_of(name), key=len)
            matchers.append((name, re.compile(pattern), anchor))
    return matchers, suffixes


def normalize(term: str) -> str:
    return re.sub(r"[\s_\-`]", "", term).lower()


def allowed_terms(text: str) -> set[str]:
    return {normalize(m.group(1)) for m in ALLOW_RE.finditer(text)}


def find_terms(text: str, matchers: list) -> list[tuple[str, int, int]]:
    lower = text.lower()
    hits = []
    for name, regex, anchor in matchers:
        if anchor not in lower:
            continue
        for match in regex.finditer(text):
            hits.append((name, match.start(), match.end()))
    kept = []
    for hit in hits:
        inside = any(
            other is not hit
            and other[0] != hit[0]
            and other[1] <= hit[1]
            and hit[2] <= other[2]
            and (other[2] - other[1]) > (hit[2] - hit[1])
            for other in hits
        )
        if not inside:
            kept.append(hit)
    return kept


def suffix_hits(line: str, path: str, suffixes: list[str], matchers: list) -> list[str]:
    found = []
    names = []
    match = SUFFIX_MODULE_RE.search(line)
    if match:
        names.append(("camel", match.group(1).split(".")[-1]))
    if path.endswith(".rs"):
        rust = RUST_ITEM_RE.search(line)
        if rust:
            kind = "snake" if rust.group(1) == "mod" else "camel"
            names.append((kind, rust.group(2)))
    for kind, name in names:
        # A name that is itself a retired term is counted under that term.
        if any(regex.fullmatch(name) for _, regex, _ in matchers):
            continue
        for suffix in sorted(suffixes, key=len, reverse=True):
            if kind == "camel" and name.endswith(suffix):
                found.append(suffix)
                break
            if kind == "snake" and (
                name == suffix.lower() or name.endswith("_" + suffix.lower())
            ):
                found.append(suffix)
                break
    return found


# --------------------------------------------------------------------------
# Files
# --------------------------------------------------------------------------


def walk(root: str, rel: str, exts: set[str] | None, skip_dirs=SKIP_DIRS):
    base = os.path.join(root, rel)
    if os.path.isfile(base):
        yield rel
        return
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d not in skip_dirs)
        for filename in sorted(filenames):
            if exts is None or os.path.splitext(filename)[1] in exts:
                yield os.path.relpath(os.path.join(dirpath, filename), root)


def code_files(root: str):
    for rel in ["backend/lib", "backend/test", "backend/config", "backend/assets/js",
                "backend/assets/tests", ".github/workflows"]:
        yield from walk(root, rel, CODE_EXTS)
    for rel in walk(root, "backend/priv/repo", CODE_EXTS):
        if "/migrations/" not in rel:
            yield rel
    infra = os.path.join(root, "backend/infra")
    if os.path.isdir(infra):
        for crate in sorted(os.listdir(infra)):
            for sub in ("src", "tests", "examples", "js"):
                yield from walk(root, f"backend/infra/{crate}/{sub}", CODE_EXTS)


DOCS_EXCLUDED = {
    "docs/ia-lexicon.md",  # defines the retired names
    "docs/ia-boundary-guardrails.md",  # names them in its "avoid" list
    "docs/BACKLOG-ARCHIVE.md",  # finished work, kept as history
}


def docs_files(root: str):
    for rel in walk(root, "docs", {".md"}, skip_dirs={".git"}):
        if rel in DOCS_EXCLUDED:
            continue
        adr = re.fullmatch(r"docs/decisions/(\d+)-.*\.md", rel)
        if adr and int(adr.group(1)) <= HISTORY_ADR_MAX:
            continue
        yield rel


def read_text(root: str, rel: str) -> str | None:
    try:
        with open(os.path.join(root, rel), encoding="utf-8") as handle:
            return handle.read()
    except (UnicodeDecodeError, OSError):
        return None


# --------------------------------------------------------------------------
# Scans
# --------------------------------------------------------------------------


def blank(line: str, regexes) -> str:
    for regex in regexes:
        line = regex.sub(lambda m: " " * len(m.group(0)), line)
    return line


def scan_lines(root, files, matchers, suffixes, not_in_code_spans=frozenset()):
    for rel in files:
        text = read_text(root, rel)
        if text is None:
            continue
        lines = text.splitlines()
        for lineno, line in enumerate(lines, 1):
            allow = allowed_terms(line)
            # A formatter may move a trailing comment onto its own line above.
            if lineno > 1 and COMMENT_LINE_RE.match(lines[lineno - 2]):
                allow |= allowed_terms(lines[lineno - 2])
            scanned = blank(line, LIBRARY_USES)
            spans = [m.span() for m in re.finditer(r"`[^`]+`", scanned)] if not_in_code_spans else []
            terms = [
                name
                for name, start, end in find_terms(scanned, matchers)
                if not (name in not_in_code_spans and any(a <= start and end <= b for a, b in spans))
            ]
            if suffixes:
                terms += suffix_hits(line, rel, suffixes, matchers)
            for term in dict.fromkeys(terms):
                if normalize(term) not in allow:
                    yield rel, lineno, term, line.strip()


def po_strings(text: str):
    """Yields (lineno, string, comments) for each msgid/msgstr in a .po file."""
    comments: list[str] = []
    current = None
    lines = text.splitlines()
    for lineno, line in enumerate(lines, 1):
        stripped = line.strip()
        if not stripped:
            if current:
                yield current
                current = None
            comments = []
            continue
        if stripped.startswith("#"):
            if current:
                yield current
                current = None
            comments.append(stripped)
            continue
        keyword = re.match(r'^(msgid|msgid_plural|msgstr(?:\[\d+\])?|msgctxt)\s+"(.*)"$', stripped)
        if keyword:
            if current:
                yield current
            if keyword.group(1) == "msgctxt":
                current = None
                continue
            current = [lineno, keyword.group(2), list(comments)]
            continue
        cont = re.match(r'^"(.*)"$', stripped)
        if cont and current:
            current[1] += cont.group(1)
    if current:
        yield current


def gettext_strings(text: str):
    """Yields (lineno, string) for user-visible literals in gettext calls."""
    for call in GETTEXT_RE.finditer(text):
        domain, context, plural = (bool(call.group(i)) for i in (1, 2, 3))
        wanted = int(domain) + int(context) + 1 + int(plural)
        skip = int(domain) + int(context)
        pos = call.end()
        for index in range(wanted):
            literal = STRING_RE.match(text, pos)
            if not literal:
                break
            if index >= skip:
                yield text.count("\n", 0, literal.start()) + 1, literal.group(1)
            after = re.match(r"\s*,\s*", text[literal.end():])
            if not after:
                break
            pos = literal.end() + after.end()


def scan_ui(root, matchers):
    po_files = [rel for rel in walk(root, "backend/priv/gettext", {".po"})]
    for rel in po_files:
        text = read_text(root, rel)
        if text is None:
            continue
        for lineno, string, comments in po_strings(text):
            allow = allowed_terms("\n".join(comments))
            for term in dict.fromkeys(n for n, _, _ in find_terms(string, matchers)):
                if normalize(term) not in allow:
                    yield rel, lineno, term, string
    for rel in walk(root, "backend/lib", {".ex", ".heex", ".eex"}):
        text = read_text(root, rel)
        if text is None:
            continue
        lines = text.splitlines()
        for lineno, string in gettext_strings(text):
            allow = allowed_terms(lines[lineno - 1])
            for term in dict.fromkeys(n for n, _, _ in find_terms(string, matchers)):
                if normalize(term) not in allow:
                    yield rel, lineno, term, string


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--scope", required=True, choices=VALID_SCOPES)
    parser.add_argument("--root", default=None, help="repo root (default: from this file)")
    parser.add_argument("--lexicon", default=None, help="default: <root>/docs/ia-lexicon.md")
    parser.add_argument("--baseline", default=None)
    parser.add_argument("--report", choices=("all", "new", "none"), default="new")
    args = parser.parse_args(argv)

    root = args.root or os.path.abspath(
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..")
    )
    lexicon = args.lexicon or os.path.join(root, "docs", "ia-lexicon.md")
    try:
        rules = parse_lexicon(lexicon)
    except LexiconError as error:
        print(f"lexicon check: cannot read the Retired Terms table in {lexicon}: {error}",
              file=sys.stderr)
        return 2

    matchers, suffixes = build_matchers(rules, args.scope)
    if args.scope == "code":
        hits = scan_lines(root, code_files(root), matchers, suffixes)
    elif args.scope == "docs":
        prose_only = frozenset(
            name for rule in rules if "code" not in rule["scopes"] for name in rule["names"]
        )
        hits = scan_lines(root, docs_files(root), matchers, [], prose_only)
    else:
        hits = scan_ui(root, matchers)

    known = set()
    if args.baseline and os.path.isfile(args.baseline):
        with open(args.baseline, encoding="utf-8") as handle:
            known = {line.strip() for line in handle if line.strip()}

    use_instead = {}
    for rule in rules:
        for name in rule["names"]:
            use_instead[name] = rule["use_instead"]

    # One key per use: "path|term|n" is the n-th line in path that uses term.
    # So a further use in a file that already has some is a new key too.
    keys = set()
    seen: dict[tuple[str, str], int] = {}
    for rel, lineno, term, text in hits:
        n = seen.get((rel, term), 0) + 1
        seen[(rel, term)] = n
        key = f"{rel}|{term}|{n}"
        keys.add(key)
        if args.report == "all" or (args.report == "new" and key not in known):
            print(f"{rel}:{lineno}: retired `{term}` (use instead: {use_instead.get(term, '?')}): "
                  f"{text[:160]}", file=sys.stderr)
    for key in sorted(keys):
        print(key)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
