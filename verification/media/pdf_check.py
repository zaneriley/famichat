#!/usr/bin/env python3
"""The PDF rule, checked from outside the module that cleans (media round
M13). The tools here share no code with it: exiftool, qpdf, poppler
(pdftoppm, pdftotext, pdfdetach, pdfimages) and Pillow.

Usage: pdf_check.py CORPUS SENT LISTING

CORPUS has the picked PDFs, SENT the files that `clean_pdf` wrote, LISTING
is what `clean_pdf` printed (one line for each file).

For each cleaned file:
  R2  no metadata: exiftool names only the allowed fields; no planted word
      is in the file's bytes, in its bytes with every stream opened (qpdf),
      or in a picture taken out of it (pdfimages).
  R3  same document: the same number of pages; each page draws to the same
      pixels at 100 dots an inch; the same text; the same attached files;
      the words of notes and the names and values of form fields are still
      there.
  not larger than the picked file.
A locked or signed PDF must be named so, and not written.

Controls (each must fail, or the checks prove nothing): the picked file
fails R2; the cleaned file with one letter of a page changed fails R3.
"""
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image

PLANTED = [b"PLANTED", b"35.6586", b"139.7454", b"Tokyo", b"iPhone"]
# What a viewer needs to show the document: its version, page count,
# language and tags (for reading aloud), and how to open it.
ALLOWED = {
    "PDF:PDFVersion", "PDF:Linearized", "PDF:PageCount", "PDF:HasXFA",
    "PDF:Language", "PDF:TaggedPDF", "PDF:PageLayout", "PDF:PageMode",
}
# A colour profile for printing stays byte for byte, as in a JPEG (the
# open point D7 of the 2026-12-08 review).
ALLOWED_GROUPS = re.compile(r"^ICC")
# What each corpus file must still hold after cleaning (bytes in the file
# with every stream opened).
KEPT = {
    "pdf-report.pdf": [b"Check this number", b"family_name", b"Riverside", b"list.txt"],
    "pdf-compact.pdf": [b"Check this number", b"family_name", b"Riverside", b"list.txt"],
}
# How each corpus file must come out.
NOT_WRITTEN = {
    "pdf-locked.pdf": "locked",
    "pdf-owner-locked.pdf": "locked",
    "pdf-signed.pdf": "signed",
}


def run(*args, **more):
    return subprocess.run(args, capture_output=True, check=False, **more)


def opened(path, work):
    """The file's bytes with every stream opened, by qpdf."""
    out = Path(work) / "opened.pdf"
    done = run("qpdf", "--qdf", "--object-streams=disable", str(path), str(out))
    return out.read_bytes() if done.returncode in (0, 3) and out.exists() else None


def fields(path):
    """The fields that exiftool names in the PDF and the rule does not allow."""
    bad = []
    found = json.loads(run("exiftool", "-j", "-a", "-G1", "-s", "-n", str(path)).stdout)[0]
    for key in found:
        group = key.partition(":")[0]
        if key == "SourceFile" or group in ("System", "ExifTool", "File"):
            continue
        if key not in ALLOWED and not ALLOWED_GROUPS.match(group):
            bad.append(f"field {key}")
    return bad


def r2(path):
    bad = fields(path)
    data = Path(path).read_bytes()
    bad += [f"bytes {word.decode()}" for word in PLANTED if word in data]
    with tempfile.TemporaryDirectory() as work:
        whole = opened(path, work)
        if whole is None:
            bad.append("qpdf cannot read it")
        else:
            bad += [f"opened bytes {word.decode()}" for word in PLANTED if word in whole]
        run("pdfimages", "-all", str(path), str(Path(work) / "picture"))
        for picture in sorted(Path(work).glob("picture*")):
            inside = picture.read_bytes()
            bad += [f"{picture.name} bytes {word.decode()}" for word in PLANTED if word in inside]
            inside_fields = json.loads(run("exiftool", "-j", "-a", "-G1", "-s", str(picture)).stdout)[0]
            for key in inside_fields:
                if re.match(r"^(IFD\d|ExifIFD|GPS|XMP|IPTC|Photoshop|MakerNotes|Comment)", key.partition(":")[0]) or key == "File:Comment":
                    bad.append(f"{picture.name} field {key}")
    return bad


