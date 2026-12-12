//! Remove the metadata of a photo before it is sealed (ATT-07, media spec
//! rule R2), and keep its picture exactly as it is (rule R3).
//!
//! Metadata is every part of a file that is not the picture: the place, the
//! time, the camera and its serial number, names, comments, small copies of
//! the picture made by the camera, and anything added after the end of the
//! picture (a second picture, a motion clip).
//!
//! - `jpeg` makes a new file from the parts that a decoder needs to draw
//!   the picture: the frame, tables and scans, byte for byte. It keeps the
//!   colour profile (ICC), the Adobe colour flag and a JFIF header without
//!   its small picture. It writes the orientation again as the only field
//!   of a new EXIF block, so the photo stays the right way up. Anything it
//!   does not know, it refuses: an unknown part could hold the place.
//! - `heif` (HEIC, AVIF and other HEIF files) fills with zeros the data of
//!   each EXIF, XMP and other metadata item, in place: the file keeps its
//!   length, so no offset in it changes. Then no EXIF or XMP header may be
//!   left anywhere in the file; if one is, it refuses.
//! - `png` makes a new file from the chunks that draw the picture (header,
//!   palette, transparency, data, colour and animation chunks), byte for
//!   byte. It drops every other ancillary chunk (text, EXIF, time) and
//!   anything after the end chunk. An unknown critical chunk is refused.
//! - `webp`, `gif` and `mp3` (in `metadata/`) make a new file from the
//!   chunks, blocks or frames that draw the picture or play the sound,
//!   byte for byte, and drop the rest. `webp_clean`, `gif_clean` and
//!   `mp3_clean` are the checks on what they give.
//! - `jpeg_clean` is the check that tests and proofs use on the output of
//!   `jpeg`. It is written apart from `jpeg`, on the rule only.
//!
//! A refusal means the file is not sent as a photo: the page tells the
//! person why. It never means "send it as it is".
//!
//! Like `blob` and `content`, this module is pure
//! (scripts/lint/rust-decide-purity.sh).

#![deny(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic
)]

mod gif;
mod mp3;
mod webp;

pub use gif::{gif, gif_clean};
pub use mp3::{mp3, mp3_clean};
pub use webp::{webp, webp_clean};

/// Why the metadata of a file was not removed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The file does not start the way the format says.
    NotThisFormat,
    /// The file ends inside a part, or a length points past the end.
    Cut,
    /// A part that this module does not know. It could hold metadata.
    Unknown,
    /// No frame or no scan before the end of the picture.
    NoPicture,
    /// Metadata that this module cannot remove (for example, an item made
    /// from other items, or data in another file).
    CannotRemove,
}

/// The EXIF header of a JPEG APP1 block.
const EXIF: &[u8] = b"Exif\0\0";
/// The colour profile header of a JPEG APP2 block.
const ICC: &[u8] = b"ICC_PROFILE\0";
/// The colour flag header of a JPEG APP14 block.
const ADOBE: &[u8] = b"Adobe";
/// The JFIF header of a JPEG APP0 block.
const JFIF: &[u8] = b"JFIF\0";

/// The new APP1 block for an orientation from 2 to 8: an EXIF block whose
/// only field is the orientation. The last-but-four byte is the value.
const ORIENTATION_BLOCK: [u8; 36] = [
    0xFF, 0xE1, 0x00, 0x22, // APP1, length 34
    b'E', b'x', b'i', b'f', 0, 0, // EXIF header
    b'M', b'M', 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08, // TIFF, big endian, IFD0 at 8
    0x00, 0x01, // one field
    0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, // Orientation, SHORT, 1 value
    0x00, 0x01, 0x00, 0x00, // the value (byte 29), set below
    0x00, 0x00, 0x00, 0x00, // no next IFD
];
/// Where the orientation value is in `ORIENTATION_BLOCK`.
const ORIENTATION_AT: usize = 29;

/// The JFIF block that `jpeg` writes: version, units and density of the
/// original, and no small picture.
const JFIF_LEN: u16 = 16;

/// The longest head that `jpeg` writes: the start (2), the JFIF block
/// (2 + 16) and the orientation block (36). A test makes the sum.
const HEAD_ROOM: usize = 56;

fn be16(bytes: &[u8], at: usize) -> Option<u16> {
    let pair = bytes.get(at..at.checked_add(2)?)?;
    Some(u16::from_be_bytes([*pair.first()?, *pair.get(1)?]))
}

fn starts(bytes: &[u8], prefix: &[u8]) -> bool {
    bytes.get(..prefix.len()) == Some(prefix)
}

/// True for the start-of-frame markers (SOF0 to SOF15, not DHT, JPG, DAC).
fn is_frame(marker: u8) -> bool {
    (0xC0..=0xCF).contains(&marker) && !matches!(marker, 0xC4 | 0xC8 | 0xCC)
}

/// True for the parts that a decoder needs and that hold no metadata:
/// frames, Huffman and arithmetic tables (DHT, DAC), quantization tables
/// (DQT), number of lines (DNL) and restart interval (DRI).
fn is_table_or_frame(marker: u8) -> bool {
    (0xC0..=0xCF).contains(&marker) && marker != 0xC8 || matches!(marker, 0xDB..=0xDD)
}

