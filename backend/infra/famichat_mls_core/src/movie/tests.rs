//! Movies made by hand, part by part: a video track, a sound track and a
//! GPS track (timed metadata) whose chunks sit between the others in one
//! mdat, with the place, the make and an XMP block in other parts.

use super::*;

fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    put(&mut out, kind, body).unwrap();
    out
}

fn full(version_flags: u32, rest: &[u8]) -> Vec<u8> {
    let mut v = version_flags.to_be_bytes().to_vec();
    v.extend_from_slice(rest);
    v
}

fn cat(parts: &[Vec<u8>]) -> Vec<u8> {
    parts.concat()
}

const VIDEO_A: &[u8] = b"VIDEO-SAMPLE-ONE";
const VIDEO_B: &[u8] = b"VIDEO-SAMPLE-TWO!";
const SOUND: &[u8] = b"SOUND-SAMPLE";
const GPS: &[u8] = b"GPS +35.6586+139.7454 SERIAL C333";

/// A track: handler, sample sizes, chunk offsets (one sample per chunk).
fn trak(handler: &[u8; 4], sizes: &[u32], offsets: &[u32], dref_flags: u32) -> Vec<u8> {
    let tkhd = bx(b"tkhd", &full(0, &[0xAA; 80]));
    let mdhd = bx(b"mdhd", &full(0, &[0xBB; 20]));
    let mut hdlr_body = full(0, b"mhlr");
    hdlr_body.extend_from_slice(handler);
    hdlr_body.extend_from_slice(&[0u8; 12]);
    hdlr_body.extend_from_slice(b"GoPro AVC encoder\0");
    let hdlr = bx(b"hdlr", &hdlr_body);
    let mut entry = vec![0u8; 78];
    if handler == b"vide" {
        // The encoder name of a visual sample entry.
        entry
            .get_mut(42..59)
            .unwrap()
            .copy_from_slice(b"\x10GoPro H.264 ACME");
        // The vendor ("appl" on an iPhone).
        entry.get_mut(12..16).unwrap().copy_from_slice(b"appl");
    }
    let stsd_entry = bx(b"avc1", &entry);
    let stsd = bx(b"stsd", &cat(&[full(0, &1u32.to_be_bytes()), stsd_entry]));
    let stts = bx(b"stts", &full(0, &[0, 0, 0, 0]));
    let stsc = bx(
        b"stsc",
        &full(
            0,
            &cat(&[
                1u32.to_be_bytes().to_vec(),
                1u32.to_be_bytes().to_vec(),
                1u32.to_be_bytes().to_vec(),
                1u32.to_be_bytes().to_vec(),
            ]),
        ),
    );
    let mut stsz_body = full(0, &0u32.to_be_bytes());
    stsz_body.extend_from_slice(&u32::try_from(sizes.len()).unwrap().to_be_bytes());
    for s in sizes {
        stsz_body.extend_from_slice(&s.to_be_bytes());
    }
    let stsz = bx(b"stsz", &stsz_body);
    let mut stco_body = full(0, &u32::try_from(offsets.len()).unwrap().to_be_bytes());
    for o in offsets {
        stco_body.extend_from_slice(&o.to_be_bytes());
    }
    let stco = bx(b"stco", &stco_body);
    let stbl = bx(b"stbl", &cat(&[stsd, stts, stsc, stsz, stco]));
    let url = bx(b"url ", &full(dref_flags, &[]));
    let dinf = bx(
        b"dinf",
        &bx(b"dref", &cat(&[full(0, &1u32.to_be_bytes()), url])),
    );
    let vmhd = bx(b"vmhd", &full(1, &[0; 8]));
    let minf = bx(b"minf", &cat(&[vmhd, dinf, stbl]));
    let mdia = bx(b"mdia", &cat(&[mdhd, hdlr, minf]));
    let udta = bx(b"udta", &bx(b"name", b"Track of ACME"));
    bx(b"trak", &cat(&[tkhd, mdia, udta]))
}

