#!/usr/bin/env python3
"""Scores display copies (photo loop round 3): SSIM on luminance.

  own   SSIM at the copy's own size, against a lossless PNG of the same size
        made by the same browser drawing (so only the encoder's loss counts).
  seen  SSIM as a person sees it in the chat: the copy and the original both
        scaled to 960 pixels long (a 20rem bubble at 3x), so a smaller copy
        is judged by what it loses on screen.

SSIM: Wang et al. 2004, Gaussian window 11 x 11, sigma 1.5, on Y (BT.601).

Usage: score.py rows.json ORIGINALS_DIR   (adds "own" and "seen" to each row,
       then prints the mean size and scores per setting)
"""
import json
import sys
from collections import defaultdict

import numpy as np
from PIL import Image

_x = np.arange(-5, 6)
_k = np.exp(-(_x**2) / (2 * 1.5**2))
_k /= _k.sum()


def _blur(a):
    a = np.apply_along_axis(lambda r: np.convolve(r, _k, "valid"), 1, a)
    return np.apply_along_axis(lambda c: np.convolve(c, _k, "valid"), 0, a)


def ssim(a, b):
    c1, c2 = (0.01 * 255) ** 2, (0.03 * 255) ** 2
    ma, mb = _blur(a), _blur(b)
    va, vb, cab = _blur(a * a) - ma * ma, _blur(b * b) - mb * mb, _blur(a * b) - ma * mb
    return float(((2 * ma * mb + c1) * (2 * cab + c2) / ((ma * ma + mb * mb + c1) * (va + vb + c2))).mean())


def luma(path, size=None, side=None):
    im = Image.open(path).convert("RGB")
    if side is not None:
        s = side / max(im.size)
        size = size or (round(im.width * s), round(im.height * s))
    if size is not None:
        im = im.resize(size, Image.LANCZOS)
    a = np.asarray(im, dtype=np.float64)
    return 0.299 * a[..., 0] + 0.587 * a[..., 1] + 0.114 * a[..., 2]


def main(rows_path, originals):
    rows = json.load(open(rows_path))
    refs, seen_refs = {}, {}
    for r in rows:
        if r["asked"] == "image/png":
            refs[(r["name"], r["side"])] = luma(r["file"])
    for r in rows:
        if r["asked"] == "image/png" or r["got"] != r["asked"]:
            continue
        ref = refs.get((r["name"], r["side"]))
        if ref is not None:
            r["own"] = round(ssim(ref, luma(r["file"])), 4)
        if r["name"] not in seen_refs:
            seen_refs[r["name"]] = luma(f"{originals}/{r['name']}.jpg", side=960)
        sref = seen_refs[r["name"]]
        r["seen"] = round(ssim(sref, luma(r["file"], size=(sref.shape[1], sref.shape[0]))), 4)
    json.dump(rows, open(rows_path, "w"), indent=1)
    groups = defaultdict(list)
    for r in rows:
        if "seen" in r:
            groups[(r["side"], r.get("label", r["asked"]), r["q"])].append(r)
    for key, rs in sorted(groups.items(), key=lambda kv: (kv[0][0], sum(r["size"] for r in kv[1]))):
        mean = lambda f: sum(r.get(f) or 0 for r in rs) / len(rs)
        print(f"{key[0]:>5} {key[1]:<18} q{key[2]:<5} {mean('size') / 1000:7.0f} kB  "
              f"seen {mean('seen'):.4f} (min {min(r['seen'] for r in rs):.4f})  "
              f"own {mean('own'):.4f}  max {max(r['ms'] for r in rs)} ms")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