/// The JPEG file without its metadata (see the module documentation).
pub fn jpeg(input: &[u8]) -> Result<Vec<u8>, Refusal> {
    if !starts(input, &[0xFF, 0xD8]) {
        return Err(Refusal::NotThisFormat);
    }
    // One buffer for the result: room for the longest head (start, JFIF
    // block, orientation block), then the kept parts. The head is known
    // only at the end (its fields can come after other parts), so it is
    // written then, and the room it did not use is cut off.
    let room = HEAD_ROOM;
    let mut body: Vec<u8> = Vec::with_capacity(input.len().saturating_add(room));
    body.resize(room, 0);
    let mut jfif: Option<&[u8]> = None;
    let mut orientation: Option<u8> = None;
    let mut frame = false;
    let mut scan = false;
    let mut at: usize = 2;
    loop {
        let byte = *input.get(at).ok_or(Refusal::Cut)?;
        if byte != 0xFF {
            return Err(Refusal::Unknown);
        }
        let next = at.checked_add(1).ok_or(Refusal::Cut)?;
        let marker = *input.get(next).ok_or(Refusal::Cut)?;
        match marker {
            // A fill byte before a marker.
            0xFF => {
                at = next;
                continue;
            }
            0xD9 => {
                if !(frame && scan) {
                    return Err(Refusal::NoPicture);
                }
                body.extend_from_slice(&[0xFF, 0xD9]);
                // Anything after the end of the picture is dropped.
                break;
            }
            // A second start, a restart or TEM outside a scan, a stray 0x00.
            0x00 | 0x01 | 0xD0..=0xD8 => return Err(Refusal::Unknown),
            _ => {}
        }
        let length_at = at.checked_add(2).ok_or(Refusal::Cut)?;
        let length = usize::from(be16(input, length_at).ok_or(Refusal::Cut)?);
        if length < 2 {
            return Err(Refusal::Cut);
        }
        let end = length_at.checked_add(length).ok_or(Refusal::Cut)?;
        let part = input.get(at..end).ok_or(Refusal::Cut)?;
        let payload = input
            .get(length_at.checked_add(2).ok_or(Refusal::Cut)?..end)
            .ok_or(Refusal::Cut)?;
        match marker {
            0xE0 => {
                if jfif.is_none() && starts(payload, JFIF) {
                    // Version (2), units (1), density (2 + 2).
                    jfif = Some(payload.get(5..12).ok_or(Refusal::Cut)?);
                }
            }
            0xE1 => {
                if orientation.is_none() && starts(payload, EXIF) {
                    orientation = Some(exif_orientation(payload.get(EXIF.len()..).unwrap_or(&[])));
                }
            }
            0xE2 if starts(payload, ICC) => body.extend_from_slice(part),
            0xEE if starts(payload, ADOBE) => body.extend_from_slice(part),
            // Every other APP block and every comment is metadata.
            0xE2..=0xEF | 0xFE => {}
            0xDA => {
                if !frame {
                    return Err(Refusal::NoPicture);
                }
                body.extend_from_slice(part);
                // The coded data runs to the next marker that is not a
                // stuffed 0xFF00 or a restart marker.
                let data_end = scan_end(input, end)?;
                body.extend_from_slice(input.get(end..data_end).ok_or(Refusal::Cut)?);
                scan = true;
                at = data_end;
                continue;
            }
            m if is_table_or_frame(m) => {
                if is_frame(m) {
                    frame = true;
                }
                body.extend_from_slice(part);
            }
            _ => return Err(Refusal::Unknown),
        }
        at = end;
    }

    let mut head = Vec::with_capacity(room);
    head.extend_from_slice(&[0xFF, 0xD8]);
    if let Some(fields) = jfif {
        head.extend_from_slice(&[0xFF, 0xE0]);
        head.extend_from_slice(&JFIF_LEN.to_be_bytes());
        head.extend_from_slice(JFIF);
        head.extend_from_slice(fields);
        head.extend_from_slice(&[0, 0]);
    }
    if let Some(value @ 2..=8) = orientation {
        let mut block = ORIENTATION_BLOCK;
        if let Some(slot) = block.get_mut(ORIENTATION_AT) {
            *slot = value;
        }
        head.extend_from_slice(&block);
    }
    // The head goes just before the kept parts; the bytes before it go.
    let from = room.checked_sub(head.len()).ok_or(Refusal::Cut)?;
    body.get_mut(from..room)
        .ok_or(Refusal::Cut)?
        .copy_from_slice(&head);
    body.drain(..from);
    Ok(body)
}

/// Where the coded data of a scan that starts at `start` ends: the place of
/// the next marker.
fn scan_end(input: &[u8], start: usize) -> Result<usize, Refusal> {
    let mut at = start;
    loop {
        let byte = *input.get(at).ok_or(Refusal::Cut)?;
        let next = at.checked_add(1).ok_or(Refusal::Cut)?;
        if byte == 0xFF {
            let marker = *input.get(next).ok_or(Refusal::Cut)?;
            if marker != 0x00 && !(0xD0..=0xD7).contains(&marker) {
                return Ok(at);
            }
            at = next.checked_add(1).ok_or(Refusal::Cut)?;
        } else {
            at = next;
        }
    }
}

/// The orientation field (1 to 8) of an EXIF block, or 1 when it has none
/// or it cannot be read. `tiff` starts at the TIFF header.
fn exif_orientation(tiff: &[u8]) -> u8 {
    let big = match tiff.get(..4) {
        Some([b'M', b'M', 0x00, 0x2A]) => true,
        Some([b'I', b'I', 0x2A, 0x00]) => false,
        _ => return 1,
    };
    let u16_at = |at: usize| -> Option<u16> {
        let pair = tiff.get(at..at.checked_add(2)?)?;
        let pair = [*pair.first()?, *pair.get(1)?];
        Some(if big {
            u16::from_be_bytes(pair)
        } else {
            u16::from_le_bytes(pair)
        })
    };
    let u32_at = |at: usize| -> Option<u32> {
        let four: [u8; 4] = tiff.get(at..at.checked_add(4)?)?.try_into().ok()?;
        Some(if big {
            u32::from_be_bytes(four)
        } else {
            u32::from_le_bytes(four)
        })
    };
    let find = || -> Option<u8> {
        let ifd = usize::try_from(u32_at(4)?).ok()?;
        let count = usize::from(u16_at(ifd)?);
        for i in 0..count {
            let entry = ifd.checked_add(2)?.checked_add(i.checked_mul(12)?)?;
            if u16_at(entry)? == 0x0112 && u16_at(entry.checked_add(2)?)? == 3 {
                let value = u16_at(entry.checked_add(8)?)?;
                return u8::try_from(value).ok().filter(|v| (1..=8).contains(v));
            }
        }
        None
    };
    find().unwrap_or(1)
}

/// True when `out` has only what `jpeg` may keep: SOI; an optional JFIF
/// block of 16 bytes with no small picture; an optional orientation block
/// that is `ORIENTATION_BLOCK` with a value from 2 to 8; colour profile and
/// Adobe blocks; frames, tables and scans; EOI; and nothing after EOI.
pub fn jpeg_clean(out: &[u8]) -> bool {
    clean_parts(out).is_some()
}

fn clean_parts(out: &[u8]) -> Option<()> {
    if !starts(out, &[0xFF, 0xD8]) {
        return None;
    }
    let mut at: usize = 2;
    let mut index: usize = 0;
    loop {
        if *out.get(at)? != 0xFF {
            return None;
        }
        let marker = *out.get(at.checked_add(1)?)?;
        if marker == 0xD9 {
            return (at.checked_add(2)? == out.len()).then_some(());
        }
        let length = usize::from(be16(out, at.checked_add(2)?)?);
        let end = at.checked_add(2)?.checked_add(length)?;
        let part = out.get(at..end)?;
        let payload = part.get(4..)?;
        let ok = match marker {
            0xE0 => {
                index == 0
                    && length == usize::from(JFIF_LEN)
                    && starts(payload, JFIF)
                    && payload.get(12..14) == Some(&[0, 0])
            }
            0xE1 => {
                part.len() == ORIENTATION_BLOCK.len()
                    && part.get(..ORIENTATION_AT) == ORIENTATION_BLOCK.get(..ORIENTATION_AT)
                    && part.get(ORIENTATION_AT.checked_add(1)?..)
                        == ORIENTATION_BLOCK.get(ORIENTATION_AT.checked_add(1)?..)
                    && matches!(part.get(ORIENTATION_AT), Some(2..=8))
            }
            0xE2 => starts(payload, ICC),
            0xEE => starts(payload, ADOBE),
            0xDA => true,
            m => is_table_or_frame(m),
        };
        if !ok {
            return None;
        }
        at = if marker == 0xDA {
            scan_end(out, end).ok()?
        } else {
            end
        };
        index = index.checked_add(1)?;
    }
}

// -- HEIF --------------------------------------------------------------------

/// One box: where its content starts and ends, and its type.
#[derive(Clone, Copy)]
struct Box4 {
    kind: [u8; 4],
    start: usize,
    end: usize,
}

