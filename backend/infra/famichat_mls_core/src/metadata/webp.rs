//! WebP without its metadata (media round M7). See `webp`.

use super::{exif_orientation, Refusal, EXIF, ORIENTATION_AT, ORIENTATION_BLOCK};

/// The flag bits of the `VP8X` chunk that say a part is there.
const HAS_EXIF: u8 = 0x08;
/// The colour profile (0x20), transparency (0x10) and animation (0x02)
/// flags of `VP8X`.
const KEPT_FLAGS: u8 = 0x32;
/// Where the TIFF data starts in `ORIENTATION_BLOCK` (after the JPEG
/// marker, the length and the EXIF header).
const TIFF_AT: usize = 10;

fn le32(bytes: &[u8], at: usize) -> Option<usize> {
    let four: [u8; 4] = bytes.get(at..at.checked_add(4)?)?.try_into().ok()?;
    usize::try_from(u32::from_le_bytes(four)).ok()
}

/// The chunk at `at` in `area`: its kind, its data and where the next
/// chunk starts. A chunk of odd length has one more byte after it; the
/// last chunk of some files does not, and readers take those.
fn chunk(area: &[u8], at: usize) -> Result<([u8; 4], &[u8], usize), Refusal> {
    let kind: [u8; 4] = area
        .get(at..at.saturating_add(4))
        .and_then(|k| k.try_into().ok())
        .ok_or(Refusal::Cut)?;
    let length = le32(area, at.saturating_add(4)).ok_or(Refusal::Cut)?;
    let start = at.checked_add(8).ok_or(Refusal::Cut)?;
    let end = start.checked_add(length).ok_or(Refusal::Cut)?;
    let data = area.get(start..end).ok_or(Refusal::Cut)?;
    let next = end.saturating_add(length % 2).min(area.len());
    Ok((kind, data, next))
}

/// Writes a chunk: kind, length, data, and a zero byte after an odd length.
fn put(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) -> Result<(), Refusal> {
    let length = u32::try_from(data.len()).map_err(|_| Refusal::Cut)?;
    out.extend_from_slice(kind);
    out.extend_from_slice(&length.to_le_bytes());
    out.extend_from_slice(data);
    if data.len() % 2 == 1 {
        out.push(0);
    }
    Ok(())
}

/// True for the chunks that hold one picture: lossy data, lossless data,
/// and the transparency of lossy data.
fn is_picture(kind: &[u8; 4]) -> bool {
    matches!(kind, b"VP8 " | b"VP8L" | b"ALPH")
}

/// One frame of an animation (`ANMF`): its 16 bytes of place, size and
/// time, then its picture chunks. Any other chunk in it is dropped.
fn frame(data: &[u8], out: &mut Vec<u8>) -> Result<(), Refusal> {
    let head = data.get(..16).ok_or(Refusal::Cut)?;
    let mut kept = Vec::with_capacity(data.len());
    kept.extend_from_slice(head);
    // The six bits that the format does not use.
    if let Some(last) = kept.last_mut() {
        *last &= 0x03;
    }
    let mut at = 16;
    let mut picture = false;
    while at < data.len() {
        let (kind, inner, next) = chunk(data, at)?;
        if is_picture(&kind) {
            put(&mut kept, &kind, inner)?;
            picture |= &kind != b"ALPH";
        }
        at = next;
    }
    if !picture {
        return Err(Refusal::NoPicture);
    }
    put(out, b"ANMF", &kept)
}

