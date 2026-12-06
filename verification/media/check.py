#!/usr/bin/env python3
"""The media checks for photos (media spec rules R2 and R3), on the corpus.

For each corpus file, `remove_metadata` (the same Rust code as the browser)
writes the file to send. Then:

  R2 (no metadata): exiftool, a reader we did not write, lists every field.
      Each field must be in an allowed group, no field name may say place,
      camera, time or person, and no planted value may be left. The planted
      words must not be anywhere in the bytes either.
  R3 (picture kept): the picture decoded from the sent file is the same,
      pixel for pixel, as the picture decoded from the original, and the
      orientation is the same.

Controls (each must FAIL, or this check proves nothing):
  - R2 on the original corpus file (it has the planted metadata).
  - R3 against the original drawn again as a JPEG of quality 90.

Size ratchet (rule R3 smallest): sizes.json (or --limits) holds the bytes
sent for each corpus file: the packed size (`<name>.packed`, Lepton) where
the file was packed. A file that is now larger fails; a smaller one is
printed, to be saved as the new limit with --save.

Usage: check.py <corpus dir> <sent dir> [--limits FILE] [--save]   (exit 1 when a check fails)
       check.py --r2 <file>                         (R2 on one file)
"""
import io
import json
import re
import subprocess
import sys
from pathlib import Path


def _image():
    """Pillow, with HEIF: only the R3 check needs it (--r2 needs exiftool)."""
    from PIL import Image
    import pillow_heif

    pillow_heif.register_heif_opener()
    return Image

ALLOWED_GROUPS = re.compile(
    r"^(ExifTool|System|File|JFIF|Adobe|Composite|QuickTime|Meta|ICC.*|IFD0)$"
)
# Composite fields are made by exiftool from others: only these two may be
# there (a GPSPosition would mean a place is left).
ALLOWED_COMPOSITE = {"ImageSize", "Megapixels"}
ALLOWED_IFD0 = {"Orientation"}
# The PNG header and colour chunks that metadata.rs keeps: the picture's
# shape and colours, nothing about a person, a place or a camera.
ALLOWED_PNG = {
    "ImageWidth", "ImageHeight", "BitDepth", "ColorType", "Compression",
    "Filter", "Interlace", "Gamma", "SRGBRendering", "WhitePointX",
    "WhitePointY", "RedX", "RedY", "GreenX", "GreenY", "BlueX", "BlueY",
    "Palette", "Transparency", "ProfileName", "AnimationFrames",
    "AnimationPlays", "SignificantBits",
}
FORBIDDEN_NAME = re.compile(
    r"GPS|Location|Make|Model|Serial|DateTimeOriginal|CreateDate|Creator|"
    r"By-line|City|Comment|Lens|Software|Thumbnail|Artist|Owner|Copyright$|XMP",
    re.I,
)
PLANTED = [b"PLANTED", b"35.6586", b"139.7454", b"Tokyo", b"iPhone"]  # The serial is "SN-PLANTED..."; "SN-" alone is found by chance in large pictures.
PLANTED_TEXT = re.compile(r"PLANTED|35\.65|139\.74|Tokyo|iPhone|Apple$")


def fields(path):
    out = subprocess.run(
        ["exiftool", "-j", "-a", "-G1", "-s", "-n", str(path)],
        check=True,
        capture_output=True,
    ).stdout
    return json.loads(out)[0]


def r2(path):
    """The R2 failures of one file (empty when it passes)."""
    bad = []
    for key, value in fields(path).items():
        if key == "SourceFile":
            continue
        group, _, name = key.partition(":")
        if group in ("System", "ExifTool"):
            continue
        if group == "PNG":
            if name not in ALLOWED_PNG:
                bad.append(f"field {key}")
        elif not ALLOWED_GROUPS.match(group):
            bad.append(f"group {key}")
        elif group == "Composite" and name not in ALLOWED_COMPOSITE:
            bad.append(f"composite {key}")
        elif group == "IFD0" and name not in ALLOWED_IFD0:
            bad.append(f"field {key}")
        elif FORBIDDEN_NAME.search(name) and not group.startswith("ICC"):
            bad.append(f"name {key}")
        if PLANTED_TEXT.search(str(value)):
            bad.append(f"value {key}={value}")
    data = Path(path).read_bytes()
    bad += [f"bytes {p.decode()}" for p in PLANTED if p in data]
    return bad


def pixels(data):
    image = _image().open(io.BytesIO(data))
    image.load()
    return image.mode, image.size, image.tobytes()


def orientation(path):
    return fields(path).get("IFD0:Orientation", 1)


def r3(original, sent_bytes, sent_path=None):
    """The R3 failures (empty when it passes)."""
    bad = []
    if pixels(Path(original).read_bytes()) != pixels(sent_bytes):
        bad.append("pixels differ")
    if sent_path is not None and orientation(original) != orientation(sent_path):
        bad.append("orientation differs")
    return bad


def main(corpus, sent, save=False, limits_path=None):
    failed = False
    limits_path = Path(limits_path or Path(__file__).with_name("sizes.json"))
    limits = json.loads(limits_path.read_text()) if limits_path.exists() else {}
    sizes = {}
    for original in sorted(Path(corpus).glob("*")):
        if original.suffix.lower() not in (".jpg", ".jpeg", ".png", ".heic"):
            continue
        out = Path(sent) / original.name
        if not out.exists():
            print(f"FAIL {original.name}: refused, not sent")
            failed = True
            continue
        problems = r2(out) + r3(original, out.read_bytes(), out)
        print(
            f"{'FAIL' if problems else 'pass'} {original.name}: "
            f"{original.stat().st_size} -> {out.stat().st_size} bytes "
            f"{problems or ''}"
        )
        failed |= bool(problems)
        packed = out.with_name(out.name + ".packed")
        sent_size = (packed if packed.exists() else out).stat().st_size
        if packed.exists():
            print(f"     packed {original.name}: {out.stat().st_size} -> {sent_size} bytes "
                  f"({100 * (sent_size / out.stat().st_size - 1):.1f}%)")
        sizes[original.name] = sent_size
        limit = limits.get(original.name)
        if limit is not None and sizes[original.name] > limit:
            print(f"FAIL ratchet {original.name}: {sizes[original.name]} > {limit}")
            failed = True
        elif limit is not None and sizes[original.name] < limit:
            print(f"smaller {original.name}: {limit} -> {sizes[original.name]} (save with --save)")

        # Controls: each must find a problem.
        if not r2(original):
            print(f"FAIL control R2 {original.name}: original passed")
            failed = True
        else:
            print(f"pass control R2 {original.name}: original refused ({len(r2(original))} problems)")
        lossy = io.BytesIO()
        _image().open(original).convert("RGB").save(lossy, "JPEG", quality=90)
        if not r3(original, lossy.getvalue()):
            print(f"FAIL control R3 {original.name}: lossy copy passed")
            failed = True
        else:
            print(f"pass control R3 {original.name}: lossy copy refused")
    if save and not failed:
        limits_path.write_text(json.dumps(sizes, indent=2, sort_keys=True) + "\n")
    return 1 if failed else 0


if __name__ == "__main__":
    if sys.argv[1] == "--r2":
        # One file (the browser check gives the bytes a receiver opened).
        problems = r2(sys.argv[2])
        print(json.dumps(problems))
        sys.exit(1 if problems else 0)
    rest = sys.argv[3:]
    limits = rest[rest.index("--limits") + 1] if "--limits" in rest else None
    sys.exit(main(sys.argv[1], sys.argv[2], "--save" in rest, limits))
