#!/usr/bin/env bash
# Makes the photo corpus of the media checks (media spec, rule R1 and R2):
# each file has metadata planted in it, the kinds that phones and cameras
# write: place (EXIF GPS and XMP GPS), camera, serial number, time, names
# (XMP creator, IPTC by-line), a comment, a picture after the end (a second
# picture or a motion clip, as phones add) and orientation.
#
# Needs: ImageMagick (convert), exiftool, heif-enc (libheif with x265),
# python3 with Pillow. The files are committed; run this only to change
# them. Usage: verification/media/corpus/make.sh
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

tags=(-Make=Apple -Model="iPhone 15 Pro" -Software=17.1
  -DateTimeOriginal="2026:11:20 08:30:00" -SerialNumber=SN-PLANTED-123
  -LensModel="PLANTED lens" -GPSLatitude=35.6586 -GPSLatitudeRef=N
  -GPSLongitude=139.7454 -GPSLongitudeRef=E -GPSAltitude=40
  -XMP:Creator="PLANTED Creator" -XMP:GPSLatitude=35.6586
  -XMP:GPSLongitude=139.7454 -IPTC:By-line="PLANTED Byline" -IPTC:City=Tokyo
  -Comment="PLANTED comment")

convert -size 640x480 -seed 7 plasma:fractal -blur 0x1 "$work/base.png"
convert -size 300x200 -seed 9 plasma:fractal "$work/small.png"

# 1. A phone JPEG: baseline, rotated (orientation 6), with a second
#    picture after the end (as a gain map or a "MotionPhoto" clip).
convert "$work/base.png" -quality 90 jpeg-phone.jpg
convert "$work/small.png" -resize 160x -quality 70 "$work/thumb.jpg"
exiftool -q -overwrite_original "${tags[@]}" -Orientation#=6 \
  "-ThumbnailImage<=$work/thumb.jpg" jpeg-phone.jpg
convert "$work/small.png" -quality 70 "$work/second.jpg"
exiftool -q -overwrite_original -GPSLatitude=35.6586 -GPSLatitudeRef=N \
  -GPSLongitude=139.7454 -GPSLongitudeRef=E "$work/second.jpg"
cat "$work/second.jpg" >>jpeg-phone.jpg
printf 'MotionPhoto_Data PLANTED +35.6586+139.7454/' >>jpeg-phone.jpg

# 2. A progressive JPEG with an sRGB colour profile (kept) and restart
#    markers.
python3 - "$work/base.png" jpeg-progressive.jpg <<'PY'
import sys
from PIL import Image, ImageCms
icc = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
Image.open(sys.argv[1]).convert("RGB").save(
    sys.argv[2], quality=85, progressive=True, icc_profile=icc,
    subsampling="4:2:0")
PY
exiftool -q -overwrite_original "${tags[@]}" jpeg-progressive.jpg

# 3. A CMYK JPEG with the Adobe colour flag (kept).
convert "$work/base.png" -colorspace CMYK -quality 85 jpeg-cmyk.jpg
exiftool -q -overwrite_original "${tags[@]}" jpeg-cmyk.jpg

# 4. A HEIC like an iPhone's: EXIF and XMP items.
heif-enc -q 60 jpeg-progressive.jpg -o photo-phone.heic >/dev/null
exiftool -q -overwrite_original -XMP:Creator="PLANTED Creator" \
  -XMP:GPSLatitude=35.6586 -XMP:GPSLongitude=139.7454 photo-phone.heic || true

# 5. A PNG screenshot: text chunks, EXIF (eXIf) with the place, XMP (iTXt),
#    a time chunk and bytes after the end.
python3 - "$work/base.png" png-screenshot.png <<'PY'
import sys
from PIL import Image, PngImagePlugin
info = PngImagePlugin.PngInfo()
info.add_text("Author", "PLANTED Author")
info.add_text("Comment", "PLANTED comment Tokyo")
Image.open(sys.argv[1]).convert("RGB").save(sys.argv[2], pnginfo=info)
PY
exiftool -q -overwrite_original "${tags[@]}" png-screenshot.png
printf 'PLANTED +35.6586+139.7454/' >>png-screenshot.png

# 6. A phone movie (video loop V1): 1 s of H.264 that a browser decodes,
#    with the place as an Android "loci" box.
ffmpeg -v error -y -f lavfi -i "testsrc2=size=320x180:rate=15:duration=1" \
  -c:v libx264 -preset veryslow -crf 35 -pix_fmt yuv420p \
  -metadata "location=+35.6586+139.7454/" movie-phone.mp4

# 7. A movie in a codec that not every receiver plays (video loop V5):
#    1 s of VP9 with AAC sound and the place. The sender makes an H.264
#    display copy of it; the original goes as it is, without metadata.
ffmpeg -v error -y -f lavfi -i "testsrc2=size=640x360:rate=30:duration=1" \
  -f lavfi -i "sine=frequency=440:duration=1" \
  -c:v libvpx-vp9 -b:v 300k -pix_fmt yuv420p -c:a aac -b:a 64k -shortest \
  -metadata "location=+35.6586+139.7454/" "$work/vp9.mp4"
# Its first sound sample is 5 times as long as the others (4 sound packets
# taken out), as in many phone movies: a copy that gives every sound sample
# that length plays 5 times too long (found on the Mac Studio, 2026-12-07).
ffmpeg -v error -y -i "$work/vp9.mp4" -c copy \
  -bsf:a "noise=drop='between(n,1,4)'" movie-vp9.mp4

# 8. A movie in fragments (video loop V7), as the sender's encoder writes
#    the display copy: the tracks, then the samples of each 0.3 s. Made
#    from the phone movie, so it has the place and the encoder's name too.
ffmpeg -v error -y -i movie-phone.mp4 -c copy \
  -movflags frag_keyframe+empty_moov+default_base_moof -frag_duration 300000 \
  movie-pieces.mp4

ls -l
