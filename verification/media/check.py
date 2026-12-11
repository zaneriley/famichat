#!/usr/bin/env python3
"""The media checks for photos, movies and sound (media spec rules R2 and
R3), on the corpus. A WebP or GIF animation is compared frame by frame,
with the time of each frame and the number of times it plays; an MP3 by
the samples and the packets that ffmpeg reads from it.

For each corpus file, `remove_metadata` (the same Rust code as the browser)
writes the file to send. Then:

  R2 (no metadata): exiftool, a reader we did not write, lists every field.
      Each field must be in an allowed group, no field name may say place,
      camera, time or person, and no planted value may be left. A movie
      (MP4, MOV) may keep only the fields that play it (ALLOWED_MOVIE), and
      its dates must be zero. The planted
      words must not be anywhere in the bytes either.
  R3 (picture kept): the picture decoded from the sent file is the same,
      pixel for pixel, as the picture decoded from the original, and the
      orientation is the same. For a movie: ffmpeg's MD5 of every decoded
      video frame and of every sound packet is the same, and the index
      (moov) comes before the samples. The encoder's user data inside the
      video (SEI) is planted text that R2 looks for ("x264 - core").

Controls (each must FAIL, or this check proves nothing):
  - R2 on the original corpus file (it has the planted metadata).
  - R3 against the original drawn again as a JPEG of quality 90; for a
    movie, against the sent movie with one sample byte changed.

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
    r"^(ExifTool|System|File|JFIF|Adobe|Composite|QuickTime|Meta|ICC.*|IFD0|RIFF|GIF|MPEG)$"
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
# What webp, gif and mp3 (metadata/, rounds M7, M8, M10) keep: the shape of
# the picture, how an animation plays, and how the sound is coded.
ALLOWED_BY_GROUP = {
    "RIFF": {
        "WebP_Flags", "ImageWidth", "ImageHeight", "VP8Version",
        "HorizontalScale", "VerticalScale", "BackgroundColor",
        "AnimationLoopCount", "Duration", "FrameCount", "AlphaPreprocessing",
        "AlphaFiltering", "AlphaCompression",
        # Newer exiftool versions name this bit of the lossless header.
        "AlphaIsUsed",
    },
    "GIF": {
        "GIFVersion", "ImageWidth", "ImageHeight", "HasColorMap",
        "ColorResolutionDepth", "BitsPerPixel", "BackgroundColor",
        "PixelAspectRatio", "AnimationIterations", "FrameCount", "Duration",
        "TransparentColor",
    },
    "MPEG": {
        "MPEGAudioVersion", "AudioLayer", "AudioBitrate", "SampleRate",
        "ChannelMode", "MSStereo", "IntensityStereo", "ModeExtension",
        "CopyrightFlag", "OriginalMedia", "Emphasis", "VBRFrames", "VBRBytes",
        "VBRScale", "Encoder", "LameVBRQuality", "LameQuality", "LameMethod",
        "LameLowPassFilter", "LameBitrate", "LameStereoMode",
    },
}
SOUNDS = {"MP3"}
# A movie (video loop V2, movie.rs) keeps only the fields that play it: the
# movie and track headers (with zero times), the sample entries' shape and
# colours, and the handler types. Nothing else in QuickTime or a track.
MOVIE_TYPES = {"MP4", "MOV", "M4V", "3GP", "M4A"}
ALLOWED_MOVIE = {
    # movie header and file type
    "MajorBrand", "MinorVersion", "CompatibleBrands", "MovieHeaderVersion",
    "TimeScale", "Duration", "PreferredRate", "PreferredVolume",
    "PreviewTime", "PreviewDuration", "PosterTime", "SelectionTime",
    "SelectionDuration", "CurrentTime", "NextTrackID", "MatrixStructure",
    "MediaDataSize", "MediaDataOffset",
    # the number of a fragment (a movie in pieces, video loop V7)
    "MovieFragmentSequence",
    # track and media headers
    "TrackHeaderVersion", "TrackID", "TrackDuration", "TrackLayer",
    "TrackVolume", "ImageWidth", "ImageHeight", "MediaHeaderVersion",
    "MediaTimeScale", "MediaDuration", "MediaLanguageCode", "HandlerClass",
    "HandlerType", "LayoutFlags",
    # sample entries
    "GraphicsMode", "OpColor", "Balance", "CompressorID", "SourceImageWidth",
    "SourceImageHeight", "XResolution", "YResolution", "BitDepth",
    "VideoFieldOrder", "ColorProfiles", "ColorPrimaries",
    "TransferCharacteristics", "MatrixCoefficients", "VideoFullRangeFlag",
    "PixelAspectRatio", "VideoFrameRate", "BufferSize", "MaxBitrate",
    "AverageBitrate", "AudioFormat", "AudioChannels", "AudioBitsPerSample",
    "AudioSampleRate", "PurchaseFileFormat",
    # dates: only zero passes (below)
    "CreateDate", "ModifyDate", "TrackCreateDate", "TrackModifyDate",
    "MediaCreateDate", "MediaModifyDate",
}
ALLOWED_MOVIE_COMPOSITE = {"ImageSize", "Megapixels", "AvgBitrate", "Rotation"}
ZERO_DATE = {"0000:00:00 00:00:00", "0"}
FORBIDDEN_NAME = re.compile(
    r"GPS|Location|Make|Model|Serial|DateTimeOriginal|CreateDate|Creator|"
    r"By-line|City|Comment|Lens|Software|Thumbnail|Artist|Owner|Copyright$|XMP",
    re.I,
)
PLANTED = [b"PLANTED", b"35.6586", b"139.7454", b"Tokyo", b"iPhone", b"x264 - core", b"x265 ("]  # The serial is "SN-PLANTED..."; "SN-" alone is found by chance in large pictures.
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
    found = fields(path)
    movie = found.get("File:FileType") in MOVIE_TYPES
    for key, value in found.items():
        if key == "SourceFile":
            continue
        group, _, name = key.partition(":")
        if group in ("System", "ExifTool"):
            continue
        if movie and group != "File":
            if group == "Composite":
                if name not in ALLOWED_MOVIE_COMPOSITE:
                    bad.append(f"composite {key}")
            elif not re.match(r"^(QuickTime|Track\d+)$", group) or name not in ALLOWED_MOVIE:
                bad.append(f"movie field {key}")
            elif "Date" in name and str(value) not in ZERO_DATE:
                bad.append(f"date {key}={value}")
        elif group == "PNG":
            if name not in ALLOWED_PNG:
                bad.append(f"field {key}")
        elif group in ALLOWED_BY_GROUP:
            if name not in ALLOWED_BY_GROUP[group]:
                bad.append(f"field {key}")
        elif group == "Composite" and name == "Duration" and found.get("File:FileType") in SOUNDS:
            pass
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
    """Every frame of the picture with its time, and the number of times
    an animation plays."""
    from PIL import ImageSequence

    image = _image().open(io.BytesIO(data))
    image.load()
    if getattr(image, "n_frames", 1) == 1:
        return image.mode, image.size, image.tobytes()
    frames = [
        (frame.convert("RGBA").tobytes(), frame.info.get("duration"))
        for frame in ImageSequence.Iterator(image)
    ]
    return image.size, image.info.get("loop"), frames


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


MOVIES = (".mp4", ".mov")
SOUND_FILES = (".mp3",)


def r3_sound(original, sent_path):
    """R3 for a sound file: ffmpeg decodes the same samples from both, and
    reads the same packets, byte for byte."""
    def played(path):
        return [
            subprocess.run(
                ["ffmpeg", "-v", "error", "-i", str(path), "-map", "0:a", *args, "-f", "md5", "-"],
                check=True, capture_output=True,
            ).stdout
            for args in ([], ["-c", "copy"])
        ]
    return [] if played(original) == played(sent_path) else ["sound differs"]


def packets(path):
    """What a movie plays: ffmpeg's MD5 of each decoded video frame, and of
    each sound packet as it is, with times (a reader we did not write). The
    video is compared decoded: the user data units that movie.rs takes out
    of the samples change no frame."""
    sound = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "a", "-show_entries",
         "stream=index", "-of", "csv=p=0", str(path)],
        check=True, capture_output=True,
    ).stdout.strip()
    out = []
    for args in (["-map", "0:v"], ["-map", "0:a", "-c", "copy"])[: 2 if sound else 1]:
        run = subprocess.run(
            ["ffmpeg", "-v", "error", "-i", str(path), *args, "-f", "framemd5", "-"],
            check=True, capture_output=True,
        ).stdout.decode()
        out += [line for line in run.splitlines() if not line.startswith("#")]
    return out


def top_parts(data):
    """The kinds of the top-level parts of a movie."""
    kinds, at = [], 0
    while at + 8 <= len(data):
        size = int.from_bytes(data[at:at + 4], "big")
        if size == 1:
            size = int.from_bytes(data[at + 8:at + 16], "big")
        kinds.append(data[at + 4:at + 8].decode("latin1"))
        if size < 8:
            break
        at += size
    return kinds


def r3_movie(original, sent_path):
    """R3 for a movie: every video and sound packet the same, byte for byte,
    and the index (moov) before the samples (video loop V2)."""
    bad = []
    if packets(original) != packets(sent_path):
        bad.append("packets differ")
    kinds = top_parts(Path(sent_path).read_bytes())
    # A display copy in pieces (video loop V7, movie/pieces.rs): the tracks,
    # then each fragment's index and samples, and no other part.
    rest = kinds[2:]
    in_pieces = (
        kinds[:2] == ["ftyp", "moov"] and len(rest) >= 2
        and rest == ["moof", "mdat"] * (len(rest) // 2)
    )
    if kinds != ["ftyp", "moov", "mdat"] and not in_pieces:
        bad.append("parts are not ftyp, moov, mdat (or moof and mdat pairs)")
    return bad


def main(corpus, sent, save=False, limits_path=None):
    failed = False
    limits_path = Path(limits_path or Path(__file__).with_name("sizes.json"))
    limits = json.loads(limits_path.read_text()) if limits_path.exists() else {}
    sizes = {}
    for original in sorted(Path(corpus).glob("*")):
        kept = (".jpg", ".jpeg", ".png", ".heic", ".webp", ".gif")
        if original.suffix.lower() not in kept + MOVIES + SOUND_FILES:
            continue
        sound = original.suffix.lower() in SOUND_FILES
        movie = original.suffix.lower() in MOVIES or sound
        r3_played = r3_sound if sound else r3_movie
        out = Path(sent) / original.name
        if not out.exists():
            print(f"FAIL {original.name}: refused, not sent")
            failed = True
            continue
        problems = r2(out) + (r3_played(original, out) if movie else r3(original, out.read_bytes(), out))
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
        if movie:
            # One byte of the sent movie's last sample changed: R3 must see it.
            changed = Path(sent) / f"changed-{original.name}"
            data = bytearray(out.read_bytes())
            data[-1] ^= 0xFF
            changed.write_bytes(bytes(data))
            refused = bool(r3_played(original, changed))
            changed.unlink()
            print(f"{'pass' if refused else 'FAIL'} control R3 {original.name}: "
                  f"{'changed byte refused' if refused else 'changed byte passed'}")
            failed |= not refused
            continue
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