/// A WebP made again from the chunks that draw its picture, each copied
/// byte for byte: the picture data (lossy `VP8 `, lossless `VP8L`,
/// transparency `ALPH`), the colour profile (`ICCP`) and the animation
/// (`ANIM`, and the picture chunks of each `ANMF` frame). It drops the
/// EXIF and XMP chunks, every chunk it does not know (readers must ignore
/// those) and anything after the end. The flags of the `VP8X` header say
/// what is left. An orientation from 2 to 8 is written again as the only
/// field of a new EXIF chunk, as `jpeg` does: a reader that turns the
/// picture still turns it, and one that does not (Chrome) still does not.
/// The result is never longer than the file.
pub fn webp(input: &[u8]) -> Result<Vec<u8>, Refusal> {
    if input.get(..4) != Some(b"RIFF") || input.get(8..12) != Some(b"WEBP") {
        return Err(Refusal::NotThisFormat);
    }
    let end = le32(input, 4)
        .and_then(|size| size.checked_add(8))
        .ok_or(Refusal::Cut)?;
    // Anything after the length that the file gives is dropped.
    let area = input.get(..end).ok_or(Refusal::Cut)?;
    let mut out = Vec::with_capacity(area.len());
    out.extend_from_slice(b"RIFF\0\0\0\0WEBP");
    let (first, data, mut at) = chunk(area, 12)?;
    match &first {
        // A file of one picture chunk: nothing else is read by a reader.
        b"VP8 " | b"VP8L" => put(&mut out, &first, data)?,
        b"VP8X" => {
            let head: [u8; 10] = data.try_into().map_err(|_| Refusal::Unknown)?;
            let flags_at = out.len().saturating_add(8);
            put(&mut out, b"VP8X", &head)?;
            let mut orientation = None;
            let mut picture = false;
            while at < area.len() {
                let (kind, data, next) = chunk(area, at)?;
                match &kind {
                    b"ICCP" | b"ANIM" => put(&mut out, &kind, data)?,
                    b"ANMF" => {
                        frame(data, &mut out)?;
                        picture = true;
                    }
                    b"EXIF" if orientation.is_none() => {
                        // Some writers put the JPEG header before the data.
                        let tiff = data.strip_prefix(EXIF).unwrap_or(data);
                        orientation = Some(exif_orientation(tiff));
                    }
                    kind if is_picture(kind) => {
                        put(&mut out, kind, data)?;
                        picture |= kind != b"ALPH";
                    }
                    _ => {}
                }
                at = next;
            }
            if !picture {
                return Err(Refusal::NoPicture);
            }
            let mut flags = head[0] & KEPT_FLAGS;
            if let Some(value @ 2..=8) = orientation {
                let mut tiff = ORIENTATION_BLOCK;
                if let Some(byte) = tiff.get_mut(ORIENTATION_AT) {
                    *byte = value;
                }
                put(&mut out, b"EXIF", tiff.get(TIFF_AT..).unwrap_or(&[]))?;
                flags |= HAS_EXIF;
            }
            // The flags, then three bytes that the format does not use.
            if let Some(four) = out.get_mut(flags_at..flags_at.saturating_add(4)) {
                four.copy_from_slice(&[flags, 0, 0, 0]);
            }
        }
        _ => return Err(Refusal::Unknown),
    }
    let size = u32::try_from(out.len().saturating_sub(8)).map_err(|_| Refusal::Cut)?;
    if let Some(four) = out.get_mut(4..8) {
        four.copy_from_slice(&size.to_le_bytes());
    }
    Ok(out)
}

/// True when `out` has only what `webp` may keep. It is the check that
/// tests and the fuzzer use on the output of `webp`, written apart from
/// it, on the rule only: the header, then one picture chunk; or the
/// header, `VP8X` with no flag but colour profile, transparency, animation
/// and EXIF, then only `ICCP`, `ANIM`, `ANMF` (16 bytes, then picture
/// chunks), picture chunks, and at most one EXIF chunk that is the
/// orientation chunk.
pub fn webp_clean(out: &[u8]) -> bool {
    let whole = || -> Option<bool> {
        if out.get(..4)? != b"RIFF" || out.get(8..12)? != b"WEBP" {
            return Some(false);
        }
        if le32(out, 4)?.checked_add(8)? != out.len() {
            return Some(false);
        }
        let mut at = 12;
        let mut kinds = Vec::new();
        while at < out.len() {
            let (kind, data, next) = chunk(out, at).ok()?;
            if data.len() % 2 == 1 && out.get(next.checked_sub(1)?)? != &0 {
                return Some(false);
            }
            kinds.push((kind, data));
            at = next;
        }
        let (first, rest) = kinds.split_first()?;
        if is_picture(&first.0) && &first.0 != b"ALPH" {
            return Some(rest.is_empty());
        }
        if &first.0 != b"VP8X" || first.1.len() != 10 {
            return Some(false);
        }
        let flags = *first.1.first()?;
        if flags & !KEPT_FLAGS & !HAS_EXIF != 0 || first.1.get(1..4)? != &[0_u8, 0, 0][..] {
            return Some(false);
        }
        let mut exif = 0_u8;
        for (kind, data) in rest {
            let ok = match kind {
                b"ICCP" | b"ANIM" | b"VP8 " | b"VP8L" | b"ALPH" => true,
                b"ANMF" => frame_clean(data)?,
                b"EXIF" => {
                    exif = exif.saturating_add(1);
                    let mut block = ORIENTATION_BLOCK.get(TIFF_AT..)?.to_vec();
                    let value_at = ORIENTATION_AT.checked_sub(TIFF_AT)?;
                    let value = *data.get(value_at)?;
                    *block.get_mut(value_at)? = value;
                    (2..=8).contains(&value) && *data == block.as_slice()
                }
                _ => false,
            };
            if !ok {
                return Some(false);
            }
        }
        Some(exif <= 1 && (exif == 1) == (flags & HAS_EXIF != 0))
    };
    whole().unwrap_or(false)
}