/// The boxes from `start` to `end` of `bytes`, or `Cut` when they do not
/// fill it exactly.
fn boxes(bytes: &[u8], start: usize, end: usize) -> Result<Vec<Box4>, Refusal> {
    let mut found = Vec::new();
    let mut at = start;
    while at < end {
        let size32 = u32_be(bytes, at).ok_or(Refusal::Cut)?;
        let kind_at = at.checked_add(4).ok_or(Refusal::Cut)?;
        let kind: [u8; 4] = bytes
            .get(kind_at..kind_at.checked_add(4).ok_or(Refusal::Cut)?)
            .and_then(|k| k.try_into().ok())
            .ok_or(Refusal::Cut)?;
        let (size, header) = match size32 {
            0 => (end.checked_sub(at).ok_or(Refusal::Cut)?, 8_usize),
            1 => {
                let large =
                    u64_be(bytes, at.checked_add(8).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)?;
                (usize::try_from(large).map_err(|_| Refusal::Cut)?, 16)
            }
            n => (usize::try_from(n).map_err(|_| Refusal::Cut)?, 8),
        };
        let box_end = at.checked_add(size).ok_or(Refusal::Cut)?;
        if size < header || box_end > end {
            return Err(Refusal::Cut);
        }
        found.push(Box4 {
            kind,
            start: at.checked_add(header).ok_or(Refusal::Cut)?,
            end: box_end,
        });
        at = box_end;
    }
    if at == end {
        Ok(found)
    } else {
        Err(Refusal::Cut)
    }
}

fn u32_be(bytes: &[u8], at: usize) -> Option<u32> {
    let four = bytes.get(at..at.checked_add(4)?)?;
    Some(u32::from_be_bytes(four.try_into().ok()?))
}

fn u64_be(bytes: &[u8], at: usize) -> Option<u64> {
    let eight = bytes.get(at..at.checked_add(8)?)?;
    Some(u64::from_be_bytes(eight.try_into().ok()?))
}

/// A number of `size` bytes (0, 4 or 8), big endian, at `*at`; moves `*at`.
fn read_n(bytes: &[u8], at: &mut usize, size: u8) -> Option<u64> {
    let value = match size {
        0 => 0,
        2 => u64::from(be16(bytes, *at)?),
        4 => u64::from(u32_be(bytes, *at)?),
        8 => u64_be(bytes, *at)?,
        _ => return None,
    };
    *at = at.checked_add(usize::from(size))?;
    Some(value)
}

/// Item types whose data is metadata: EXIF, a typed document (XMP is
/// `application/rdf+xml`) and a URI item.
const METADATA_ITEMS: [&[u8; 4]; 3] = [b"Exif", b"mime", b"uri "];

/// Headers that must not be left anywhere in a HEIF file after `heif`.
const LEFT_OVER: [&[u8]; 4] = [
    b"Exif\0\0MM\0*",
    b"Exif\0\0II*\0",
    b"<x:xmpmeta",
    b"<rdf:RDF",
];

/// Fills with zeros the data of every metadata item of a HEIF file (HEIC,
/// AVIF), in place (see the module documentation). Gives how many items it
/// filled.
pub fn heif(bytes: &mut [u8]) -> Result<usize, Refusal> {
    let top = boxes(bytes, 0, bytes.len())?;
    if top.first().map(|b| &b.kind) != Some(b"ftyp") {
        return Err(Refusal::NotThisFormat);
    }
    let mut metas = top.iter().filter(|b| &b.kind == b"meta");
    let meta = *metas.next().ok_or(Refusal::NotThisFormat)?;
    if metas.next().is_some() {
        return Err(Refusal::Unknown);
    }
    // "meta" is a full box: version and flags first.
    let children = boxes(
        bytes,
        meta.start.checked_add(4).ok_or(Refusal::Cut)?,
        meta.end,
    )?;
    let child = |kind: &[u8; 4]| children.iter().find(|b| &b.kind == kind).copied();

    let targets = match child(b"iinf") {
        Some(iinf) => metadata_items(bytes, iinf)?,
        None => Vec::new(),
    };
    let mut ranges: Vec<(usize, usize)> = Vec::new();
    if !targets.is_empty() {
        let iloc = child(b"iloc").ok_or(Refusal::CannotRemove)?;
        let idat = child(b"idat");
        // Where the data of the other items is (the picture).
        let mut kept: Vec<(usize, usize)> = Vec::new();
        let mut placed: Vec<u32> = Vec::new();
        for (item, method, base, extents) in locations(bytes, iloc)? {
            // One place for each item (see `metadata_items`).
            if placed.contains(&item) {
                return Err(Refusal::Unknown);
            }
            placed.push(item);
            let metadata = targets.contains(&item);
            for (offset, length) in extents {
                let place = extent(bytes.len(), idat, method, base, offset, length);
                match (metadata, place) {
                    (true, Ok(range)) => ranges.push(range),
                    (true, Err(refusal)) => return Err(refusal),
                    (false, Ok(range)) => kept.push(range),
                    // Not this step's: a reader of the picture refuses it.
                    (false, Err(_)) => {}
                }
            }
        }
        // Zeros go only where item data is: inside `idat`, or inside a
        // top-level `mdat`. They never go over the file's boxes, and never
        // over bytes that another item also has. (2026-12-09: the fuzzer
        // made a metadata item that pointed at the file's first boxes; the
        // result was "clean" and was no HEIF file.)
        for (start, end) in &ranges {
            let in_idat = idat.is_some_and(|d| d.start <= *start && *end <= d.end);
            let in_mdat = top
                .iter()
                .any(|b| &b.kind == b"mdat" && b.start <= *start && *end <= b.end);
            let shared = kept.iter().any(|(s, e)| s < end && start < e);
            if !(in_idat || in_mdat) || shared {
                return Err(Refusal::CannotRemove);
            }
        }
    }
    for (start, end) in &ranges {
        bytes.get_mut(*start..*end).ok_or(Refusal::Cut)?.fill(0);
    }
    if LEFT_OVER
        .iter()
        .any(|header| bytes.windows(header.len()).any(|w| w == *header))
    {
        return Err(Refusal::CannotRemove);
    }
    Ok(targets.len())
}

/// The bytes of one extent of an item: from the start of the file
/// (construction method 0) or of `idat` (method 1).
fn extent(
    file_len: usize,
    idat: Option<Box4>,
    method: u16,
    base: u64,
    offset: u64,
    length: u64,
) -> Result<(usize, usize), Refusal> {
    if length == 0 {
        return Err(Refusal::CannotRemove);
    }
    let from = base.checked_add(offset).ok_or(Refusal::Cut)?;
    let from = usize::try_from(from).map_err(|_| Refusal::Cut)?;
    let length = usize::try_from(length).map_err(|_| Refusal::Cut)?;
    let (origin, limit) = match (method, idat) {
        (0, _) => (0, file_len),
        (1, Some(idat)) => (idat.start, idat.end),
        _ => return Err(Refusal::CannotRemove),
    };
    let start = origin.checked_add(from).ok_or(Refusal::Cut)?;
    let end = start.checked_add(length).ok_or(Refusal::Cut)?;
    if end > limit {
        return Err(Refusal::Cut);
    }
    Ok((start, end))
}

