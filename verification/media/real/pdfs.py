#!/usr/bin/env python3
"""The PDF module on a large set of real and odd PDFs (media round M13).

Usage: pdfs.py PDF_DIR OUT_DIR CLEAN_PDF

PDF_DIR: a folder of PDFs. The round used the test files of pdf.js
(github.com/mozilla/pdf.js, test/pdfs, commit 361b4734: 1,127 files, many
made to break readers). CLEAN_PDF: the built example
(backend/infra/target/release/examples/clean_pdf).

Each file is cleaned in a process of its own (a stop or 60 s counts as a
crash). Each cleaned file is then compared with the picked one: its first
5 pages drawn at 50 dots an inch (pdftoppm), its text (pdftotext), and the
fields that exiftool names. A picked file that pdftoppm cannot draw, or
does not draw the same two times, is counted apart.

Prints the counts and writes OUT_DIR/result.json. Takes about 20 minutes
on 4 cores. Not in CI.
"""
import collections
import concurrent.futures
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import pdf_check  # noqa: E402

src, out, binary = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
out.mkdir(parents=True, exist_ok=True)


def run(*args):
    return subprocess.run(["timeout", "60", *args], capture_output=True, check=False)


def drawn(path, work, name):
    run("pdftoppm", "-r", "50", "-l", "5", "-png", str(path), f"{work}/{name}")
    return [p.read_bytes() for p in sorted(Path(work).glob(f"{name}-*.png"))]


def one(name):
    said = run(binary, str(out), str(src / name)).stdout.decode(errors="replace").strip()
    what = said.split(" ")[0] if said else "crash"
    row = {"what": what}
    match = re.match(r"clean .+: (\d+) -> (\d+) bytes, (\d+) ms, problems (\[.*\]), second pass same: (\w+)", said)
    if what != "clean" or not match:
        return name, row
    row.update(before=int(match.group(1)), after=int(match.group(2)), ms=int(match.group(3)),
               own_check=match.group(4), again=match.group(5))
    with tempfile.TemporaryDirectory() as work:
        a, b = drawn(src / name, work, "a"), drawn(out / name, work, "b")
        if not a:
            row["draws"] = "picked file not drawn"
        elif a != drawn(src / name, work, "a2"):
            row["draws"] = "picked file not steady"
        elif len(a) != len(b):
            row["draws"] = f"pages {len(a)} -> {len(b)}"
        elif a != b:
            row["draws"] = "differently"
        else:
            row["draws"] = "same"
        text = [run("pdftotext", "-l", "5", str(p), "-").stdout for p in (src / name, out / name)]
        row["text"] = "same" if text[0] == text[1] else "differs"
        row["fields"] = pdf_check.fields(out / name)
    return name, row


names = sorted(p.name for p in src.glob("*.pdf"))
with concurrent.futures.ThreadPoolExecutor(3) as pool:
    result = dict(pool.map(one, names))
(out / "result.json").write_text(json.dumps(result, indent=1))
clean = [r for r in result.values() if r["what"] == "clean"]
print("files", len(result), dict(collections.Counter(r["what"] for r in result.values())))
print("draws", dict(collections.Counter(r.get("draws") for r in clean)))
print("text", dict(collections.Counter(r.get("text") for r in clean)))
print("own check not empty", sum(1 for r in clean if r.get("own_check") != "[]"),
      "second pass differs", sum(1 for r in clean if r.get("again") != "true"),
      "fields left", sum(1 for r in clean if r.get("fields")))
before, after = sum(r.get("before", 0) for r in clean), sum(r.get("after", 0) for r in clean)
print(f"bytes {before} -> {after} ({100 * (after / before - 1):.1f}%), larger:",
      sum(1 for r in clean if r.get("after", 0) > r.get("before", 0)),
      "slowest ms", max((r.get("ms", 0) for r in clean), default=0))
for name, row in result.items():
    if row["what"] == "clean" and (row.get("draws") in ("differently",) or str(row.get("draws")).startswith("pages")
                                   or row.get("text") == "differs" or row.get("fields")
                                   or row.get("own_check") != "[]" or row.get("again") != "true"):
        print(" ", name, {k: row[k] for k in ("draws", "text", "fields", "own_check", "again")})