def drawn(path, work, name):
    """Each page as pixels, at 100 dots an inch."""
    done = run("pdftoppm", "-r", "100", "-png", str(path), str(Path(work) / name))
    if done.returncode != 0:
        return None
    pages = []
    for page in sorted(Path(work).glob(f"{name}-*.png")):
        with Image.open(page) as image:
            pages.append((image.size, image.convert("RGB").tobytes()))
    return pages


def attached(path, work, name):
    folder = Path(work) / name
    folder.mkdir()
    run("pdfdetach", "-saveall", "-o", str(folder), str(path))
    return {file.name: file.read_bytes() for file in sorted(folder.iterdir())}


def r3(original, sent, kept=()):
    bad = []
    with tempfile.TemporaryDirectory() as work:
        a, b = drawn(original, work, "a"), drawn(sent, work, "b")
        if a is None or b is None or not a:
            return ["a page cannot be drawn"]
        if len(a) != len(b):
            bad.append(f"{len(a)} pages became {len(b)}")
        bad += [f"page {n + 1} draws differently" for n, (x, y) in enumerate(zip(a, b)) if x != y]
        text = [run("pdftotext", "-layout", str(p), "-").stdout for p in (original, sent)]
        if text[0] != text[1]:
            bad.append("the text differs")
        if attached(original, work, "fa") != attached(sent, work, "fb"):
            bad.append("the attached files differ")
        whole = opened(sent, work) or b""
        bad += [f"lost: {word.decode()}" for word in kept if word not in whole]
    return bad


def changed_page(sent, work):
    """The cleaned file with one letter of its first page changed."""
    opened_path = Path(work) / "c.pdf"
    run("qpdf", "--qdf", "--object-streams=disable", str(sent), str(opened_path))
    data = opened_path.read_bytes()
    at = data.find(b") Tj")
    if at < 2:
        return None
    data = data[: at - 1] + bytes([data[at - 1] ^ 0x01]) + data[at:]
    opened_path.write_bytes(data)
    return opened_path


def main(corpus, sent, listing):
    said = {}
    for line in Path(listing).read_text().splitlines():
        match = re.match(r"^(clean|locked|signed|refused) ([^:]+)", line)
        if match:
            said[match.group(2)] = match.group(1)
    failed = False
    for original in sorted(Path(corpus).glob("*.pdf")):
        name = original.name
        out = Path(sent) / name
        want = NOT_WRITTEN.get(name, "clean")
        if said.get(name) != want or out.exists() != (want == "clean"):
            print(f"FAIL {name}: {said.get(name)}, not {want}")
            failed = True
            continue
        if want != "clean":
            print(f"pass {name}: {want}, sent as it is")
            continue
        problems = r2(out) + r3(original, out, KEPT.get(name, ()))
        if out.stat().st_size > original.stat().st_size:
            problems.append("larger than the picked file")
        print(f"{'FAIL' if problems else 'pass'} {name}: "
              f"{original.stat().st_size} -> {out.stat().st_size} bytes {problems or ''}")
        failed |= bool(problems)
        before = r2(original)
        print(f"{'pass' if before else 'FAIL'} control R2 {name}: "
              f"{'original refused (%d problems)' % len(before) if before else 'original passed'}")
        failed |= not before
        with tempfile.TemporaryDirectory() as work:
            other = changed_page(out, work)
            seen = bool(other) and bool(r3(original, other))
        print(f"{'pass' if seen else 'FAIL'} control R3 {name}: "
              f"{'changed letter refused' if seen else 'changed letter passed'}")
        failed |= not seen
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:4]))
