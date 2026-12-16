//! GIF without its metadata (media round M8). See `gif`.

use super::Refusal;

const IMAGE: u8 = 0x2C;
const EXTENSION: u8 = 0x21;
const TRAILER: u8 = 0x3B;
/// The extension that gives the time and the transparent colour of the
/// next picture.
const CONTROL: u8 = 0xF9;
/// The extension of an application.
const APPLICATION: u8 = 0xFF;
/// The applications whose extension says how many times the animation
/// plays.
const LOOPS: [&[u8; 11]; 2] = [b"NETSCAPE2.0", b"ANIMEXTS1.0"];
/// The application whose extension is a colour profile.
const PROFILE: &[u8; 11] = b"ICCRGBG1012";

/// The length of a colour table whose size field is in `packed`, or 0
/// when `packed` says there is none.
fn table(packed: u8) -> usize {
    if packed & 0x80 == 0 {
        0
    } else {
        3_usize << (u32::from(packed & 0x07).saturating_add(1))
    }
}

/// Where the data blocks that start at `at` end: after the block of
/// length zero.
fn blocks_end(input: &[u8], mut at: usize) -> Result<usize, Refusal> {
    loop {
        let length = usize::from(*input.get(at).ok_or(Refusal::Cut)?);
        at = at
            .checked_add(1)
            .and_then(|a| a.checked_add(length))
            .ok_or(Refusal::Cut)?;
        if length == 0 {
            return Ok(at);
        }
    }
}

/// What `gif` does with the application extension whose data blocks start
/// at `at` (the block of 11 bytes that names the application). `end` is
/// after its last block.
fn application(input: &[u8], at: usize, end: usize, out: &mut Vec<u8>) {
    let name = input.get(at.saturating_add(1)..at.saturating_add(12));
    if input.get(at) != Some(&11) {
        return;
    }
    if name == Some(&PROFILE[..]) {
        out.extend_from_slice(&[EXTENSION, APPLICATION]);
        out.extend_from_slice(input.get(at..end).unwrap_or(&[]));
    } else if LOOPS.iter().any(|known| name == Some(&known[..])) {
        // Only the block that gives the number of times: 3, 1, low, high.
        let count = input.get(at.saturating_add(12)..at.saturating_add(16));
        if let Some(&[3, 1, low, high]) = count {
            out.extend_from_slice(&[EXTENSION, APPLICATION]);
            out.extend_from_slice(input.get(at..at.saturating_add(12)).unwrap_or(&[]));
            out.extend_from_slice(&[3, 1, low, high, 0]);
        }
    }
}

/// A GIF made again from the parts that draw it, each copied byte for
/// byte: the header, the screen and its colours, each picture with its
/// colours and data, the control extension before a picture (time,
/// transparent colour), the number of times an animation plays and a
/// colour profile. It drops comments, text extensions (no browser draws
/// them), every other application extension (XMP is one) and anything
/// after the end. Like the browsers, it takes a byte that starts no part
/// as the end of the file. The result always has the end byte, so it is
/// at most one byte longer than the file.
pub fn gif(input: &[u8]) -> Result<Vec<u8>, Refusal> {
    if !matches!(input.get(..6), Some(b"GIF87a" | b"GIF89a")) {
        return Err(Refusal::NotThisFormat);
    }
    let packed = *input.get(10).ok_or(Refusal::Cut)?;
    let mut at = 13_usize.saturating_add(table(packed));
    let mut out = Vec::with_capacity(input.len().saturating_add(1));
    out.extend_from_slice(input.get(..at).ok_or(Refusal::Cut)?);
    let mut pictures = false;
    loop {
        match input.get(at).copied() {
            Some(IMAGE) => {
                let packed = *input.get(at.saturating_add(9)).ok_or(Refusal::Cut)?;
                // The descriptor (10), the colours, the code size (1).
                let data = at.saturating_add(11).saturating_add(table(packed));
                let end = blocks_end(input, data)?;
                out.extend_from_slice(input.get(at..end).ok_or(Refusal::Cut)?);
                pictures = true;
                at = end;
            }
            Some(EXTENSION) => {
                let label = *input.get(at.saturating_add(1)).ok_or(Refusal::Cut)?;
                let start = at.saturating_add(2);
                let end = blocks_end(input, start)?;
                let all = input.get(at..end).ok_or(Refusal::Cut)?;
                match label {
                    // 4 bytes in one block, then the block of length zero.
                    CONTROL if all.len() == 8 && all.get(2) == Some(&4) => {
                        out.extend_from_slice(all);
                    }
                    APPLICATION => application(input, start, end, &mut out),
                    _ => {}
                }
                at = end;
            }
            // The end byte, the end of the file, or a byte that starts no
            // part: the browsers show the pictures before it.
            _ => break,
        }
    }
    if !pictures {
        return Err(Refusal::NoPicture);
    }
    out.push(TRAILER);
    Ok(out)
}

