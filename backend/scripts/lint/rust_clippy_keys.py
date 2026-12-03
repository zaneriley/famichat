#!/usr/bin/env python3
"""Turn `cargo clippy --message-format=json` output into ratchet keys.

Usage: rust_clippy_keys.py <path-prefix> <lint>... < clippy.json

<path-prefix> is the workspace dir relative to the current dir, with a
trailing slash (`infra/` from backend/). File names in the JSON are relative
to the workspace dir.

Prints one key per line for each finding of a listed lint:

    <path-prefix><file>|<lint>|<item>            one finding in the item
    <path-prefix><file>|<lint>|<item>|x<count>   several findings in the item

<item> is the path of the innermost named item around the finding, such as
`Reader::u64` or `tests::round_trip` (`-` at the top of a file). A key has
no line number, so moving code does not change it. A second finding of the
same lint in the same item changes the count, so it shows as a new key.

Exits with 1, and prints the messages, when the build has an error that is
not a finding of a listed lint (code that does not compile), or when the
JSON has no build-finished message.
Only the Python standard library is used.
"""

import collections
import json
import re
import sys

ITEM_KEYWORDS = {"fn", "mod", "struct", "enum", "union", "trait", "impl",
                 "const", "static", "type", "macro_rules"}


def tokens(source):
    """Yields (kind, text, line) for the identifiers and the punctuation of
    Rust source. Comments, strings, character literals and lifetimes are
    skipped."""
    i, line, n = 0, 1, len(source)
    while i < n:
        c = source[i]
        if c == "\n":
            line += 1
            i += 1
        elif c.isspace():
            i += 1
        elif source.startswith("//", i):
            while i < n and source[i] != "\n":
                i += 1
        elif source.startswith("/*", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if source.startswith("/*", i):
                    depth, i = depth + 1, i + 2
                elif source.startswith("*/", i):
                    depth, i = depth - 1, i + 2
                else:
                    line += source[i] == "\n"
                    i += 1
        elif re.match(r'(?:b|c)?r#*"', source[i:i + 260]):
            m = re.match(r'(?:b|c)?r(#*)"', source[i:])
            end = source.find('"' + m.group(1), i + m.end())
            end = n if end < 0 else end + 1 + len(m.group(1))
            line += source.count("\n", i, end)
            i = end
        elif c == '"' or source.startswith(('b"', 'c"'), i):
            i += 1 if c == '"' else 2
            while i < n and source[i] != '"':
                if source[i] == "\\":
                    i += 1
                line += source[i] == "\n" if i < n else 0
                i += 1
            i += 1
        elif c == "'" or source.startswith("b'", i):
            start = i + (1 if c == "'" else 2)
            m = re.match(r"(?:\\(?:x[0-9a-fA-F]{2}|u\{[0-9a-fA-F_]*\}|.)|[^\\'\n])'",
                         source[start:start + 16])
            if m:
                i = start + m.end()  # a character literal
            else:
                # A lifetime or a label, such as 'static: skip its name too.
                m = re.match(r"[A-Za-z0-9_]*", source[start:])
                i = start + m.end()
        elif c.isalpha() or c == "_":
            m = re.match(r"[A-Za-z_][A-Za-z0-9_]*", source[i:])
            word = m.group(0)
            if word == "r" and source.startswith("r#", i) and re.match(r"r#[A-Za-z_]", source[i:]):
                m = re.match(r"r#([A-Za-z_][A-Za-z0-9_]*)", source[i:])
                word = m.group(1)
            yield ("ident", word, line)
            i += m.end()
        else:
            yield ("punct", c, line)
            i += 1


def items(source):
    """Returns (path, first_line, last_line) for each named item."""
    toks = list(tokens(source))
    found = []
    # Each open brace: the item path it belongs to (None for a plain block).
    stack = []
    path = []
    pending = None  # (name, line) of an item whose body has not started
    i = 0
    while i < len(toks):
        kind, text, line = toks[i]
        if kind == "ident" and text in ITEM_KEYWORDS and pending is None:
            name = item_name(toks, i)
            if name is not None:
                pending = (name, line)
        elif kind == "punct" and text == "{":
            if pending is not None:
                path.append(pending[0])
                stack.append((True, pending[1]))
                pending = None
            else:
                stack.append((False, line))
        elif kind == "punct" and text == "}":
            if stack:
                named, first = stack.pop()
                if named:
                    found.append(("::".join(path), first, line))
                    path.pop()
        elif kind == "punct" and text == ";" and pending is not None:
            # An item with no body: `mod x;`, `struct X(u8);`, `const X: u8 = 1;`
            found.append(("::".join(path + [pending[0]]), pending[1], line))
            pending = None
        i += 1
    return found


def item_name(toks, i):
    """The name of the item that starts with the keyword at toks[i]."""
    keyword = toks[i][1]
    nxt = toks[i + 1] if i + 1 < len(toks) else None
    prev = toks[i - 1][1] if i > 0 else ""
    if keyword in ("const", "static", "impl") and prev in ("*", "<", ",", "&", ":", "(", ">", "raw"):
        return None  # `*const T`, `<const N: usize>`, `x: impl Trait`
    if keyword == "macro_rules":
        after = toks[i + 2] if i + 2 < len(toks) else None
        if nxt and nxt[1] == "!" and after and after[0] == "ident":
            return after[1]
        return None
    if keyword == "impl":
        # `impl<T> Trait for Type<T> where ... {`: the name is Type.
        depth, name, j = 0, None, i + 1
        while j < len(toks):
            kind, text, _ = toks[j]
            if text == "<":
                depth += 1
            elif text == ">":
                depth = max(0, depth - 1)
            elif text in ("{", ";"):
                break
            elif kind == "ident" and depth == 0:
                if text == "where":
                    break
                if text == "for":
                    name = None
                elif text not in ("dyn", "unsafe", "const", "mut"):
                    name = text
            j += 1
        return name or "impl"
    if keyword in ("const", "static", "type", "fn", "mod", "struct", "enum",
                   "union", "trait"):
        if nxt is None or nxt[0] != "ident":
            return None  # `const {`, `fn(` pointer types, `impl Trait`
        if keyword in ("const", "static") and nxt[1] in ("fn", "unsafe", "mut", "async", "extern"):
            return None if nxt[1] != "mut" else name_after(toks, i + 2)
        if keyword == "type" and i > 0 and toks[i - 1][1] == "=":
            return None
        return nxt[1]
    return None


def name_after(toks, j):
    return toks[j][1] if j < len(toks) and toks[j][0] == "ident" else None


def enclosing(found, line):
    best = None
    for path, first, last in found:
        if first <= line <= last and (best is None or first >= best[1]):
            best = (path, first, last)
    return best[0] if best else "-"


def call_site(span):
    """The span in the user's code: out of local macro expansions."""
    while span.get("expansion") and span["expansion"].get("span"):
        span = span["expansion"]["span"]
    return span


def main():
    prefix, lints = sys.argv[1], set(sys.argv[2:])
    counts = collections.Counter()
    seen = set()
    other_errors = []
    item_cache = {}
    finished = False
    for raw in sys.stdin:
        try:
            message = json.loads(raw)
        except ValueError:
            continue
        if message.get("reason") == "build-finished":
            finished = True
        if message.get("reason") != "compiler-message":
            continue
        diag = message["message"]
        code = (diag.get("code") or {}).get("code")
        primary = [s for s in diag.get("spans", []) if s.get("is_primary")]
        if code not in lints:
            if diag.get("level") == "error" and not diag["message"].startswith("aborting"):
                other_errors.append(diag.get("rendered") or diag["message"])
            continue
        if not primary:
            counts[(prefix + "-", code, "-")] += 1
            continue
        span = call_site(primary[0])
        where = (span["file_name"], span["line_start"], span["column_start"], code)
        if where in seen:
            continue  # the same finding from two targets of one crate
        seen.add(where)
        file_name = span["file_name"]
        if file_name not in item_cache:
            try:
                with open(prefix + file_name, encoding="utf-8") as handle:
                    item_cache[file_name] = items(handle.read())
            except OSError:
                item_cache[file_name] = []
        item = enclosing(item_cache[file_name], span["line_start"])
        counts[(prefix + file_name, code, item)] += 1
    for (file_name, code, item), count in sorted(counts.items()):
        suffix = "" if count == 1 else "|x%d" % count
        print("%s|%s|%s%s" % (file_name, code, item, suffix))
    if not finished:
        other_errors.append("cargo clippy did not finish (no build-finished message)")
    if other_errors:
        sys.stderr.write("rust clippy keys: the build has errors that are not findings:\n")
        for rendered in other_errors:
            sys.stderr.write(rendered + "\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