/// The ids of the metadata items in an "iinf" box.
fn metadata_items(bytes: &[u8], iinf: Box4) -> Result<Vec<u32>, Refusal> {
    let version = *bytes.get(iinf.start).ok_or(Refusal::Cut)?;
    let mut at = iinf.start.checked_add(4).ok_or(Refusal::Cut)?;
    let _count = read_n(bytes, &mut at, if version == 0 { 2 } else { 4 }).ok_or(Refusal::Cut)?;
    let mut ids = Vec::new();
    let mut seen = Vec::new();
    for infe in boxes(bytes, at, iinf.end)? {
        if &infe.kind != b"infe" {
            continue;
        }
        let version = *bytes.get(infe.start).ok_or(Refusal::Cut)?;
        let mut at = infe.start.checked_add(4).ok_or(Refusal::Cut)?;
        // Versions 0 and 1 have no item type: they could be anything.
        let id = match version {
            2 => read_n(bytes, &mut at, 2),
            3 => read_n(bytes, &mut at, 4),
            _ => return Err(Refusal::Unknown),
        }
        .ok_or(Refusal::Cut)?;
        at = at.checked_add(2).ok_or(Refusal::Cut)?; // protection index
        let kind = bytes
            .get(at..at.checked_add(4).ok_or(Refusal::Cut)?)
            .ok_or(Refusal::Cut)?;
        let id = u32::try_from(id).map_err(|_| Refusal::Cut)?;
        // One id, one item: with two, a picture could take the id of a
        // metadata item, and its bytes would be filled with zeros.
        if seen.contains(&id) {
            return Err(Refusal::Unknown);
        }
        seen.push(id);
        if METADATA_ITEMS.iter().any(|m| m.as_slice() == kind) {
            ids.push(id);
        }
    }
    Ok(ids)
}

/// One item's place: id, construction method, base offset, extents.
type Location = (u32, u16, u64, Vec<(u64, u64)>);

/// The items of an "iloc" box.
fn locations(bytes: &[u8], iloc: Box4) -> Result<Vec<Location>, Refusal> {
    let cut = Refusal::Cut;
    let version = *bytes.get(iloc.start).ok_or(cut)?;
    if version > 2 {
        return Err(Refusal::Unknown);
    }
    let sizes_at = iloc.start.checked_add(4).ok_or(cut)?;
    let sizes = be16(bytes, sizes_at).ok_or(cut)?;
    let field = |shift: u16| u8::try_from((sizes >> shift) & 0xF).unwrap_or(0);
    let (offset_size, length_size, base_size) = (field(12), field(8), field(4));
    let index_size = if version == 0 { 0 } else { field(0) };
    let mut at = sizes_at.checked_add(2).ok_or(cut)?;
    let count = read_n(bytes, &mut at, if version < 2 { 2 } else { 4 }).ok_or(cut)?;
    let mut items = Vec::new();
    for _ in 0..count {
        let id = read_n(bytes, &mut at, if version < 2 { 2 } else { 4 }).ok_or(cut)?;
        let method = if version == 0 {
            0
        } else {
            be16(bytes, at).ok_or(cut)? & 0xF
        };
        if version > 0 {
            at = at.checked_add(2).ok_or(cut)?;
        }
        let reference = be16(bytes, at).ok_or(cut)?;
        at = at.checked_add(2).ok_or(cut)?;
        if reference != 0 {
            return Err(Refusal::CannotRemove);
        }
        let base = read_n(bytes, &mut at, base_size).ok_or(cut)?;
        let extent_count = be16(bytes, at).ok_or(cut)?;
        at = at.checked_add(2).ok_or(cut)?;
        let mut extents = Vec::new();
        for _ in 0..extent_count {
            let _index = read_n(bytes, &mut at, index_size).ok_or(cut)?;
            let offset = read_n(bytes, &mut at, offset_size).ok_or(cut)?;
            let length = read_n(bytes, &mut at, length_size).ok_or(cut)?;
            extents.push((offset, length));
        }
        if at > iloc.end {
            return Err(cut);
        }
        items.push((u32::try_from(id).map_err(|_| cut)?, method, base, extents));
    }
    Ok(items)
}

/// The PNG signature.
const PNG_SIGNATURE: [u8; 8] = [0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1a, b'\n'];

/// The PNG chunks that `png` keeps: the picture, its colours, its
/// transparency and its animation (APNG). Each is copied byte for byte.
const PNG_KEPT: [&[u8; 4]; 16] = [
    b"IHDR", b"PLTE", b"IDAT", b"IEND", b"tRNS", b"gAMA", b"cHRM", b"sRGB", b"iCCP", b"cICP",
    b"mDCV", b"cLLI", b"sBIT", b"acTL", b"fcTL", b"fdAT",
];

/// A PNG made again from the chunks that draw its picture (see the module
/// documentation). The pixels do not change: the kept chunks are copied as
/// they are, in their order.
pub fn png(input: &[u8]) -> Result<Vec<u8>, Refusal> {
    if input.get(..8) != Some(&PNG_SIGNATURE[..]) {
        return Err(Refusal::NotThisFormat);
    }
    // The result is never longer than the file: one buffer of that size.
    let mut out = Vec::with_capacity(input.len());
    out.extend_from_slice(&PNG_SIGNATURE);
    let mut at = 8_usize;
    let mut first = true;
    let mut data = false;
    loop {
        let length =
            usize::try_from(u32_be(input, at).ok_or(Refusal::Cut)?).map_err(|_| Refusal::Cut)?;
        // Length, type, data, CRC.
        let end = at
            .checked_add(12)
            .and_then(|e| e.checked_add(length))
            .ok_or(Refusal::Cut)?;
        let chunk = input.get(at..end).ok_or(Refusal::Cut)?;
        let kind: [u8; 4] = chunk
            .get(4..8)
            .and_then(|k| k.try_into().ok())
            .ok_or(Refusal::Cut)?;
        if first != (&kind == b"IHDR") {
            return Err(Refusal::NotThisFormat);
        }
        first = false;
        let kept = PNG_KEPT.contains(&&kind);
        // A critical chunk (its first byte an upper-case ASCII code) that is not kept is
        // one that this module does not know.
        if !kept && kind.first().is_some_and(u8::is_ascii_uppercase) {
            return Err(Refusal::Unknown);
        }
        if kept {
            out.extend_from_slice(chunk);
        }
        data |= &kind == b"IDAT";
        at = end;
        if &kind == b"IEND" {
            // Anything after the end is dropped.
            return if data {
                Ok(out)
            } else {
                Err(Refusal::NoPicture)
            };
        }
    }
}

#[cfg(test)]
#[allow(
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::panic,
    clippy::arithmetic_side_effects,
    reason = "tests"
)]
mod tests {
    use super::*;

    /// A PNG chunk with a (not checked) CRC of zeros.
    fn chunk(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut out = u32::try_from(data.len()).unwrap().to_be_bytes().to_vec();
        out.extend_from_slice(kind);
        out.extend_from_slice(data);
        out.extend_from_slice(&[0; 4]);
        out
    }

    fn png_of(chunks: &[Vec<u8>]) -> Vec<u8> {
        let mut out = PNG_SIGNATURE.to_vec();
        for c in chunks {
            out.extend_from_slice(c);
        }
        out
    }

    // req: ATT-07
    #[test]
    fn a_png_keeps_its_picture_chunks_and_loses_text_exif_time_and_trailer() {
        let ihdr = chunk(b"IHDR", &[0, 0, 0, 1, 0, 0, 0, 1, 8, 2, 0, 0, 0]);
        let icc = chunk(b"iCCP", b"sRGB\0\0zz");
        let idat = chunk(b"IDAT", b"pixels");
        let iend = chunk(b"IEND", b"");
        let mut input = png_of(&[
            ihdr.clone(),
            chunk(b"tEXt", b"Author\0PLANTED"),
            chunk(b"eXIf", b"MM\0*GPS 35.6586"),
            icc.clone(),
            chunk(b"tIME", &[7; 7]),
            chunk(b"iTXt", b"XML:com.adobe.xmp\0\0\0\0\0<x:xmpmeta/>"),
            idat.clone(),
            chunk(b"zTXt", b"Comment\0\0x"),
            iend.clone(),
        ]);
        input.extend_from_slice(b"PLANTED after the end");
        let out = png(&input).unwrap();
        assert_eq!(out, png_of(&[ihdr, icc, idat, iend]));
    }

