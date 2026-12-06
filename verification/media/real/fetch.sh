#!/usr/bin/env bash
# Builds the real-photo set for the media loop (media spec, "ratchet"):
# real photographs at phone sizes (7 to 12 megapixels), with a real camera's
# metadata block (a Nikon with GPS and maker notes) written into each.
#
# Sources (downloaded, checked by SHA-256, never committed):
#   - three HEIC photos (12, 7.4 and 12 MP) from tigranbs/test-heic-images
#   - flower.png (3.4 MP, CC BY 4.0) from libjxl/testdata
#   - DSCN0010.jpg (Nikon COOLPIX P6000, GPS, maker notes) from ianare/exif-samples
#
# Made from them, as phones make them:
#   heic-N.heic   the HEIC, with the Nikon's EXIF (GPS, serial, time) added
#   jpeg-N.jpg    the same picture as a phone JPEG (quality 92, 4:2:0), Nikon EXIF
#   flower.jpg    flower.png as a camera JPEG (quality 95), Nikon EXIF
#
# Usage: verification/media/real/fetch.sh <out dir>   (needs curl, exiftool,
# python3 with Pillow and pillow-heif)
set -euo pipefail
out="${1:?out dir}"
mkdir -p "$out/src"
fetch() { # url sha256 name
  local file="$out/src/$3"
  if [[ ! -f "$file" ]] || ! echo "$2  $file" | sha256sum -c --quiet 2>/dev/null; then
    curl -sSf --retry 3 -m 120 -o "$file" "$1"
  fi
  echo "$2  $file" | sha256sum -c --quiet
}
heic=https://raw.githubusercontent.com/tigranbs/test-heic-images/master
fetch "$heic/image1.heic" 335699d7ba7b4b4581aed0d995aefa57ef1e6771b66595719768cd313fa2430c 1.heic
fetch "$heic/image2.heic" 3ca296eaa15c4dd912a6e0dd76ce3bc9cbe80a61e570043b00ecfaba4d70d6a6 2.heic
fetch "$heic/image3.heic" 85b3098fb5b0f364958c0e18a5ec13ddde5369826db936021dfa909a3a85b46a 3.heic
fetch https://raw.githubusercontent.com/libjxl/testdata/main/jxl/flower/flower.png \
  77ea5436547c82c9be2f72308f13b64de3dc889d8c9f3708be3638e6e17cff41 flower.png
fetch https://raw.githubusercontent.com/ianare/exif-samples/master/jpg/gps/DSCN0010.jpg \
  17307b1207eb6487d7908e9d154890b46e3d2e0192369cfd3f4c33d5a5af4035 nikon.jpg

python3 - "$out" <<'PY'
import sys
from pathlib import Path
import pillow_heif
from PIL import Image
pillow_heif.register_heif_opener()
out = Path(sys.argv[1])
for n in (1, 2, 3):
    picture = Image.open(out / "src" / f"{n}.heic").convert("RGB")
    picture.save(out / f"jpeg-{n}.jpg", quality=92, subsampling="4:2:0")
    (out / f"heic-{n}.heic").write_bytes((out / "src" / f"{n}.heic").read_bytes())
Image.open(out / "src" / "flower.png").convert("RGB").save(
    out / "flower.jpg", quality=95, subsampling="4:2:0")
PY
for f in "$out"/*.jpg "$out"/*.heic; do
  exiftool -q -overwrite_original -TagsFromFile "$out/src/nikon.jpg" \
    -all:all -Orientation#=1 -ThumbnailImage= "$f"
done
