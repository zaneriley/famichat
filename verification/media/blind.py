#!/usr/bin/env python3
"""The "metadata blind" check: what the cleaner writes must not depend on
the metadata of the picked file, but for the two named exceptions (Z,
2026-12-11): the colour profile, and the encoder frame of an MP3.

check.py asks a reader (exiftool) what is left in the sent file. A reader
shows only the fields it knows. This check does not read fields. For each
corpus file it makes a second file with OTHER metadata, with tools we did
not write, cleans both with the Rust code that the browser runs, and
compares the two results byte for byte:

  - Pictures, animations, movies: exiftool writes other words to the
    maker, model, place, time, artist, comment and description fields
    (EXIF, XMP, and the format's own fields). The two cleaned files must be
    the same bytes. If one byte of metadata came through, they differ.
  - The colour profile (exception 1): exiftool reads the profile from the
    picked file and from the cleaned file: the same bytes.
  - MP3: ffmpeg copies the sound frames to a file with other tags (before
    and after the sound) and WITHOUT the encoder frame. The cleaned original must be one frame
    longer at its start, that frame must be an encoder frame ("Info" or
    "Xing"), and all bytes after it must be the same (exception 2: that
    one frame, and nothing more).

Open, and measured here: a HEIC is cleaned by zeros in the place of its
metadata, so the number of zeros tells how long the metadata was. Such a
file is "open", not "pass": with the runs of zeros taken out, the two
results must have the same length and differ only before the picture
data (the table of the places of the parts), with none of the other
words in them, and the numbers are printed. When the cleaner
no longer leaves the zeros, this script fails until the kind of file is
taken off the OPEN list.

A file that exiftool cannot write (a WebP with bytes after its end, a
movie in pieces) is "skip", with the reason.

Usage: blind.py <corpus dir> <remove_metadata binary>   (exit 1 on FAIL)
"""
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

OTHER = [
    "-Artist=ZZTOP", "-Comment=OTHERWORDS", "-UserComment=OTHERWORDS",
    "-GPSLatitude=1.5", "-GPSLatitudeRef=N", "-GPSLongitude=2.5", "-GPSLongitudeRef=E",
    "-Make=Othermake", "-Model=Other9", "-Software=Othersoft",
    "-DateTimeOriginal=2001:01:01 01:01:01",
    "-XMP-dc:Creator=ZZTOP", "-XMP-dc:Description=OTHERWORDS",
]
WRITTEN_BY_EXIFTOOL = ("*.jpg", "*.png", "*.webp", "*.gif", "*.heic", "*.mp4", "*.mov")
# The kinds of file whose cleaned form still has zeros in the place of the
# metadata (every HEIF file: the corpus one and the real phone photos).
OPEN = {".heic", ".heif", ".avif"}
ZEROS = re.compile(rb"\x00{64,}")
OTHER_WORDS = (b"ZZTOP", b"OTHERWORDS", b"Othermake", b"Other9", b"Othersoft")
ENCODER_FRAME = (b"Info", b"Xing")


def run(*command):
    return subprocess.run(command, capture_output=True)


def clean(binary, out, files):
    """Cleans the files into `out`; gives {name: bytes} of what was written."""
    out.mkdir()
    run(str(binary), str(out), *map(str, files))
    return {p.name: p.read_bytes() for p in out.iterdir()}


def data_start(heif):
    """Where the data of the first `mdat` box starts (the file's length if none)."""
    at = 0
    while at + 8 <= len(heif):
        size, kind = struct.unpack(">I4s", heif[at:at + 8])
        head = 8
        if size == 1 and at + 16 <= len(heif):
            size, head = struct.unpack(">Q", heif[at + 8:at + 16])[0], 16
        if kind == b"mdat":
            return at + head
        if size < head:
            break
        at += size
    return len(heif)


def profile(path):
    return run("exiftool", "-b", "-icc_profile", str(path)).stdout


