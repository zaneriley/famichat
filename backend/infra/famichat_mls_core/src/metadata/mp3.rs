//! MP3 without its metadata (media round M10). See `mp3`.

use super::Refusal;

/// Bit rates in kbit/s for each bit rate index from 1 to 14.
const RATES: [[u16; 14]; 5] = [
    // MPEG 1, layer I, II, III
    [
        32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448,
    ],
    [
        32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384,
    ],
    [
        32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320,
    ],
    // MPEG 2 and 2.5, layer I, then layers II and III
    [
        32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256,
    ],
    [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
];

/// The length in bytes of the sound frame whose 4-byte header is at `at`,
/// or `None` when no frame header is there (or one whose length the header
/// does not give: the "free" bit rate).
fn frame_len(input: &[u8], at: usize) -> Option<usize> {
    let head: [u8; 4] = input.get(at..at.checked_add(4)?)?.try_into().ok()?;
    if head[0] != 0xFF || head[1] & 0xE0 != 0xE0 {
        return None;
    }
    // 3: MPEG 1, 2: MPEG 2, 0: MPEG 2.5.
    let version = (head[1] >> 3) & 0x03;
    // 3: layer I, 2: layer II, 1: layer III.
    let layer = (head[1] >> 1) & 0x03;
    let rate_index = usize::from(head[2] >> 4);
    let hertz_index = (head[2] >> 2) & 0x03;
    let padding = usize::from((head[2] >> 1) & 0x01);
    // Bit rate index 0 ("free") and 15 are not in `RATES`: no length below.
    if version == 1 || layer == 0 {
        return None;
    }
    let row = match (version, layer) {
        (3, 3) => 0,
        (3, 2) => 1,
        (3, _) => 2,
        (_, 3) => 3,
        _ => 4,
    };
    let rate = usize::from(*RATES.get(row)?.get(rate_index.checked_sub(1)?)?);
    let hertz: usize = match (version, hertz_index) {
        (3, 0) => 44_100,
        (3, 1) => 48_000,
        (3, 2) => 32_000,
        (2, 0) => 22_050,
        (2, 1) => 24_000,
        (2, 2) => 16_000,
        (0, 0) => 11_025,
        (0, 1) => 12_000,
        (0, 2) => 8_000,
        _ => return None,
    };
    let bits = rate.checked_mul(1000)?;
    let length = match (version, layer) {
        (_, 3) => bits
            .checked_mul(12)?
            .checked_div(hertz)?
            .checked_add(padding)?
            .checked_mul(4)?,
        (3, _) | (_, 2) => bits
            .checked_mul(144)?
            .checked_div(hertz)?
            .checked_add(padding)?,
        _ => bits
            .checked_mul(72)?
            .checked_div(hertz)?
            .checked_add(padding)?,
    };
    Some(length)
}

/// The length of the ID3v2 tag at `at` (header, data, and footer when the
/// header says one is there), or `None` when no such tag starts there.
/// The size field of an ID3v2 header or footer: 7 bits in each byte.
fn id3_size(field: &[u8]) -> Option<usize> {
    let mut size = 0_usize;
    for byte in field {
        if byte & 0x80 != 0 {
            return None;
        }
        size = size.checked_mul(128)?.checked_add(usize::from(*byte))?;
    }
    Some(size)
}

fn id3v2_len(input: &[u8], at: usize) -> Option<usize> {
    let head = input.get(at..at.checked_add(10)?)?;
    if head.get(..3)? != b"ID3" {
        return None;
    }
    let size = id3_size(head.get(6..10)?)?;
    let footer = if head.get(5)? & 0x10 != 0 { 10 } else { 0 };
    size.checked_add(10)?.checked_add(footer)
}

/// The APE tag that ends at `end`: where it starts, or `None`. Its last
/// 32 bytes give its length; it has 32 bytes more before it when a flag
/// says so.
fn ape_start(input: &[u8], end: usize) -> Option<usize> {
    let footer = input.get(end.checked_sub(32)?..end)?;
    if footer.get(..8)? != b"APETAGEX" {
        return None;
    }
    let four = |at: usize| -> Option<u32> {
        Some(u32::from_le_bytes(
            footer.get(at..at.checked_add(4)?)?.try_into().ok()?,
        ))
    };
    let size = usize::try_from(four(12)?).ok()?;
    let header = if four(20)? & 0x8000_0000 != 0 { 32 } else { 0 };
    end.checked_sub(size)?.checked_sub(header)
}

/// The Lyrics3 version 2 tag that ends at `end`: where it starts, or
/// `None`. Its last 15 bytes are its length in 6 digits and `LYRICS200`.
fn lyrics_start(input: &[u8], end: usize) -> Option<usize> {
    let tail = input.get(end.checked_sub(15)?..end)?;
    if tail.get(6..)? != b"LYRICS200" {
        return None;
    }
    let mut size = 0_usize;
    for digit in tail.get(..6)? {
        if !digit.is_ascii_digit() {
            return None;
        }
        size = size
            .checked_mul(10)?
            .checked_add(usize::from(digit.wrapping_sub(b'0')))?;
    }
    let start = end.checked_sub(15)?.checked_sub(size)?;
    (input.get(start..start.checked_add(11)?)? == b"LYRICSBEGIN").then_some(start)
}

/// Where a tag that ends at `end` can start, for each kind of tag that
/// writers put after the sound: ID3v1 (128 bytes), its longer form
/// (227 bytes before it), APE, Lyrics3 and ID3v2 with a footer. More than
/// one can fit by chance (the name of an APE tag has `TAG` in it), so
/// the caller tries each.
fn tags_before(input: &[u8], end: usize) -> [Option<usize>; 5] {
    let starts_with = |length: usize, name: &[u8]| -> Option<usize> {
        let start = end.checked_sub(length)?;
        (input.get(start..start.checked_add(name.len())?)? == name).then_some(start)
    };
    let id3v2 = || -> Option<usize> {
        // An ID3v2 tag put after the sound has a footer: `3DI`, then the
        // same fields as the header.
        let foot = input.get(end.checked_sub(10)?..end)?;
        if foot.get(..3)? != b"3DI" {
            return None;
        }
        let size = id3_size(foot.get(6..10)?)?;
        end.checked_sub(size.checked_add(20)?)
    };
    [
        starts_with(128, b"TAG"),
        starts_with(227, b"TAG+"),
        ape_start(input, end),
        lyrics_start(input, end),
        id3v2(),
    ]
}

/// True when the bytes from `from` to the end are tags and zero bytes
/// only, one after the other. It walks back from the end; where a tag
/// and a zero both fit, it tries each way, and each place only once.
fn only_tags_and_zeros(input: &[u8], from: usize) -> bool {
    let mut seen = vec![false; input.len().saturating_sub(from).saturating_add(1)];
    let mut todo = vec![input.len()];
    while let Some(end) = todo.pop() {
        if end == from {
            return true;
        }
        let Some(mark) = end.checked_sub(from).and_then(|i| seen.get_mut(i)) else {
            continue;
        };
        if core::mem::replace(mark, true) {
            continue;
        }
        if input.get(end.saturating_sub(1)) == Some(&0) {
            todo.push(end.saturating_sub(1));
        }
        todo.extend(
            tags_before(input, end)
                .into_iter()
                .flatten()
                .filter(|before| (from..end).contains(before)),
        );
    }
    false
}

/// The sound frames of an MP3 (or MP2) file, byte for byte, and nothing
/// else. It drops the tags before the sound (ID3v2, with its text,
/// pictures and place) and after it (ID3v1, APE, Lyrics3, ID3v2), and
/// zero bytes between them (padding that some encoders and recorders
/// write). The sound must be whole frames, one after the other; the last
/// one can be cut by the end of the file (a recording that stopped), and
/// its bytes stay. What comes after the last whole frame must be those
/// tags and zeros to the last byte: anything else is refused, because it
/// could hold a tag that this module does not know. The first frame can
/// be the encoder's index of the file (its name and version, the number
/// of frames): players need it for the length and for jumps, so it stays.
pub fn mp3(input: &[u8]) -> Result<Vec<u8>, Refusal> {
    let mut start = 0_usize;
    while let Some(length) = id3v2_len(input, start) {
        start = start.checked_add(length).ok_or(Refusal::Cut)?;
    }
    while input.get(start) == Some(&0) {
        start = start.saturating_add(1);
    }
    let mut at = start;
    while let Some(length) = frame_len(input, at) {
        let next = at.checked_add(length).ok_or(Refusal::Cut)?;
        if next > input.len() {
            // The file ends inside this frame: nothing can come after it.
            if at == start {
                return Err(Refusal::Cut);
            }
            return Ok(input.get(start..).ok_or(Refusal::Cut)?.to_vec());
        }
        at = next;
    }
    if at == start {
        return Err(Refusal::NotThisFormat);
    }
    // What comes after the last frame must be tags and zeros, to the last
    // byte.
    if !only_tags_and_zeros(input, at) {
        return Err(Refusal::Unknown);
    }
    Ok(input.get(start..at).ok_or(Refusal::Cut)?.to_vec())
}

/// True when `out` is sound frames from its first byte to its last: whole
/// ones, at least one, and then at most one that the end cuts. It is the
/// check that tests and the fuzzer use on the output of `mp3`.
pub fn mp3_clean(out: &[u8]) -> bool {
    let mut at = 0_usize;
    while let Some(length) = frame_len(out, at) {
        match at.checked_add(length) {
            Some(next) if next <= out.len() => at = next,
            Some(_) => return at > 0,
            None => return false,
        }
    }
    at == out.len() && !out.is_empty()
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

    /// A frame of MPEG 1 layer III, 32 kbit/s, 32 kHz: 144 bytes.
    fn frame(fill: u8) -> Vec<u8> {
        let mut out = vec![0xFF, 0xFB, 0x18, 0xC0];
        out.resize(144, fill);
        out
    }

    fn sound() -> Vec<u8> {
        [frame(1), frame(2), frame(3)].concat()
    }

    fn id3v2(text: &[u8], footer: bool) -> Vec<u8> {
        let mut out = b"ID3\x04\0".to_vec();
        out.push(if footer { 0x10 } else { 0 });
        let size = [
            0,
            0,
            u8::try_from(text.len() / 128).unwrap(),
            u8::try_from(text.len() % 128).unwrap(),
        ];
        out.extend_from_slice(&size);
        out.extend_from_slice(text);
        if footer {
            out.extend_from_slice(b"3DI\x04\0\x10");
            out.extend_from_slice(&size);
        }
        out
    }

    fn id3v1() -> Vec<u8> {
        let mut out = b"TAGPLANTED title".to_vec();
        out.resize(128, 0);
        out
    }

    fn longer_id3v1() -> Vec<u8> {
        let mut out = b"TAG+PLANTED long title".to_vec();
        out.resize(227, 0);
        out
    }

    fn ape(header: bool) -> Vec<u8> {
        let items = b"\x07\0\0\0\0\0\0\0Artist\0PLANTED".to_vec();
        let block = |flags: u32| {
            let mut out = b"APETAGEX".to_vec();
            out.extend_from_slice(&2000_u32.to_le_bytes());
            out.extend_from_slice(&u32::try_from(items.len() + 32).unwrap().to_le_bytes());
            out.extend_from_slice(&1_u32.to_le_bytes());
            out.extend_from_slice(&flags.to_le_bytes());
            out.extend_from_slice(&[0; 8]);
            out
        };
        let both = if header { 0x8000_0000 } else { 0 };
        let mut out = if header {
            block(both | 0x2000_0000)
        } else {
            Vec::new()
        };
        out.extend_from_slice(&items);
        out.extend(block(both));
        out
    }

    fn lyrics() -> Vec<u8> {
        let mut out = b"LYRICSBEGININD0000200PLANTED words".to_vec();
        let size = out.len();
        out.extend_from_slice(format!("{size:06}LYRICS200").as_bytes());
        out
    }

    fn has(bytes: &[u8], word: &[u8]) -> bool {
        bytes.windows(word.len()).any(|w| w == word)
    }

    // Peer review 2026-12-11, R2: files that every player plays.
    #[test]
    fn a_cut_last_frame_and_zero_padding_are_no_reason_to_refuse() {
        // A recording that stopped inside its last frame: its bytes stay.
        let cut = sound();
        let cut = &cut[..cut.len() - 40];
        assert_eq!(mp3(cut).unwrap(), cut);
        assert!(mp3_clean(cut));
        let tagged = [id3v2(b"PLANTED", false), cut.to_vec()].concat();
        assert_eq!(mp3(&tagged).unwrap(), cut);
        // Zeros before the sound, after it, and between the tags.
        let zeros = vec![0_u8; 700];
        for file in [
            [sound(), zeros.clone(), ape(true)].concat(),
            [sound(), ape(true), zeros.clone(), id3v1()].concat(),
            [sound(), id3v1(), zeros.clone()].concat(),
            [zeros.clone(), sound()].concat(),
            [sound(), zeros.clone()].concat(),
            [
                id3v2(b"PLANTED", false),
                zeros.clone(),
                sound(),
                zeros.clone(),
                id3v1(),
            ]
            .concat(),
            [
                sound(),
                zeros.clone(),
                ape(true),
                zeros.clone(),
                id3v1(),
                zeros,
            ]
            .concat(),
        ] {
            assert_eq!(mp3(&file), Ok(sound()), "{}", file.len());
        }
        // Zeros are no cover for other bytes.
        let hidden = [sound(), vec![0; 8], b"PLANTED".to_vec(), vec![0; 8]].concat();
        assert_eq!(mp3(&hidden), Err(Refusal::Unknown));
        // The check takes one cut frame at the end, and only there.
        assert!(!mp3_clean(&frame(1)[..100]));
        assert!(!mp3_clean(&[cut.to_vec(), frame(1)].concat()));
    }

    #[test]
    fn frame_lengths_are_the_lengths_the_format_gives() {
        // Version and layer, bit rate index, rate index, padding: length.
        let cases: [([u8; 4], usize); 7] = [
            ([0xFF, 0xFB, 0x90, 0x00], 417), // MPEG 1 III 128k 44.1k
            ([0xFF, 0xFB, 0x92, 0x00], 418), // with padding
            ([0xFF, 0xFD, 0x84, 0x00], 384), // MPEG 1 II 128k 48k
            ([0xFF, 0xFF, 0x14, 0x00], 32),  // MPEG 1 I 32k 48k
            ([0xFF, 0xF3, 0x80, 0x00], 208), // MPEG 2 III 64k 22.05k
            ([0xFF, 0xE3, 0x38, 0x00], 216), // MPEG 2.5 III 24k 8k
            ([0xFF, 0xF5, 0x80, 0x00], 417), // MPEG 2 II 64k 22.05k
        ];
        for (head, length) in cases {
            assert_eq!(frame_len(&head, 0), Some(length), "{head:02X?}");
        }
        for head in [
            [0xFF, 0xEB, 0x90, 0x00], // version 1 is not used
            [0xFF, 0xF9, 0x90, 0x00], // layer 0 is not used
            [0xFF, 0xFB, 0x00, 0x00], // free bit rate
            [0xFF, 0xFB, 0xF0, 0x00], // bit rate 15
            [0xFF, 0xFB, 0x9C, 0x00], // rate 3
            [0xFE, 0xFB, 0x90, 0x00],
            [0xFF, 0xDB, 0x90, 0x00],
        ] {
            assert_eq!(frame_len(&head, 0), None, "{head:02X?}");
        }
    }

    // Every header that gives a length: 3 versions, 3 layers, 14 bit
    // rates, 3 sample rates, with and without padding (756 headers). The
    // bit rates and the formulas are typed again here from the standard
    // (ISO/IEC 11172-3 and 13818-3), not read from the table above: a
    // mutation run of 2026-12-11 took 6 arms out of `frame_len` and the 7
    // cases above still passed.
    #[test]
    fn frame_lengths_for_every_version_layer_bit_rate_and_sample_rate() {
        const MPEG1: [[usize; 14]; 3] = [
            [
                32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448,
            ],
            [
                32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384,
            ],
            [
                32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320,
            ],
        ];
        const MPEG2: [[usize; 14]; 2] = [
            [
                32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256,
            ],
            [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
        ];
        // The version bits, and the three sample rates of that version.
        let versions: [(u8, [usize; 3]); 3] = [
            (3, [44_100, 48_000, 32_000]),
            (2, [22_050, 24_000, 16_000]),
            (0, [11_025, 12_000, 8_000]),
        ];
        let mut seen = 0;
        for (version, hertz) in versions {
            // Layer bits: 3 is layer I, 2 is layer II, 1 is layer III.
            for layer in [3_u8, 2, 1] {
                let number = usize::from(4 - layer);
                let rates = match (version, number) {
                    (3, n) => MPEG1[n - 1],
                    (_, 1) => MPEG2[0],
                    _ => MPEG2[1],
                };
                for (rate_at, kbit) in rates.into_iter().enumerate() {
                    for (hertz_at, hz) in hertz.into_iter().enumerate() {
                        for padding in [0_usize, 1] {
                            let want = match (version, number) {
                                (_, 1) => (12 * kbit * 1000 / hz + padding) * 4,
                                (3, _) | (_, 2) => 144 * kbit * 1000 / hz + padding,
                                _ => 72 * kbit * 1000 / hz + padding,
                            };
                            let head = [
                                0xFF,
                                0xE0 | version << 3 | layer << 1 | 1,
                                u8::try_from((rate_at + 1) << 4 | hertz_at << 2 | padding << 1)
                                    .unwrap(),
                                0x00,
                            ];
                            assert_eq!(frame_len(&head, 0), Some(want), "{head:02X?}");
                            seen += 1;
                        }
                    }
                }
            }
        }
        assert_eq!(seen, 756);
    }

    #[test]
    fn mp3_keeps_the_sound_and_drops_each_tag() {
        let tails: [Vec<u8>; 7] = [
            Vec::new(),
            id3v1(),
            [longer_id3v1(), id3v1()].concat(),
            [ape(true), id3v1()].concat(),
            [ape(false), id3v1()].concat(),
            [lyrics(), id3v1()].concat(),
            [ape(true), id3v2(b"PLANTED end", true)].concat(),
        ];
        let heads: [Vec<u8>; 3] = [
            Vec::new(),
            id3v2(b"PLANTED title", false),
            [id3v2(b"PLANTED one", true), id3v2(b"PLANTED two", false)].concat(),
        ];
        for head in &heads {
            for tail in &tails {
                let input = [head.clone(), sound(), tail.clone()].concat();
                let out = mp3(&input).unwrap();
                assert_eq!(out, sound());
                assert!(mp3_clean(&out));
                assert!(!has(&out, b"PLANTED"));
                assert_eq!(mp3(&out).unwrap(), out);
            }
        }
    }

    #[test]
    fn mp3_refuses_what_it_does_not_know() {
        assert_eq!(mp3(b"OggS and so on"), Err(Refusal::NotThisFormat));
        assert_eq!(
            mp3(&id3v2(b"only a tag", false)),
            Err(Refusal::NotThisFormat)
        );
        assert_eq!(mp3(&[]), Err(Refusal::NotThisFormat));
        // Bytes between or after the frames that are no tag.
        let unknown = [sound(), b"PLANTED".to_vec()].concat();
        assert_eq!(mp3(&unknown), Err(Refusal::Unknown));
        let between = [frame(1), b"PLANTED".to_vec(), frame(2)].concat();
        assert_eq!(mp3(&between), Err(Refusal::Unknown));
        let before = [b"PLANTED".to_vec(), sound()].concat();
        assert_eq!(mp3(&before), Err(Refusal::NotThisFormat));
        // The only frame is cut: no sound to keep.
        let one = frame(1);
        assert_eq!(mp3(&one[..one.len() - 1]), Err(Refusal::Cut));
        // A tag whose length points before the sound.
        let mut wrong = ape(false);
        let at = wrong.len() - 32 + 12;
        wrong[at..at + 4].copy_from_slice(&9000_u32.to_le_bytes());
        assert_eq!(mp3(&[sound(), wrong].concat()), Err(Refusal::Unknown));
        // An ID3v2 tag that says it is longer than the file.
        let mut long = id3v2(b"x", false);
        long[8] = 0x7F;
        assert_eq!(mp3(&[long, sound()].concat()), Err(Refusal::NotThisFormat));
    }

    #[test]
    fn mp3_with_one_byte_changed_is_refused_or_clean() {
        let input = [
            id3v2(b"PLANTED title", false),
            sound(),
            ape(true),
            lyrics(),
            longer_id3v1(),
            id3v1(),
        ]
        .concat();
        assert_eq!(mp3(&input).unwrap(), sound());
        for at in 0..input.len() {
            for value in [0x00, 0x01, 0x7F, 0xFF, input[at] ^ 0x10] {
                let mut changed = input.clone();
                changed[at] = value;
                if let Ok(out) = mp3(&changed) {
                    assert!(mp3_clean(&out), "byte {at} = {value}");
                    assert_eq!(mp3(&out).as_ref(), Ok(&out));
                    assert!(out.len() <= changed.len());
                }
            }
        }
        for cut in 0..input.len() {
            if let Ok(out) = mp3(&input[..cut]) {
                assert!(mp3_clean(&out), "cut at {cut}");
            }
        }
    }

    #[test]
    fn one_whole_frame_is_sound_and_a_long_tag_after_it_goes() {
        assert_eq!(mp3(&frame(1)), Ok(frame(1)));
        // A tag of more than 127 bytes with a footer, after the sound.
        let long = id3v2(&[b't'; 300], true);
        assert!(long.len() > 300);
        assert_eq!(mp3(&[sound(), long].concat()), Ok(sound()));
    }

    #[test]
    fn the_check_refuses_what_is_not_frames() {
        assert!(mp3_clean(&sound()));
        assert!(!mp3_clean(&[]));
        assert!(!mp3_clean(&[sound(), id3v1()].concat()));
        assert!(!mp3_clean(&[id3v2(b"t", false), sound()].concat()));
        assert!(mp3_clean(&sound()[..200]));
        assert!(!mp3_clean(&sound()[..100]));
    }
}