/// ftyp, free, mdat (video A, GPS, sound, video B), moov at the end, uuid.
fn phone_movie(dref_flags: u32) -> Vec<u8> {
    let ftyp = bx(b"ftyp", b"qt  \0\0\0\0qt  ");
    let free = bx(b"free", b"ACME phone");
    let data = cat(&[
        VIDEO_A.to_vec(),
        GPS.to_vec(),
        SOUND.to_vec(),
        VIDEO_B.to_vec(),
    ]);
    let mdat = bx(b"mdat", &data);
    let base = u32::try_from(ftyp.len() + free.len() + 8).unwrap();
    let len = |b: &[u8]| u32::try_from(b.len()).unwrap();
    let a = base;
    let g = a + len(VIDEO_A);
    let s = g + len(GPS);
    let b = s + len(SOUND);
    let video = trak(b"vide", &[len(VIDEO_A), len(VIDEO_B)], &[a, b], dref_flags);
    let gps = trak(b"meta", &[len(GPS)], &[g], 1);
    let sound = trak(b"soun", &[len(SOUND)], &[s], 1);
    let place = bx(
        b"udta",
        &bx(b"\xa9xyz", b"\0\x11\x15\xc7+35.6586+139.7454/"),
    );
    let keys = bx(b"meta", &bx(b"keys", b"com.apple.quicktime.make Apple"));
    let mvhd = bx(b"mvhd", &full(0, &[0xCC; 96]));
    let moov = bx(b"moov", &cat(&[mvhd, video, gps, sound, place, keys]));
    let uuid = bx(b"uuid", b"<x:xmpmeta> Creator ACME");
    cat(&[ftyp, free, mdat, moov, uuid])
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

fn top_kinds(bytes: &[u8]) -> Vec<[u8; 4]> {
    parts(bytes, 0, bytes.len())
        .unwrap()
        .iter()
        .map(|p| p.kind)
        .collect()
}

/// The bytes at each chunk offset of each kept track, read back through
/// the new tables (as a player reads them).
fn samples(bytes: &[u8]) -> Vec<Vec<u8>> {
    let top = parts(bytes, 0, bytes.len()).unwrap();
    let moov = find(&top, b"moov").unwrap();
    let mut out = Vec::new();
    for t in parts(bytes, moov.body, moov.end)
        .unwrap()
        .iter()
        .filter(|p| &p.kind == b"trak")
    {
        let mdia = parts(bytes, t.body, t.end).unwrap();
        let mdia = find(&mdia, b"mdia").unwrap();
        let m = parts(bytes, mdia.body, mdia.end).unwrap();
        let minf = find(&m, b"minf").unwrap();
        let mi = parts(bytes, minf.body, minf.end).unwrap();
        let stbl = find(&mi, b"stbl").unwrap();
        let st = parts(bytes, stbl.body, stbl.end).unwrap();
        let (co, wide) = match find(&st, b"stco") {
            Some(p) => (p, false),
            None => (find(&st, b"co64").unwrap(), true),
        };
        let n = be32(bytes, co.body + 4).unwrap() as usize;
        let lengths = chunk_lengths(bytes, &st, n).unwrap();
        for (i, len) in lengths.into_iter().enumerate() {
            let at = if wide {
                be64(bytes, co.body + 8 + 8 * i).unwrap() as usize
            } else {
                be32(bytes, co.body + 8 + 4 * i).unwrap() as usize
            };
            out.push(bytes[at..at + len as usize].to_vec());
        }
    }
    out
}

// req: ATT-06
#[test]
fn a_movie_keeps_its_video_and_sound_samples_and_loses_every_other_part() {
    let input = phone_movie(1);
    let out = movie(&input).unwrap();
    assert_eq!(top_kinds(&out), vec![*b"ftyp", *b"moov", *b"mdat"]);
    assert_eq!(
        samples(&out),
        vec![VIDEO_A.to_vec(), VIDEO_B.to_vec(), SOUND.to_vec()],
        "each kept sample, byte for byte, where the new table says"
    );
    for planted in [
        &b"+35.6586"[..],
        b"SERIAL",
        b"Apple",
        b"xmpmeta",
        b"ACME",
        b"appl",
        b"GoPro",
    ] {
        assert!(
            !contains(&out, planted),
            "{}",
            String::from_utf8_lossy(planted)
        );
    }
    // tkhd: the times are 0; the matrix and the rest stay (the movie stays
    // upright).
    let tkhd = out.windows(4).position(|w| w == b"tkhd").unwrap() + 4;
    assert_eq!(out[tkhd..tkhd + 12], [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    assert_eq!(out[tkhd + 12..tkhd + 84], [0xAA; 72]);
}

// req: ATT-06
#[test]
fn a_small_movie_keeps_32_bit_offsets_and_the_64_bit_form_plays_the_same() {
    let input = phone_movie(1);
    let narrow = movie(&input).unwrap();
    assert!(contains(&narrow, b"stco") && !contains(&narrow, b"co64"));
    let wide = written(&input, true).unwrap().unwrap();
    assert!(contains(&wide, b"co64") && !contains(&wide, b"stco"));
    assert_eq!(top_kinds(&wide), vec![*b"ftyp", *b"moov", *b"mdat"]);
    assert_eq!(samples(&wide), samples(&narrow));
}

// req: ATT-06
#[test]
fn a_second_pass_changes_nothing() {
    let once = movie(&phone_movie(1)).unwrap();
    assert_eq!(movie(&once).unwrap(), once);
}

// req: ATT-06
#[test]
fn refuses_what_it_cannot_make_clean() {
    // Samples in another file.
    assert_eq!(movie(&phone_movie(0)), Err(Refusal::CannotRemove));
    // Fragmented.
    let mut fragmented = phone_movie(1);
    fragmented.extend(bx(b"moof", b"x"));
    assert_eq!(movie(&fragmented), Err(Refusal::CannotRemove));
    // Not a movie.
    assert_eq!(movie(b"\xff\xd8\xff\xe0"), Err(Refusal::Cut));
    assert_eq!(movie(&bx(b"free", b"")), Err(Refusal::NotThisFormat));
    // A chunk that points outside mdat.
    let mut input = phone_movie(1);
    let at = input.windows(4).position(|w| w == b"stco").unwrap() + 12;
    input[at..at + 4].copy_from_slice(&0u32.to_be_bytes());
    assert_eq!(movie(&input), Err(Refusal::Cut));
}

// req: ATT-06
#[test]
fn every_cut_and_every_one_byte_change_is_refused_or_clean() {
    let input = phone_movie(1);
    for at in 0..input.len() {
        let _ = movie(&input[..at]);
        for value in [0u8, 1, 0x7f, 0xff] {
            let mut changed = input.clone();
            changed[at] = value;
            if let Ok(out) = movie(&changed) {
                assert_eq!(top_kinds(&out), vec![*b"ftyp", *b"moov", *b"mdat"]);
                assert!(!contains(&out, b"+35.6586"));
                assert!(!contains(&out, b"xmpmeta"));
                assert_eq!(movie(&out).as_ref(), Ok(&out));
            }
        }
    }
}