fn frame_clean(data: &[u8]) -> Option<bool> {
    if data.get(15)? & !0x03 != 0 {
        return Some(false);
    }
    let mut at = 16;
    while at < data.len() {
        let (kind, _, next) = chunk(data, at).ok()?;
        if !is_picture(&kind) {
            return Some(false);
        }
        at = next;
    }
    Some(true)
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

    fn part(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        put(&mut out, kind, data).unwrap();
        out
    }

    fn file(parts: &[Vec<u8>]) -> Vec<u8> {
        let body = parts.concat();
        let mut out = b"RIFF".to_vec();
        out.extend_from_slice(&u32::try_from(body.len() + 4).unwrap().to_le_bytes());
        out.extend_from_slice(b"WEBP");
        out.extend(body);
        out
    }

    /// An EXIF chunk with the place and an orientation.
    fn exif(orientation: u16) -> Vec<u8> {
        let mut tiff =
            b"II\x2A\x00\x08\x00\x00\x00\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00".to_vec();
        tiff.extend_from_slice(&orientation.to_le_bytes());
        tiff.extend_from_slice(&[0, 0, 0, 0, 0, 0]);
        tiff.extend_from_slice(b"GPS 35.6586 139.7454");
        part(b"EXIF", &tiff)
    }

    fn header(flags: u8) -> Vec<u8> {
        // Reserved bytes that are not zero, and a canvas of 2 x 2.
        part(b"VP8X", &[flags, 7, 7, 7, 1, 0, 0, 1, 0, 0])
    }

    fn moving_frame(extra: &[u8]) -> Vec<u8> {
        let mut data = vec![0; 15];
        data.push(0xFF);
        data.extend(part(b"ALPH", b"see"));
        data.extend(part(b"VP8 ", b"lossy"));
        data.extend_from_slice(extra);
        part(b"ANMF", &data)
    }

    fn full(orientation: u16) -> Vec<u8> {
        let mut input = file(&[
            header(0xFF),
            part(b"ICCP", b"profile"),
            part(b"ANIM", &[0; 6]),
            moving_frame(&part(b"XMP ", b"PLANTED in a frame")),
            part(b"VP8L", b"lossless picture"),
            exif(orientation),
            part(b"XMP ", b"PLANTED Creator"),
            part(b"NOTE", b"PLANTED unknown"),
        ]);
        input.extend_from_slice(b"PLANTED after the end");
        input
    }

    fn has(bytes: &[u8], word: &[u8]) -> bool {
        bytes.windows(word.len()).any(|w| w == word)
    }

    #[test]
    fn webp_keeps_the_picture_chunks_and_drops_the_rest() {
        let out = webp(&full(1)).unwrap();
        let expected = file(&[
            part(b"VP8X", &[0x32, 0, 0, 0, 1, 0, 0, 1, 0, 0]),
            part(b"ICCP", b"profile"),
            part(b"ANIM", &[0; 6]),
            {
                let mut data = vec![0; 15];
                data.push(0x03);
                data.extend(part(b"ALPH", b"see"));
                data.extend(part(b"VP8 ", b"lossy"));
                part(b"ANMF", &data)
            },
            part(b"VP8L", b"lossless picture"),
        ]);
        assert_eq!(out, expected);
        assert!(webp_clean(&out));
        assert!(!has(&out, b"PLANTED") && !has(&out, b"GPS"));
        assert_eq!(webp(&out).unwrap(), out);
        assert!(out.len() <= full(1).len());
    }

    #[test]
    fn webp_writes_the_orientation_again_as_the_only_field() {
        for orientation in 2..=8_u16 {
            let input = full(orientation);
            let out = webp(&input).unwrap();
            assert!(webp_clean(&out));
            assert!(!has(&out, b"GPS"));
            let at = out.windows(4).position(|w| w == b"EXIF").unwrap();
            assert_eq!(
                exif_orientation(&out[at + 8..]),
                u8::try_from(orientation).unwrap()
            );
            assert_eq!(out[20] & HAS_EXIF, HAS_EXIF);
            assert_eq!(webp(&out).unwrap(), out);
            assert!(out.len() <= input.len());
        }
        // A writer that puts the JPEG header before the data.
        let mut with_header = b"Exif\0\0".to_vec();
        with_header.extend_from_slice(&exif(6)[8..]);
        let input = file(&[
            header(0x08),
            part(b"VP8 ", b"p"),
            part(b"EXIF", &with_header),
        ]);
        let out = webp(&input).unwrap();
        let at = out.windows(4).position(|w| w == b"EXIF").unwrap();
        assert_eq!(exif_orientation(&out[at + 8..]), 6);
    }

    #[test]
    fn webp_of_one_picture_chunk_keeps_only_that_chunk() {
        for kind in [b"VP8 ", b"VP8L"] {
            let input = file(&[part(kind, b"odd"), part(b"EXIF", b"PLANTED")]);
            let out = webp(&input).unwrap();
            assert_eq!(out, file(&[part(kind, b"odd")]));
            assert!(webp_clean(&out));
        }
    }

    #[test]
    fn webp_refuses_what_is_not_a_picture() {
        assert_eq!(webp(b"RIFF\x04\0\0\0WAVE"), Err(Refusal::NotThisFormat));
        assert_eq!(webp(b"GIF89a"), Err(Refusal::NotThisFormat));
        assert_eq!(webp(&file(&[part(b"ICCP", b"x")])), Err(Refusal::Unknown));
        assert_eq!(webp(&file(&[header(0), exif(1)])), Err(Refusal::NoPicture));
        assert_eq!(
            webp(&file(&[header(0), part(b"ALPH", b"only")])),
            Err(Refusal::NoPicture)
        );
        let mut empty_frame = vec![0; 16];
        empty_frame.extend(part(b"ALPH", b"only"));
        assert_eq!(
            webp(&file(&[header(2), part(b"ANMF", &empty_frame)])),
            Err(Refusal::NoPicture)
        );
        assert_eq!(
            webp(&file(&[part(b"VP8X", &[0; 9]), part(b"VP8 ", b"p")])),
            Err(Refusal::Unknown)
        );
        // Each cut of a good file is refused or gives a clean file.
        let input = full(6);
        for cut in 0..input.len() {
            if let Ok(out) = webp(&input[..cut]) {
                assert!(webp_clean(&out), "cut at {cut}");
            }
        }
        // The length in the header says more than the file has.
        let good = file(&[part(b"VP8 ", b"picture")]);
        assert_eq!(webp(&good[..good.len() - 2]), Err(Refusal::Cut));
    }

    #[test]
    fn webp_with_one_byte_changed_is_refused_or_clean() {
        let input = full(6);
        for at in 0..input.len() {
            for value in [0x00, 0x01, 0x7F, 0xFF, input[at] ^ 0x20] {
                let mut changed = input.clone();
                changed[at] = value;
                if let Ok(out) = webp(&changed) {
                    assert!(webp_clean(&out), "byte {at} = {value}");
                    assert_eq!(webp(&out).as_ref(), Ok(&out));
                    assert!(out.len() <= changed.len());
                }
            }
        }
    }

    #[test]
    fn the_check_refuses_each_thing_the_rule_forbids() {
        let good = file(&[header(0x10), part(b"ALPH", b"a"), part(b"VP8 ", b"p")]);
        assert!(!webp_clean(&good)); // reserved bytes in the header
        let clean = webp(&good).unwrap();
        assert!(webp_clean(&clean));
        let bad = |parts: &[Vec<u8>]| !webp_clean(&file(parts));
        let plain = part(b"VP8X", &[0, 0, 0, 0, 1, 0, 0, 1, 0, 0]);
        assert!(bad(&[
            plain.clone(),
            part(b"VP8 ", b"pp"),
            part(b"XMP ", b"xx")
        ]));
        assert!(bad(&[plain.clone(), part(b"VP8 ", b"pp"), exif(6)]));
        assert!(bad(&[
            part(b"VP8X", &[0x04, 0, 0, 0, 1, 0, 0, 1, 0, 0]),
            part(b"VP8 ", b"pp")
        ]));
        assert!(bad(&[part(b"VP8 ", b"pp"), part(b"VP8 ", b"pp")]));
        assert!(bad(&[plain.clone(), moving_frame(&part(b"XMP ", b"xx"))]));
        // A byte after an odd length that is not zero.
        let mut padded = file(&[part(b"VP8 ", b"odd")]);
        *padded.last_mut().unwrap() = b'P';
        assert!(!webp_clean(&padded));
        // Bytes after the length in the header.
        let mut longer = clean.clone();
        longer.push(0);
        assert!(!webp_clean(&longer));
    }

    #[test]
    fn webp_takes_the_orientation_of_the_first_exif_chunk() {
        let picture = part(b"VP8 ", b"pp");
        let one = webp(&file(&[header(HAS_EXIF), picture.clone(), exif(6)])).unwrap();
        let two = webp(&file(&[header(HAS_EXIF), picture, exif(6), exif(3)])).unwrap();
        assert_eq!(two, one);
        assert!(webp_clean(&two));
    }

    #[test]
    fn the_check_reads_each_part_of_the_rule() {
        let plain = part(b"VP8X", &[0, 0, 0, 0, 1, 0, 0, 1, 0, 0]);
        let with_exif = part(b"VP8X", &[HAS_EXIF, 0, 0, 0, 1, 0, 0, 1, 0, 0]);
        let picture = part(b"VP8 ", b"pp");
        let orientation = |value: u8| {
            let mut tiff = ORIENTATION_BLOCK[TIFF_AT..].to_vec();
            tiff[ORIENTATION_AT - TIFF_AT] = value;
            tiff
        };
        let good = file(&[
            with_exif.clone(),
            picture.clone(),
            part(b"EXIF", &orientation(6)),
        ]);
        assert!(webp_clean(&good));
        // Each of the two names in the header, alone.
        for at in [0, 8] {
            let mut renamed = good.clone();
            renamed[at] = b'X';
            assert!(!webp_clean(&renamed), "name at {at}");
        }
        // An even length has no byte after it; an odd length of 5 has one.
        assert!(webp_clean(&file(std::slice::from_ref(&picture))));
        let mut padded = file(&[part(b"VP8 ", b"fiver")]);
        assert!(webp_clean(&padded));
        *padded.last_mut().unwrap() = b'P';
        assert!(!webp_clean(&padded));
        let bad = |parts: &[Vec<u8>]| !webp_clean(&file(parts));
        // A first chunk that is not `VP8X`, and a `VP8X` of another length.
        assert!(bad(&[part(b"ICCP", &[0; 10]), picture.clone()]));
        assert!(bad(&[part(b"VP8X", &[0; 12]), picture.clone()]));
        // The EXIF flag without the chunk, and two chunks without the flag.
        assert!(bad(&[with_exif.clone(), picture.clone()]));
        let chunk = part(b"EXIF", &orientation(6));
        assert!(bad(&[
            plain.clone(),
            picture.clone(),
            chunk.clone(),
            chunk.clone()
        ]));
        // The orientation chunk with a value that needs no chunk, and one
        // with a good value and one other byte.
        assert!(bad(&[
            with_exif.clone(),
            picture.clone(),
            part(b"EXIF", &orientation(1))
        ]));
        let mut other = orientation(6);
        other[0] ^= 0x01;
        assert!(bad(&[with_exif, picture, part(b"EXIF", &other)]));
        // A frame with good flags and a chunk that is not a picture.
        let frame = |extra: &[u8]| {
            let mut data = vec![0; 16];
            data.extend(part(b"VP8 ", b"lossy"));
            data.extend_from_slice(extra);
            part(b"ANMF", &data)
        };
        assert!(!bad(&[plain.clone(), frame(b"")]));
        assert!(bad(&[plain, frame(&part(b"XMP ", b"xx"))]));
    }
}