def main():
    corpus, binary = Path(sys.argv[1]), Path(sys.argv[2])
    work = Path(tempfile.mkdtemp(prefix="blind-"))
    failed = 0

    def say(result, name, text):
        nonlocal failed
        failed += result == "FAIL"
        print(f"{result} blind {name}: {text}")

    picked = sorted(p for pattern in WRITTEN_BY_EXIFTOOL for p in corpus.glob(pattern))
    sounds = sorted(corpus.glob("*.mp3"))
    others = work / "others"
    others.mkdir()
    variants = []
    for path in picked:
        other = others / path.name
        done = run("exiftool", "-q", "-m", "-o", str(other), *OTHER, str(path))
        if not other.exists():
            say("skip", path.name, f"exiftool cannot write it ({done.stderr.decode().strip().split(' - ')[0]})")
        elif other.read_bytes() == path.read_bytes():
            say("FAIL", path.name, "exiftool changed nothing: the comparison would prove nothing")
        else:
            variants.append(other)
    first = clean(binary, work / "first", picked + sounds)
    second = clean(binary, work / "second", variants)
    for other in variants:
        name = other.name
        a, b = first.get(name), second.get(name)
        if a is None or b is None:
            say("FAIL", name, "the cleaner refused " + ("the picked file" if a is None else "the file with other metadata"))
        elif other.suffix.lower() in OPEN:
            if a == b:
                say("FAIL", name, "now the same bytes: take its kind off the OPEN list in blind.py")
            else:
                # Without the zeros: the same length, and the only bytes
                # that differ are before the picture data (the table of
                # where each part is, and the size of the data box).
                x, y = ZEROS.sub(b"", a), ZEROS.sub(b"", b)
                moved = [i for i, (j, k) in enumerate(zip(x, y)) if j != k] if len(x) == len(y) else None
                holes = sum(m.end() - m.start() for m in ZEROS.finditer(a))
                words = [w for w in OTHER_WORDS if w in b]
                if moved is None or moved[-1:] >= [data_start(a)] or words:
                    say("FAIL", name, f"the cleaned files differ in more than their zeros and the places of their parts{' (words: ' + str(words) + ')' if words else ''}")
                else:
                    say("open", name, f"zeros stay in the place of the metadata: {holes} of {len(a)} bytes; with the other metadata the file is {len(b) - len(a):+d} bytes and {len(moved)} bytes of the table of places differ, nothing more")
        elif a != b:
            say("FAIL", name, f"the cleaned files differ ({len(a)} and {len(b)} bytes): metadata came through")
        else:
            kept = profile(corpus / name)
            (work / name).write_bytes(a)
            if kept and profile(work / name) != kept:
                say("FAIL", name, "the colour profile is not the same bytes")
            else:
                say("pass", name, f"same {len(a)} bytes with other metadata" + (f"; colour profile kept, {len(kept)} bytes" if kept else ""))
    for path in sounds:
        name = path.name
        other = others / name
        done = run(
            "ffmpeg", "-v", "error", "-y", "-i", str(path), "-map", "0:a", "-c", "copy",
            "-map_metadata", "-1", "-write_xing", "0", "-id3v2_version", "3", "-write_id3v1", "1",
            "-metadata", "artist=ZZTOP", "-metadata", "comment=OTHERWORDS", str(other),
        )
        if done.returncode != 0:
            say("FAIL", name, "ffmpeg could not copy it")
            continue
        a = first.get(name)
        b = clean(binary, work / f"second-{name}", [other]).get(name)
        if a is None or b is None:
            say("FAIL", name, "the cleaner refused " + ("the picked file" if a is None else "ffmpeg's copy"))
            continue
        frame = a[: len(a) - len(b)]
        if not a.endswith(b) or a == b:
            say("FAIL", name, "the cleaned files differ in more than one frame at the start")
        elif not (frame[:1] == b"\xff" and any(word in frame for word in ENCODER_FRAME)):
            say("FAIL", name, f"the {len(frame)} bytes at the start are not an encoder frame")
        elif b"ZZTOP" in b or b"OTHERWORDS" in b:
            say("FAIL", name, "a tag came through")
        else:
            say("pass", name, f"same sound bytes ({len(b)}); the encoder frame ({len(frame)} bytes) is the one difference")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
