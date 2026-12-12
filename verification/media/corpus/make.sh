#!/usr/bin/env bash
# Makes the photo corpus of the media checks (media spec, rule R1 and R2):
# each file has metadata planted in it, the kinds that phones and cameras
# write: place (EXIF GPS and XMP GPS), camera, serial number, time, names
# (XMP creator, IPTC by-line), a comment, a picture after the end (a second
# picture or a motion clip, as phones add) and orientation.
#
# Needs: ImageMagick (convert), exiftool, heif-enc (libheif with x265),
# cwebp, ffmpeg with libmp3lame, python3 with Pillow. The files are committed; run this only to change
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

# 9. WebP (media round M7): a lossy photo turned on its side with a
#    second file after its end, a lossless drawing that is partly
#    transparent, and an animation with a colour profile. Each has EXIF
#    (place, camera) and XMP chunks.
convert -size 160x120 -seed 7 plasma:fractal -blur 0x1 "$work/little.png"
cwebp -quiet -q 80 "$work/base.png" -o webp-photo.webp
exiftool -q -overwrite_original "${tags[@]}" -Orientation#=6 webp-photo.webp
printf 'PLANTED +35.6586+139.7454/' >>webp-photo.webp
python3 - "$work/little.png" <<'PY'
import sys
from PIL import Image, ImageCms, ImageDraw
little = Image.open(sys.argv[1])
drawing = little.convert("RGBA")
ImageDraw.Draw(drawing).ellipse((30, 20, 110, 100), fill=(255, 0, 0, 90))
drawing.save("webp-drawing.webp", lossless=True)
icc = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()
frames = [little.convert("RGB").rotate(a) for a in (0, 90, 180, 270)]
frames[0].save("webp-moving.webp", save_all=True, append_images=frames[1:],
               duration=120, loop=3, icc_profile=icc, quality=70)
# 10. A GIF animation (round M8) that plays 3 times, with a comment.
frames[0].save("gif-moving.gif", save_all=True, append_images=frames[1:],
               duration=120, loop=3, comment=b"PLANTED comment Tokyo")
# 11. A BMP (round M9): no metadata fields; the page sends it as a PNG
#     with the same pixels.
little.convert("RGB").resize((64, 48)).save("bmp-scan.bmp")
# 12. A BMP with see-through pixels (peer review 2026-12-11, R1): 32 bits
#     for each pixel, every alpha from 3 to 255, and planted words after
#     the pixels (a BMP reader stops before them). The page sends a PNG
#     with the same pixels, alpha apart, and without the words.
import struct
W = H = 64
px = [(x * 4 % 256, y * 4 % 256, (x * y) % 256, (x * 4 + 3) % 256)
      for y in range(H) for x in range(W)]
info = struct.pack("<IiiHHIIiiII", 108, W, H, 1, 32, 3, W * H * 4, 2835, 2835, 0, 0)
info += struct.pack("<IIII", 0x00FF0000, 0x0000FF00, 0x000000FF, 0xFF000000)
info += struct.pack("<I", 0x73524742) + bytes(48)
rows = b"".join(struct.pack("<BBBB", b, g, r, a)
                for yy in range(H) for (r, g, b, a) in px[(H - 1 - yy) * W:(H - yy) * W])
open("bmp-alpha.bmp", "wb").write(
    struct.pack("<2sIHHI", b"BM", 14 + len(info) + len(rows), 0, 0, 14 + len(info)) + info + rows
    + b"PLANTED Tokyo 35.6586 139.7454 iPhone")
# 13. An ICO with the same see-through pixels (loop round of 2026-12-11:
#     the rule for the BMP above did not cover it).
see_through = Image.new("RGBA", (W, H))
see_through.putdata(px)
see_through.save("ico-alpha.ico", sizes=[(W, H)], bitmap_format="bmp")
PY
exiftool -q -overwrite_original "${tags[@]}" webp-drawing.webp
exiftool -q -overwrite_original "${tags[@]}" webp-moving.webp
# The GIF also gets an XMP block and bytes after its end.
exiftool -q -overwrite_original -XMP:Creator="PLANTED Creator" \
  -XMP:GPSLatitude=35.6586 -XMP:GPSLongitude=139.7454 gif-moving.gif
printf 'PLANTED +35.6586+139.7454/' >>gif-moving.gif

# 12. An MP3 voice note (round M10): 1 s, with an ID3v2 tag (title,
#     artist, a comment with the place, a cover picture), then after the
#     sound an APE tag and an ID3v1 tag.
ffmpeg -v error -y -f lavfi -i "sine=frequency=440:duration=1" \
  -i "$work/thumb.jpg" -map 0:a -map 1:v -c:a libmp3lame -b:a 32k -ar 22050 \
  -c:v copy -disposition:v attached_pic -id3v2_version 3 -write_id3v1 1 \
  -metadata title="PLANTED title" -metadata artist="PLANTED Artist" \
  -metadata comment="PLANTED +35.6586+139.7454/" "$work/voice.mp3"
python3 - "$work/voice.mp3" mp3-voice.mp3 <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
value = b"PLANTED Artist"
items = struct.pack("<II", len(value), 0) + b"Artist\0" + value
def block(flags):
    return b"APETAGEX" + struct.pack("<IIII", 2000, len(items) + 32, 1, flags) + bytes(8)
ape = block(0xA0000000) + items + block(0x80000000)
# The APE tag goes between the sound and the ID3v1 tag.
assert data[-128:-125] == b"TAG"
open(sys.argv[2], "wb").write(data[:-128] + ape + data[-128:])
PY

# 13. PDFs (round M13): a report with every kind of metadata and an old
#     version, the same in the compact form, two locked ones and one with
#     a signature dictionary. Needs pikepdf.
python3 make_pdf.py . .

ls -l