/// True when `out` has only what `gif` may keep. It is the check that
/// tests and the fuzzer use on the output of `gif`, written apart from it,
/// on the rule only: header, screen, colours; then pictures, control
/// extensions of 4 bytes, loop extensions of one count block and colour
/// profile extensions; then the end byte as the last byte.
pub fn gif_clean(out: &[u8]) -> bool {
    let whole = || -> Option<bool> {
        if !matches!(out.get(..6)?, b"GIF87a" | b"GIF89a") {
            return Some(false);
        }
        let mut at = 13_usize.checked_add(table(*out.get(10)?))?;
        let mut pictures = false;
        loop {
            match *out.get(at)? {
                TRAILER => return Some(pictures && at.checked_add(1)? == out.len()),
                IMAGE => {
                    let colours = table(*out.get(at.checked_add(9)?)?);
                    at = blocks_end(out, at.checked_add(11)?.checked_add(colours)?).ok()?;
                    pictures = true;
                }
                EXTENSION => {
                    let label = *out.get(at.checked_add(1)?)?;
                    let start = at.checked_add(2)?;
                    let end = blocks_end(out, start).ok()?;
                    let body = out.get(start..end)?;
                    let ok = match label {
                        CONTROL => body.len() == 6 && body.first() == Some(&4),
                        APPLICATION => {
                            let name = body.get(1..12)?;
                            body.first() == Some(&11)
                                && (name == PROFILE
                                    || (LOOPS.iter().any(|known| name == &known[..])
                                        && body.len() == 17
                                        && body.get(12..14)? == &[3_u8, 1][..]))
                        }
                        _ => false,
                    };
                    if !ok {
                        return Some(false);
                    }
                    at = end;
                }
                _ => return Some(false),
            }
        }
    };
    whole().unwrap_or(false)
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

    fn head() -> Vec<u8> {
        // 2 x 2, a table of 2 colours.
        let mut out = b"GIF89a\x02\0\x02\0\x80\0\0".to_vec();
        out.extend_from_slice(&[0, 0, 0, 255, 255, 255]);
        out
    }

    fn picture() -> Vec<u8> {
        // No colours of its own; code size 2; two data blocks.
        let mut out = vec![IMAGE, 0, 0, 0, 0, 2, 0, 2, 0, 0, 2];
        out.extend_from_slice(&[2, 0x4C, 0x01, 1, 0x00, 0]);
        out
    }

    fn picture_with_colours() -> Vec<u8> {
        let mut out = vec![IMAGE, 0, 0, 0, 0, 2, 0, 2, 0, 0x80];
        out.extend_from_slice(&[9, 9, 9, 8, 8, 8]);
        out.extend_from_slice(&[2, 1, 0x44, 0]);
        out
    }

    fn control() -> Vec<u8> {
        vec![EXTENSION, CONTROL, 4, 0x04, 12, 0, 0, 0]
    }

    fn extension(label: u8, blocks: &[&[u8]]) -> Vec<u8> {
        let mut out = vec![EXTENSION, label];
        for block in blocks {
            out.push(u8::try_from(block.len()).unwrap());
            out.extend_from_slice(block);
        }
        out.push(0);
        out
    }

    fn loops() -> Vec<u8> {
        extension(APPLICATION, &[b"NETSCAPE2.0", &[1, 5, 0]])
    }

    fn full() -> Vec<u8> {
        [
            head(),
            extension(APPLICATION, &[b"NETSCAPE2.0", &[2, 0, 0, 1, 0], &[1, 5, 0]]),
            extension(0xFE, &[b"PLANTED comment"]),
            extension(APPLICATION, &[b"XMP DataXMP", b"PLANTED Creator"]),
            extension(APPLICATION, &[b"ICCRGBG1012", b"profile"]),
            control(),
            picture(),
            extension(0x01, &[&[0; 12], b"PLANTED text"]),
            control(),
            picture_with_colours(),
            extension(0x77, &[b"PLANTED unknown"]),
            vec![TRAILER],
            b"PLANTED after the end".to_vec(),
        ]
        .concat()
    }

    fn has(bytes: &[u8], word: &[u8]) -> bool {
        bytes.windows(word.len()).any(|w| w == word)
    }

    #[test]
    fn gif_keeps_the_pictures_and_drops_the_rest() {
        let out = gif(&full()).unwrap();
        let expected = [
            head(),
            extension(APPLICATION, &[b"ICCRGBG1012", b"profile"]),
            control(),
            picture(),
            control(),
            picture_with_colours(),
            vec![TRAILER],
        ]
        .concat();
        assert_eq!(out, expected);
        assert!(gif_clean(&out));
        assert!(!has(&out, b"PLANTED"));
        assert_eq!(gif(&out).unwrap(), out);
    }

    #[test]
    fn gif_keeps_the_number_of_times_an_animation_plays() {
        for name in LOOPS {
            let input = [
                head(),
                extension(APPLICATION, &[name, &[1, 5, 0], b"PLANTED"]),
                picture(),
                vec![TRAILER],
            ]
            .concat();
            let out = gif(&input).unwrap();
            let expected = [
                head(),
                extension(APPLICATION, &[name, &[1, 5, 0]]),
                picture(),
                vec![TRAILER],
            ]
            .concat();
            assert_eq!(out, expected);
            assert!(gif_clean(&out));
        }
        assert_eq!(loops().len(), 19);
    }

    #[test]
    fn gif_ends_where_the_browsers_end() {
        // No end byte, and a byte that starts no part: the pictures before
        // it are the file.
        let whole = [head(), picture(), vec![TRAILER]].concat();
        assert_eq!(gif(&[head(), picture()].concat()).unwrap(), whole);
        assert_eq!(
            gif(&[head(), picture(), b"\0PLANTED".to_vec()].concat()).unwrap(),
            whole
        );
        // GIF87a is taken too.
        let mut old = whole.clone();
        old[4] = b'7';
        assert_eq!(gif(&old).unwrap(), old);
    }

    #[test]
    fn gif_refuses_what_is_not_a_picture() {
        assert_eq!(gif(b"GIF88a"), Err(Refusal::NotThisFormat));
        assert_eq!(gif(b"RIFF"), Err(Refusal::NotThisFormat));
        assert_eq!(gif(b"GIF89a"), Err(Refusal::Cut));
        assert_eq!(gif(&head()), Err(Refusal::NoPicture));
        assert_eq!(
            gif(&[head(), control(), vec![TRAILER]].concat()),
            Err(Refusal::NoPicture)
        );
        let input = full();
        let end = input.len() - b"PLANTED after the end".len();
        for cut in 0..end {
            if let Ok(out) = gif(&input[..cut]) {
                assert!(gif_clean(&out), "cut at {cut}");
            }
        }
        // A cut inside a picture is refused.
        let one = [head(), picture()].concat();
        assert_eq!(gif(&one[..one.len() - 2]), Err(Refusal::Cut));
    }

    #[test]
    fn gif_with_one_byte_changed_is_refused_or_clean() {
        let input = full();
        for at in 0..input.len() {
            for value in [0x00, 0x01, 0x21, 0x2C, 0x3B, 0xFF, input[at] ^ 0x80] {
                let mut changed = input.clone();
                changed[at] = value;
                if let Ok(out) = gif(&changed) {
                    assert!(gif_clean(&out), "byte {at} = {value}");
                    assert_eq!(gif(&out).as_ref(), Ok(&out));
                    assert!(out.len() <= changed.len() + 1);
                }
            }
        }
    }

    #[test]
    fn gif_drops_another_application_that_has_the_form_of_a_loop_count() {
        let input = [
            head(),
            extension(APPLICATION, &[b"XMP DataXMP", &[1, 5, 0]]),
            picture(),
            vec![TRAILER],
        ]
        .concat();
        let out = gif(&input).unwrap();
        assert_eq!(out, [head(), picture(), vec![TRAILER]].concat());
    }

    #[test]
    fn the_check_refuses_each_thing_the_rule_forbids() {
        let bad = |parts: &[Vec<u8>]| !gif_clean(&parts.concat());
        let end = || vec![TRAILER];
        assert!(!bad(&[head(), loops(), control(), picture(), end()]));
        assert!(bad(&[head(), picture()]));
        assert!(bad(&[head(), end()]));
        assert!(bad(&[head(), picture(), end(), vec![0]]));
        assert!(bad(&[head(), extension(0xFE, &[b"c"]), picture(), end()]));
        assert!(bad(&[head(), extension(0x01, &[b"t"]), picture(), end()]));
        assert!(bad(&[
            head(),
            extension(APPLICATION, &[b"XMP DataXMP", b"x"]),
            picture(),
            end()
        ]));
        assert!(bad(&[
            head(),
            extension(APPLICATION, &[b"NETSCAPE2.0", &[1, 0, 0], b"more"]),
            picture(),
            end()
        ]));
        assert!(bad(&[
            head(),
            extension(CONTROL, &[&[0; 4], b"more"]),
            picture(),
            end()
        ]));
        // Another application with blocks of the form of a loop count.
        assert!(bad(&[
            head(),
            extension(APPLICATION, &[b"XMP DataXMP", &[1, 5, 0]]),
            picture(),
            end()
        ]));
    }
}
