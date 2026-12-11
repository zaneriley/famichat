#!/usr/bin/env python3
"""The MP3 cleaner on sound that ffmpeg makes, for every kind of frame that
ffmpeg can write: layer III (libmp3lame) at the 9 sample rates of MPEG 1,
2 and 2.5, layer II (mp2) at the 6 sample rates of MPEG 1 and 2, each at
every bit rate of its table.

The corpus has one MP3 (MPEG 2, layer III, 32 kbit/s). The cleaner must
know the length of each frame to find the next one, from a table of 5 x 14
bit rates. A mutation run of 2026-12-11 took rows out of that table and
no check failed. Here ffmpeg is the judge: for each file, the cleaner must
not refuse it, and ffmpeg must decode the same sound from the cleaned
file as from the made file (MD5 of the samples).

ffmpeg has no layer I encoder: layer I is only in the unit test of
`frame_len` (all 756 headers).

Usage: mp3_matrix.py <remove_metadata binary>   (exit 1 on FAIL)
"""
import subprocess
import sys
import tempfile
from pathlib import Path

MPEG1 = (44100, 48000, 32000)
MPEG2 = (22050, 24000, 16000)
MPEG25 = (11025, 12000, 8000)
LOW = (8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160)
KINDS = [
    ("layer III", "libmp3lame", "mp3", MPEG1, (32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320)),
    ("layer III", "libmp3lame", "mp3", MPEG2 + MPEG25, LOW),
    # One channel: the mp2 encoder takes these rates for it.
    ("layer II", "mp2", "mp2", MPEG1, (32, 48, 56, 64, 80, 96, 112, 128, 160, 192)),
    ("layer II", "mp2", "mp2", MPEG2, LOW),
]


def sound(path):
    """The MD5 that ffmpeg gives for the decoded samples, or None."""
    done = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-f", "md5", "-"], capture_output=True)
    return done.stdout if done.returncode == 0 and done.stdout else None


def main():
    binary = sys.argv[1]
    work = Path(tempfile.mkdtemp(prefix="mp3-matrix-"))
    made, out = work / "made", work / "out"
    made.mkdir()
    out.mkdir()
    for layer, codec, muxer, rates, kbits in KINDS:
        for hertz in rates:
            for kbit in kbits:
                subprocess.run(
                    ["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=0.5",
                     "-ar", str(hertz), "-ac", "1", "-c:a", codec, "-b:a", f"{kbit}k", "-f", muxer,
                     str(made / f"{layer.replace(' ', '-')}-{hertz}-{kbit}.mp3")],
                    check=True,
                )
    files = sorted(made.iterdir())
    subprocess.run([binary, str(out), *map(str, files)], capture_output=True)
    problems = []
    for path in files:
        before = sound(path)
        cleaned = out / path.name
        if before is None:
            problems.append(f"{path.name}: ffmpeg does not decode the made file")
        elif not cleaned.exists():
            problems.append(f"{path.name}: the cleaner refused it")
        elif sound(cleaned) != before:
            problems.append(f"{path.name}: the cleaned file does not decode to the same sound")
    for problem in problems[:10]:
        print(f"FAIL mp3 matrix {problem}")
    counts = {layer: sum(1 for p in files if p.name.startswith(layer.replace(" ", "-") + "-")) for layer, *_ in KINDS}
    print(f"{'FAIL' if problems else 'pass'} mp3 matrix: {len(files)} files ({counts}), {len(problems)} problems")
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    main()