    // req: ATT-07
    #[test]
    fn a_png_that_is_cut_unknown_or_without_data_is_refused() {
        let ihdr = chunk(b"IHDR", &[0; 13]);
        let idat = chunk(b"IDAT", b"x");
        let iend = chunk(b"IEND", b"");
        assert_eq!(png(b"not a png"), Err(Refusal::NotThisFormat));
        let whole = png_of(&[ihdr.clone(), idat.clone(), iend.clone()]);
        assert!(png(&whole).is_ok());
        for end in 0..whole.len() {
            assert!(png(&whole[..end]).is_err(), "cut at {end}");
        }
        let odd = png_of(&[
            ihdr.clone(),
            chunk(b"ABCD", b""),
            idat.clone(),
            iend.clone(),
        ]);
        assert_eq!(png(&odd), Err(Refusal::Unknown));
        let empty = png_of(&[ihdr.clone(), iend.clone()]);
        assert_eq!(png(&empty), Err(Refusal::NoPicture));
        let late = png_of(&[idat, ihdr, iend]);
        assert_eq!(png(&late), Err(Refusal::NotThisFormat));
        let mut huge = png_of(&[chunk(b"IHDR", &[0; 13])]);
        huge.extend_from_slice(&[0xff, 0xff, 0xff, 0xff, b'I', b'D', b'A', b'T']);
        assert_eq!(png(&huge), Err(Refusal::Cut));
    }

    /// A JPEG part: marker and payload.
    fn part(marker: u8, payload: &[u8]) -> Vec<u8> {
        let mut out = vec![0xFF, marker];
        out.extend_from_slice(&u16::try_from(payload.len() + 2).unwrap().to_be_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn exif(orientation: u16, extra: &[u8]) -> Vec<u8> {
        let mut p = EXIF.to_vec();
        p.extend_from_slice(b"II\x2A\x00\x08\x00\x00\x00");
        p.extend_from_slice(&2_u16.to_le_bytes());
        // Make (ASCII), then Orientation.
        p.extend_from_slice(&[0x0F, 0x01, 0x02, 0x00, 0x04, 0, 0, 0]);
        p.extend_from_slice(b"Cam\0");
        p.extend_from_slice(&[0x12, 0x01, 0x03, 0x00, 0x01, 0, 0, 0]);
        p.extend_from_slice(&orientation.to_le_bytes());
        p.extend_from_slice(&[0, 0, 0, 0, 0, 0]);
        p.extend_from_slice(extra);
        p
    }

    /// A small JPEG with every kind of metadata, and its picture parts.
    fn sample(orientation: u16) -> (Vec<u8>, Vec<u8>) {
        let picture: Vec<u8> = [
            part(0xDB, &[0; 65]),
            part(0xC0, &[8, 0, 1, 0, 1, 1, 1, 0x11, 0]),
            part(
                0xC4,
                &[0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
            ),
            part(0xDD, &[0, 4]),
            part(0xDA, &[1, 1, 0, 0, 0x3F, 0]),
            vec![0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56],
        ]
        .concat();
        let mut file = vec![0xFF, 0xD8];
        file.extend(part(
            0xE0,
            b"JFIF\0\x01\x02\x01\x00\x48\x00\x48\x02\x01AAAAAA",
        ));
        file.extend(part(0xE1, &exif(orientation, b"GPS 35.6586 139.7454")));
        file.extend(part(
            0xE1,
            b"http://ns.adobe.com/xap/1.0/\0<x:xmpmeta>GPS</x:xmpmeta>",
        ));
        file.extend(part(0xE2, b"ICC_PROFILE\0\x01\x01profile"));
        file.extend(part(0xE2, b"MPF\0secondimage"));
        file.extend(part(0xED, b"Photoshop 3.0\0IPTC City"));
        file.extend(part(0xEE, b"Adobe\0\x64\0\0\0\0\x01"));
        file.extend(part(0xFE, b"a comment"));
        file.extend(&picture);
        file.extend([0xFF, 0xD9]);
        file.extend(b"\xFF\xD8\xFF\xE1trailer with GPS\xFF\xD9MotionPhoto_Data");
        (file, picture)
    }

    // req: ATT-07
    #[test]
    fn jpeg_keeps_the_picture_and_drops_every_metadata_part() {
        let (file, picture) = sample(6);
        let out = jpeg(&file).unwrap();
        assert!(jpeg_clean(&out));
        // The picture parts are there byte for byte, in order.
        assert!(out.windows(picture.len()).any(|w| w == picture));
        for gone in [
            &b"GPS"[..],
            b"Cam",
            b"xmpmeta",
            b"MPF",
            b"IPTC",
            b"comment",
            b"AAAAAA",
            b"trailer",
            b"Motion",
        ] {
            assert!(
                !out.windows(gone.len()).any(|w| w == gone),
                "{:?} left",
                String::from_utf8_lossy(gone)
            );
        }
        assert!(out.ends_with(&[0xFF, 0xD9]));
        // The orientation is kept as the only EXIF field.
        let mut block = ORIENTATION_BLOCK;
        block[ORIENTATION_AT] = 6;
        assert!(out.windows(block.len()).any(|w| w == block));
        // The colour profile and the Adobe flag are kept.
        assert!(out.windows(ICC.len()).any(|w| w == ICC));
        assert!(out.windows(ADOBE.len()).any(|w| w == ADOBE));
    }

    // req: ATT-07
    #[test]
    fn jpeg_writes_no_exif_block_for_the_usual_orientation() {
        let (file, _) = sample(1);
        let out = jpeg(&file).unwrap();
        assert!(jpeg_clean(&out));
        assert!(!out.windows(EXIF.len()).any(|w| w == EXIF));
    }

    // req: ATT-07
    #[test]
    fn jpeg_refuses_what_it_does_not_know() {
        let (file, _) = sample(1);
        // An unknown marker (JPG extension 0xF0) before the frame.
        let mut odd = vec![0xFF, 0xD8];
        odd.extend(part(0xF0, b"hidden"));
        odd.extend_from_slice(&file[2..]);
        assert_eq!(jpeg(&odd), Err(Refusal::Unknown));
        // Cut in the middle.
        assert_eq!(jpeg(&file[..40]), Err(Refusal::Cut));
        // No end of picture.
        let end = file.windows(2).position(|w| w == [0xFF, 0xD9]).unwrap();
        assert_eq!(jpeg(&file[..end]), Err(Refusal::Cut));
        // Not a JPEG.
        assert_eq!(jpeg(b"\x89PNG"), Err(Refusal::NotThisFormat));
        // A scan before a frame.
        let mut early = vec![0xFF, 0xD8];
        early.extend(part(0xDA, &[1, 1, 0, 0, 0x3F, 0]));
        early.extend([0xFF, 0xD9]);
        assert_eq!(jpeg(&early), Err(Refusal::NoPicture));
    }

    // req: ATT-07
    #[test]
    fn jpeg_reads_each_part_by_the_rule() {
        let (file, picture) = sample(6);
        let out = jpeg(&file).unwrap();
        assert_eq!(
            HEAD_ROOM,
            2 + 2 + usize::from(JFIF_LEN) + ORIENTATION_BLOCK.len()
        );
        // Fill bytes before a marker, and a part with nothing in it: the
        // same result.
        let mut filled = file[..2].to_vec();
        filled.extend_from_slice(&[0xFF, 0xFF]);
        filled.extend_from_slice(&file[2..]);
        assert_eq!(jpeg(&filled).unwrap(), out);
        let mut empty_part = file[..2].to_vec();
        empty_part.extend(part(0xFE, b""));
        empty_part.extend_from_slice(&file[2..]);
        assert_eq!(jpeg(&empty_part).unwrap(), out);
        // The first JFIF block and the first EXIF block count; a second
        // one with other values changes nothing.
        let mut twice = vec![0xFF, 0xD8];
        // After the first JFIF block and the first EXIF block.
        let at = file.windows(6).position(|w| w == b"http:/").unwrap() - 4;
        twice.extend_from_slice(&file[2..at]);
        twice.extend(part(0xE0, b"JFIF\0\x01\x01\x02\x01\x2C\x01\x2C\0\0"));
        twice.extend(part(0xE1, &exif(3, b"")));
        twice.extend_from_slice(&file[at..]);
        assert_eq!(jpeg(&twice).unwrap(), out);
        // A field of the same type before the orientation is not the
        // orientation.
        let mut tiff = EXIF.to_vec();
        tiff.extend_from_slice(b"MM\x00\x2A\x00\x00\x00\x08\x00\x02");
        tiff.extend_from_slice(&[0x01, 0x28, 0, 3, 0, 0, 0, 1, 0, 5, 0, 0]);
        tiff.extend_from_slice(&[0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 8, 0, 0]);
        tiff.extend_from_slice(&[0, 0, 0, 0]);
        let mut other_field = vec![0xFF, 0xD8];
        other_field.extend(part(0xE1, &tiff));
        other_field.extend_from_slice(&picture);
        other_field.extend([0xFF, 0xD9]);
        let cleaned = jpeg(&other_field).unwrap();
        assert_eq!(cleaned[2 + ORIENTATION_AT], 8);
        assert!(jpeg_clean(&cleaned));
        // A start, a restart or a stray byte where a part must start.
        for marker in [0x00, 0x01, 0xD0, 0xD7, 0xD8] {
            let mut stray = file[..2].to_vec();
            stray.extend_from_slice(&[0xFF, marker]);
            stray.extend_from_slice(&file[2..]);
            assert_eq!(jpeg(&stray), Err(Refusal::Unknown), "{marker:#x}");
        }
        // Tables and a scan with no frame, and a frame with no scan.
        let no_frame = [
            vec![0xFF, 0xD8],
            part(0xDB, &[0; 65]),
            part(0xC4, &[0; 18]),
            part(0xCC, &[0; 4]),
            part(0xDA, &[1, 1, 0, 0, 0x3F, 0]),
            vec![0x12, 0xFF, 0xD9],
        ]
        .concat();
        assert_eq!(jpeg(&no_frame), Err(Refusal::NoPicture));
        let no_scan = [
            vec![0xFF, 0xD8],
            part(0xC0, &[8, 0, 1, 0, 1, 1, 1, 0x11, 0]),
            vec![0xFF, 0xD9],
        ]
        .concat();
        assert_eq!(jpeg(&no_scan), Err(Refusal::NoPicture));
    }

    // req: ATT-07
    #[test]
    fn jpeg_clean_refuses_each_metadata_part() {
        let (file, _) = sample(6);
        let out = jpeg(&file).unwrap();
        // Put each metadata part back in after SOI: the check must fail.
        for (marker, payload) in [
            (0xE1, exif(6, b"")),
            (0xE1, b"http://ns.adobe.com/xap/1.0/\0x".to_vec()),
            (0xE2, b"MPF\0".to_vec()),
            (0xED, b"Photoshop 3.0\0".to_vec()),
            (0xFE, b"c".to_vec()),
            (
                0xE0,
                b"JFIF\0\x01\x02\x01\x00\x48\x00\x48\x02\x01AAAAAA".to_vec(),
            ),
        ] {
            let mut bad = out[..2].to_vec();
            bad.extend(part(marker, &payload));
            bad.extend_from_slice(&out[2..]);
            assert!(!jpeg_clean(&bad), "marker {marker:#x} passed");
        }
        // Bytes after the end.
        let mut tail = out.clone();
        tail.push(0);
        assert!(!jpeg_clean(&tail));
    }

    // req: ATT-07
    #[test]
    fn jpeg_clean_refuses_a_kept_block_that_is_not_the_one_jpeg_writes() {
        let (file, _) = sample(6);
        let out = jpeg(&file).unwrap();
        // What `jpeg` wrote: the start, the JFIF block (18 bytes), then
        // the orientation block.
        let jfif = &out[2..20];
        assert_eq!(&jfif[..2], &[0xFF, 0xE0]);
        assert_eq!(
            &out[20..20 + ORIENTATION_BLOCK.len()][..4],
            &ORIENTATION_BLOCK[..4]
        );
        // A second JFIF block, good in itself, that is not the first part.
        let twice = [&out[..20], jfif, &out[20..]].concat();
        assert!(!jpeg_clean(&twice));
        // A first block of the JFIF length that is not JFIF.
        let mut other_name = out.clone();
        other_name[6] = b'X';
        assert!(!jpeg_clean(&other_name));
        // An orientation block of the right length with one other byte
        // before the value, and one with another byte after it.
        for at in [20 + 10, 20 + ORIENTATION_AT + 1] {
            let mut changed = out.clone();
            changed[at] ^= 0x01;
            assert!(!jpeg_clean(&changed), "byte {at}");
        }
        // An EXIF block of another kind that has a good orientation value
        // at the same place.
        let stranger = [&out[..20], &part(0xE1, &[6; 40])[..], &out[20..]].concat();
        assert!(!jpeg_clean(&stranger));
    }

    // req: ATT-07
    #[test]
    fn jpeg_output_is_clean_for_cut_and_changed_samples() {
        // Every cut and every one-byte change of the sample: `jpeg` either
        // refuses or gives a clean file. It never panics.
        let (file, _) = sample(3);
        for n in 0..=file.len() {
            if let Ok(out) = jpeg(&file[..n]) {
                assert!(jpeg_clean(&out));
            }
        }
        for i in 0..file.len() {
            for value in [0x00, 0x01, 0x7F, 0xD9, 0xDA, 0xE1, 0xFE, 0xFF] {
                let mut changed = file.clone();
                changed[i] = value;
                if let Ok(out) = jpeg(&changed) {
                    assert!(jpeg_clean(&out), "byte {i} = {value:#x}");
                }
            }
        }
    }

    /// A HEIF file: ftyp, meta (iinf with a picture, an EXIF and an XMP
    /// item; iloc), mdat with the three items' data.
    fn heif_sample() -> (
        Vec<u8>,
        std::ops::Range<usize>,
        std::ops::Range<usize>,
        std::ops::Range<usize>,
    ) {
        fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
            let mut out = u32::try_from(body.len() + 8)
                .unwrap()
                .to_be_bytes()
                .to_vec();
            out.extend_from_slice(kind);
            out.extend_from_slice(body);
            out
        }
        fn infe(id: u16, kind: &[u8; 4], extra: &[u8]) -> Vec<u8> {
            let mut body = vec![2, 0, 0, 0];
            body.extend_from_slice(&id.to_be_bytes());
            body.extend_from_slice(&[0, 0]);
            body.extend_from_slice(kind);
            body.extend_from_slice(b"\0");
            body.extend_from_slice(extra);
            bx(b"infe", &body)
        }
        let picture = b"PICTUREDATA-hevc".to_vec();
        let exif_data = b"\0\0\0\x06Exif\0\0MM\0*GPS35.6586".to_vec();
        let xmp = b"<x:xmpmeta><rdf:RDF>GPS</rdf:RDF></x:xmpmeta>".to_vec();
        let ftyp = bx(b"ftyp", b"heic\0\0\0\0mif1heic");
        let mut iinf_body = vec![0, 0, 0, 0, 0, 3];
        iinf_body.extend(infe(1, b"hvc1", b""));
        iinf_body.extend(infe(2, b"Exif", b""));
        iinf_body.extend(infe(3, b"mime", b"application/rdf+xml\0"));
        let iinf = bx(b"iinf", &iinf_body);
        // iloc version 1: offset 4, length 4, base 0, index 0.
        let iloc_len = 8 + 4 + 2 + 2 + 3 * (2 + 2 + 2 + 2 + 8);
        let meta_len = 8 + 4 + iinf.len() + iloc_len;
        let mdat_start = ftyp.len() + meta_len + 8;
        let places = [
            (1_u16, mdat_start, picture.len()),
            (2, mdat_start + picture.len(), exif_data.len()),
            (3, mdat_start + picture.len() + exif_data.len(), xmp.len()),
        ];
        let mut iloc_body = vec![1, 0, 0, 0, 0x44, 0x00, 0, 3];
        for (id, offset, length) in places {
            iloc_body.extend_from_slice(&id.to_be_bytes());
            iloc_body.extend_from_slice(&[0, 0, 0, 0, 0, 1]);
            iloc_body.extend_from_slice(&u32::try_from(offset).unwrap().to_be_bytes());
            iloc_body.extend_from_slice(&u32::try_from(length).unwrap().to_be_bytes());
        }
        let iloc = bx(b"iloc", &iloc_body);
        assert_eq!(iloc.len(), iloc_len);
        let mut meta_body = vec![0, 0, 0, 0];
        meta_body.extend(iinf);
        meta_body.extend(iloc);
        let meta = bx(b"meta", &meta_body);
        let mdat = bx(
            b"mdat",
            &[picture.clone(), exif_data.clone(), xmp.clone()].concat(),
        );
        let file = [ftyp, meta, mdat].concat();
        assert_eq!(
            &file[mdat_start..mdat_start + picture.len()],
            picture.as_slice()
        );
        let p = mdat_start..mdat_start + picture.len();
        let e = p.end..p.end + exif_data.len();
        let x = e.end..e.end + xmp.len();
        (file, p, e, x)
    }

    /// The forms of the index of a HEIF file that `heif` reads.
    #[derive(Clone, Copy, Debug)]
    struct Shape {
        /// The version of "iloc": 0, 1 or 2 (or one that `heif` refuses).
        iloc: u8,
        /// The version of each "infe": 2 (ids of 2 bytes) or 3 (4 bytes).
        infe: u8,
        /// Offsets, lengths and bases of 8 bytes (not 4, and no base).
        wide: bool,
        /// An extent index of 4 bytes before each extent (not for iloc 0).
        index: bool,
        /// The metadata is in "idat" (not for iloc 0); else in "mdat".
        in_idat: bool,
        /// "mdat" gives its size as a 64-bit number.
        large: bool,
    }

    /// A HEIF file of the given shape: a picture item and two metadata
    /// items. In "mdat" the metadata comes first, and the picture comes
    /// directly after it. Gives the file, the picture's place and the
    /// places of the metadata.
    fn heif_shaped(shape: Shape) -> (Vec<u8>, std::ops::Range<usize>, Vec<std::ops::Range<usize>>) {
        fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
            let mut out = u32::try_from(body.len() + 8)
                .unwrap()
                .to_be_bytes()
                .to_vec();
            out.extend_from_slice(kind);
            out.extend_from_slice(body);
            out
        }
        let number = |value: usize, wide: bool| -> Vec<u8> {
            if wide {
                u64::try_from(value).unwrap().to_be_bytes().to_vec()
            } else {
                u32::try_from(value).unwrap().to_be_bytes().to_vec()
            }
        };
        let picture = b"PICTUREDATA-hevc".to_vec();
        let exif_data = b"\0\0\0\x06Exif\0\0MM\0*GPS35.6586".to_vec();
        let xmp = b"<x:xmpmeta><rdf:RDF>GPS</rdf:RDF></x:xmpmeta>".to_vec();
        let metadata = [exif_data.clone(), xmp.clone()].concat();
        let ftyp = bx(b"ftyp", b"heic\0\0\0\0mif1heic");
        let mut iinf_body = vec![0, 0, 0, 0, 0, 3];
        for (id, kind, extra) in [
            (1_u8, b"hvc1", &b""[..]),
            (2, b"Exif", b""),
            (3, b"mime", b"application/rdf+xml\0"),
        ] {
            let mut body = vec![shape.infe, 0, 0, 0];
            if shape.infe == 3 {
                body.extend_from_slice(&[0, 0]);
            }
            body.extend_from_slice(&[0, id, 0, 0]);
            body.extend_from_slice(kind);
            body.push(0);
            body.extend_from_slice(extra);
            iinf_body.extend(bx(b"infe", &body));
        }
        let iinf = bx(b"iinf", &iinf_body);
        let idat = if shape.in_idat {
            bx(b"idat", &metadata)
        } else {
            Vec::new()
        };
        // (id, method, place from the origin of the method, length)
        let file_of = |places: [(u8, u8, usize, usize); 3]| -> Vec<u8> {
            let size = if shape.wide { 8_u8 } else { 4 };
            let base_size = if shape.wide { 8_u8 } else { 0 };
            let index_size = if shape.index { 4_u8 } else { 0 };
            let mut body = vec![
                shape.iloc,
                0,
                0,
                0,
                size << 4 | size,
                base_size << 4 | index_size,
            ];
            let wide_ids = shape.iloc >= 2;
            body.extend_from_slice(if wide_ids { &[0, 0, 0, 3] } else { &[0, 3] });
            for (id, method, place, length) in places {
                body.extend_from_slice(if wide_ids { &[0, 0, 0] } else { &[0] });
                body.push(id);
                if shape.iloc > 0 {
                    body.extend_from_slice(&[0, method]);
                }
                body.extend_from_slice(&[0, 0]);
                // With a base, a part of the place is in the base.
                let offset = if shape.wide { 3.min(place) } else { place };
                if shape.wide {
                    body.extend(number(place - offset, true));
                }
                body.extend_from_slice(&[0, 1]);
                if shape.index {
                    body.extend_from_slice(&[0, 0, 0, 9]);
                }
                body.extend(number(offset, shape.wide));
                body.extend(number(length, shape.wide));
            }
            let meta = bx(
                b"meta",
                &[&[0, 0, 0, 0][..], &iinf, &bx(b"iloc", &body), &idat].concat(),
            );
            let data = if shape.in_idat {
                picture.clone()
            } else {
                [metadata.clone(), picture.clone()].concat()
            };
            let mdat = if shape.large {
                let mut out = vec![0, 0, 0, 1];
                out.extend_from_slice(b"mdat");
                out.extend(number(data.len() + 16, true));
                out.extend(data);
                out
            } else {
                bx(b"mdat", &data)
            };
            [ftyp.clone(), meta, mdat].concat()
        };
        let draft = file_of([(1, 0, 0, 1), (2, 0, 0, 1), (3, 0, 0, 1)]);
        let find = |word: &[u8]| draft.windows(word.len()).position(|w| w == word).unwrap();
        let p = find(&picture)..find(&picture) + picture.len();
        let e = find(&exif_data)..find(&exif_data) + exif_data.len();
        let x = find(&xmp)..find(&xmp) + xmp.len();
        let (method, origin) = if shape.in_idat { (1, e.start) } else { (0, 0) };
        let file = file_of([
            (1, 0, p.start, p.len()),
            (2, method, e.start - origin, e.len()),
            (3, method, x.start - origin, x.len()),
        ]);
        assert_eq!(file.len(), draft.len());
        (file, p, vec![e, x])
    }

    fn heif_shapes() -> Vec<Shape> {
        let mut shapes = Vec::new();
        for iloc in 0..=2 {
            for infe in [2, 3] {
                for bits in 0..16_u8 {
                    let on = |bit: u8| bits & (1 << bit) != 0;
                    let shape = Shape {
                        iloc,
                        infe,
                        wide: on(0),
                        index: on(1),
                        in_idat: on(2),
                        large: on(3),
                    };
                    if iloc > 0 || !(shape.index || shape.in_idat) {
                        shapes.push(shape);
                    }
                }
            }
        }
        shapes
    }

    // req: ATT-07
    #[test]
    fn heif_reads_every_form_of_the_index_and_changes_only_the_metadata() {
        let shapes = heif_shapes();
        assert_eq!(shapes.len(), 72);
        for shape in shapes {
            let (mut file, picture, metadata) = heif_shaped(shape);
            let before = file.clone();
            assert_eq!(heif(&mut file), Ok(2), "{shape:?}");
            for at in 0..file.len() {
                if metadata.iter().any(|m| m.contains(&at)) {
                    assert_eq!(file[at], 0, "{shape:?}: byte {at}");
                } else {
                    assert_eq!(file[at], before[at], "{shape:?}: byte {at}");
                }
            }
            assert_eq!(file[picture.clone()], before[picture]);
        }
    }

    // req: ATT-07
    #[test]
    fn heif_refuses_an_index_it_does_not_know_and_a_place_that_leaves_its_box() {
        let plain = Shape {
            iloc: 1,
            infe: 2,
            wide: false,
            index: false,
            in_idat: false,
            large: false,
        };
        // A version of "iloc" or of "infe" that is not known.
        for shape in [
            Shape { iloc: 3, ..plain },
            Shape { infe: 1, ..plain },
            Shape { infe: 4, ..plain },
        ] {
            let (mut file, ..) = heif_shaped(shape);
            assert_eq!(heif(&mut file), Err(Refusal::Unknown), "{shape:?}");
        }
        // A box that says it is shorter than its own header.
        let (mut short, ..) = heif_shaped(plain);
        short.extend_from_slice(&[0, 0, 0, 4, 0, 0, 0, 8, b'f', b'r', b'e', b'e']);
        assert_eq!(heif(&mut short), Err(Refusal::Cut));
        // Metadata that starts in "idat" and ends after it (a place from
        // the start of the file, that is in no "mdat").
        let (file, _, metadata) = heif_shaped(Shape {
            in_idat: true,
            ..plain
        });
        let start = u32::try_from(metadata[0].start).unwrap();
        let length = u32::try_from(metadata[1].end - metadata[0].start + 4).unwrap();
        // Item 2 of the index: id, method 1, reference, one extent, then
        // the offset and the length.
        let item = file
            .windows(8)
            .position(|w| w == [0, 2, 0, 1, 0, 0, 0, 1])
            .unwrap();
        let mut aimed = file.clone();
        aimed[item + 3] = 0;
        aimed[item + 8..item + 12].copy_from_slice(&start.to_be_bytes());
        aimed[item + 12..item + 16].copy_from_slice(&length.to_be_bytes());
        let before = aimed.clone();
        assert_eq!(heif(&mut aimed), Err(Refusal::CannotRemove));
        assert_eq!(aimed, before);
    }

    // req: ATT-07
    #[test]
    fn heif_fills_metadata_items_with_zeros_and_keeps_the_picture() {
        let (mut file, picture, exif, xmp) = heif_sample();
        let before = file.clone();
        assert_eq!(heif(&mut file), Ok(2));
        assert_eq!(file.len(), before.len());
        assert_eq!(file[picture.clone()], before[picture]);
        assert!(file[exif].iter().all(|b| *b == 0));
        assert!(file[xmp].iter().all(|b| *b == 0));
        assert!(!file.windows(3).any(|w| w == b"GPS"));
    }

    // req: ATT-07
    #[test]
    fn heif_refuses_left_over_metadata_and_broken_files() {
        let (file, p, ..) = heif_sample();
        // An EXIF header that no item names (here: added at the end of mdat
        // by making the box longer is not possible, so put it in a free box).
        let mut extra = file.clone();
        extra.extend_from_slice(b"\0\0\0\x14freeExif\0\0MM\0*\0\0");
        assert_eq!(heif(&mut extra), Err(Refusal::CannotRemove));
        // Every cut: refused or clean, never a panic.
        for n in 0..file.len() {
            let mut cut = file[..n].to_vec();
            if heif(&mut cut).is_ok() {
                assert!(!cut.windows(3).any(|w| w == b"GPS"), "cut {n}");
            }
        }
        // Every one-byte change: never a panic; when it passes, no header
        // of EXIF or XMP is left.
        for i in 0..file.len() {
            for value in [0x00, 0x01, 0x02, 0x03, 0x7F, 0xFF] {
                let mut changed = file.clone();
                changed[i] = value;
                let before = changed.clone();
                if heif(&mut changed).is_ok() {
                    for header in LEFT_OVER {
                        assert!(!changed.windows(header.len()).any(|w| w == header));
                    }
                    // The picture's bytes stay, and the result is still a
                    // HEIF file that a second pass takes and does not
                    // change (the 2026-12-09 fuzz finding).
                    assert_eq!(&changed[p.clone()], &before[p.clone()], "{i} {value}");
                    let mut twice = changed.clone();
                    assert!(heif(&mut twice).is_ok(), "{i} {value}");
                    assert_eq!(twice, changed);
                }
            }
        }
        // A metadata item whose place is the file's first boxes, the
        // index, or the picture's bytes: refused, and nothing is changed.
        let offset_of_exif = file
            .windows(8)
            .position(|w| w == [0, 2, 0, 0, 0, 0, 0, 1])
            .unwrap()
            + 8;
        for place in [0_u32, 8, 40, u32::try_from(p.start).unwrap() + 2] {
            let mut aimed = file.clone();
            aimed[offset_of_exif..offset_of_exif + 4].copy_from_slice(&place.to_be_bytes());
            let before = aimed.clone();
            assert_eq!(heif(&mut aimed), Err(Refusal::CannotRemove), "{place}");
            assert_eq!(aimed, before, "{place}");
        }
        // Not HEIF.
        assert_eq!(
            heif(&mut b"\0\0\0\x08free".to_vec()),
            Err(Refusal::NotThisFormat)
        );
    }
}
