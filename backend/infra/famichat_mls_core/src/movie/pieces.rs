//! Remove the metadata of a movie that is still being made (video loop
//! V7): the display copy of a movie leaves the sender in pieces while its
//! encoder runs, so the receiver plays it after the first piece.
//!
//! Such a movie is a fragmented MP4: `ftyp`, then `moov` (the tracks, no
//! samples), then pairs of `moof` (where the samples of the next seconds
//! are) and `mdat` (the samples). A piece is a run of whole top-level
//! parts, given in order to `Pieces::piece`, which gives the same piece
//! without metadata:
//!
//! - `ftyp` as it is;
//! - `moov` with only `mvhd`, the video and sound tracks and `mvex`. The
//!   times become 0, handler names become empty, the vendor and encoder
//!   name of a video sample entry become zeros (the rules of `movie`).
//!   With a length given, `mvhd` and a new `mehd` say how long the whole
//!   movie is, so a player shows its length from the first piece;
//! - each `moof` with its `mdat`: every sample byte for byte, but a video
//!   sample without its user data units (sei.rs). The sample sizes and the
//!   data offsets in `moof` are written again;
//! - every other top-level part is dropped (`mfra`, `free`, `sidx`).
//!
//! Refused: a second `moov`, a `moof` before `moov` or without its `mdat`,
//! samples that are not found from the start of their `moof`, sample runs
//! that are not one after the other in `mdat`, and any length that points
//! past its part.

use super::{
    be32, find, parts, put, sample_nal, sei, self_contained, slice, stsd_without_names,
    without_name, without_times, Part,
};
use crate::metadata::Refusal;

/// The state between the pieces of one movie.
#[derive(Debug)]
pub struct Pieces {
    /// The length of the whole movie in milliseconds, or 0 when not known.
    duration_ms: u32,
    /// The video track with H.264 or HEVC samples: its id and unit walk.
    video: Option<(u32, sei::Nal)>,
    /// True once `moov` came.
    started: bool,
}

fn add(a: usize, b: usize) -> Result<usize, Refusal> {
    a.checked_add(b).ok_or(Refusal::Cut)
}

fn word(bytes: &[u8], at: usize) -> Result<u32, Refusal> {
    be32(bytes, at).ok_or(Refusal::Cut)
}

fn set_word(bytes: &mut [u8], at: usize, value: u32) -> Result<(), Refusal> {
    bytes
        .get_mut(at..add(at, 4)?)
        .ok_or(Refusal::Cut)?
        .copy_from_slice(&value.to_be_bytes());
    Ok(())
}

impl Pieces {
    /// A new movie of `duration_ms` milliseconds (0: not known).
    #[must_use]
    pub fn new(duration_ms: u32) -> Self {
        Self {
            duration_ms,
            video: None,
            started: false,
        }
    }

    /// The next piece without metadata.
    ///
    /// # Errors
    ///
    /// A `Refusal` when the piece breaks a rule of this module. The movie
    /// then cannot go on: the caller sends no more pieces.
    pub fn piece(&mut self, bytes: &[u8]) -> Result<Vec<u8>, Refusal> {
        let top = parts(bytes, 0, bytes.len())?;
        let mut out = Vec::with_capacity(bytes.len());
        let mut list = top.iter().peekable();
        while let Some(part) = list.next() {
            match &part.kind {
                b"ftyp" if !self.started => {
                    out.extend_from_slice(slice(bytes, part.start, part.end)?);
                }
                b"moov" if !self.started => {
                    self.moov(bytes, part, &mut out)?;
                    self.started = true;
                }
                b"moof" if self.started => {
                    let mdat = list
                        .next_if(|next| &next.kind == b"mdat")
                        .ok_or(Refusal::Unknown)?;
                    self.fragment(bytes, part, mdat, &mut out)?;
                }
                b"ftyp" | b"moov" | b"moof" | b"mdat" => return Err(Refusal::Unknown),
                _ => {}
            }
        }
        Ok(out)
    }

    fn moov(&mut self, bytes: &[u8], moov: &Part, out: &mut Vec<u8>) -> Result<(), Refusal> {
        let children = parts(bytes, moov.body, moov.end)?;
        let mut body = Vec::new();

        // mvhd: times 0; the whole length when it is known.
        let mvhd = find(&children, b"mvhd").ok_or(Refusal::Unknown)?;
        let mut mvhd_body = without_times(bytes, mvhd)?;
        let wide = mvhd_body.first() == Some(&1);
        let scale_at = if wide { 20 } else { 12 };
        let scale = u64::from(word(&mvhd_body, scale_at)?);
        let length = u64::from(self.duration_ms)
            .checked_mul(scale)
            .map(|n| n.div_euclid(1000))
            .ok_or(Refusal::Cut)?;
        if length > 0 {
            let at = add(scale_at, 4)?;
            if wide {
                mvhd_body
                    .get_mut(at..add(at, 8)?)
                    .ok_or(Refusal::Cut)?
                    .copy_from_slice(&length.to_be_bytes());
            } else {
                set_word(
                    &mut mvhd_body,
                    at,
                    u32::try_from(length).map_err(|_| Refusal::Cut)?,
                )?;
            }
        }
        put(&mut body, b"mvhd", &mvhd_body)?;

        let mut kept = Vec::new();
        for trak in children.iter().filter(|p| &p.kind == b"trak") {
            if let Some(id) = self.trak(bytes, trak, &mut body)? {
                kept.push(id);
            }
        }

        // mvex: the whole length, then the defaults of each kept track.
        let mvex = find(&children, b"mvex").ok_or(Refusal::Unknown)?;
        let mut mvex_body = Vec::new();
        if length > 0 {
            let mut mehd = vec![1u8, 0, 0, 0];
            mehd.extend_from_slice(&length.to_be_bytes());
            put(&mut mvex_body, b"mehd", &mehd)?;
        }
        for trex in parts(bytes, mvex.body, mvex.end)? {
            if &trex.kind == b"trex" && kept.contains(&word(bytes, add(trex.body, 4)?)?) {
                mvex_body.extend_from_slice(slice(bytes, trex.start, trex.end)?);
            }
        }
        put(&mut body, b"mvex", &mvex_body)?;
        put(out, b"moov", &body)
    }

    /// One video or sound track written again into `out`; its id. None for
    /// any other track.
    fn trak(
        &mut self,
        bytes: &[u8],
        trak: &Part,
        out: &mut Vec<u8>,
    ) -> Result<Option<u32>, Refusal> {
        let children = parts(bytes, trak.body, trak.end)?;
        let tkhd = find(&children, b"tkhd").ok_or(Refusal::Unknown)?;
        let tkhd_body = without_times(bytes, tkhd)?;
        let id_at = if tkhd_body.first() == Some(&1) {
            20
        } else {
            12
        };
        let id = word(&tkhd_body, id_at)?;
        let mdia = find(&children, b"mdia").ok_or(Refusal::Unknown)?;
        let mdia_parts = parts(bytes, mdia.body, mdia.end)?;
        let hdlr = find(&mdia_parts, b"hdlr").ok_or(Refusal::Unknown)?;
        let (hdlr_body, handler) = without_name(bytes, hdlr)?;
        let video = &handler == b"vide";
        if !video && &handler != b"soun" {
            return Ok(None);
        }
        let minf = find(&mdia_parts, b"minf").ok_or(Refusal::Unknown)?;
        let minf_parts = parts(bytes, minf.body, minf.end)?;
        if !self_contained(bytes, &minf_parts)? {
            return Err(Refusal::CannotRemove);
        }
        let stbl = find(&minf_parts, b"stbl").ok_or(Refusal::Unknown)?;
        let stbl_parts = parts(bytes, stbl.body, stbl.end)?;
        if video {
            if let Some(nal) = sample_nal(bytes, &stbl_parts)? {
                self.video = Some((id, nal));
            }
        }

        let mut stbl_body = Vec::new();
        for p in &stbl_parts {
            match &p.kind {
                b"stsd" => put(
                    &mut stbl_body,
                    b"stsd",
                    &stsd_without_names(bytes, p, video)?,
                )?,
                b"stts" | b"stsc" | b"stsz" | b"stco" | b"co64" | b"stss" | b"ctts" | b"sgpd"
                | b"sbgp" => stbl_body.extend_from_slice(slice(bytes, p.start, p.end)?),
                _ => {}
            }
        }
        let mut minf_body = Vec::new();
        for p in &minf_parts {
            match &p.kind {
                b"stbl" => put(&mut minf_body, b"stbl", &stbl_body)?,
                b"vmhd" | b"smhd" | b"dinf" => {
                    minf_body.extend_from_slice(slice(bytes, p.start, p.end)?);
                }
                _ => {}
            }
        }
        let mdhd = find(&mdia_parts, b"mdhd").ok_or(Refusal::Unknown)?;
        let mut mdia_body = Vec::new();
        put(&mut mdia_body, b"mdhd", &without_times(bytes, mdhd)?)?;
        put(&mut mdia_body, b"hdlr", &hdlr_body)?;
        put(&mut mdia_body, b"minf", &minf_body)?;

        let mut body = Vec::new();
        put(&mut body, b"tkhd", &tkhd_body)?;
        if let Some(edts) = find(&children, b"edts") {
            body.extend_from_slice(slice(bytes, edts.start, edts.end)?);
        }
        put(&mut body, b"mdia", &mdia_body)?;
        put(out, b"trak", &body)?;
        Ok(Some(id))
    }

    /// A `moof` and its `mdat` written again: the same samples, a video
    /// sample without its user data units.
    fn fragment(
        &self,
        bytes: &[u8],
        moof: &Part,
        mdat: &Part,
        out: &mut Vec<u8>,
    ) -> Result<(), Refusal> {
        // The moof keeps its length: only sizes and offsets change in it.
        let mut head = slice(bytes, moof.start, moof.end)?.to_vec();
        let in_head = |at: usize| at.checked_sub(moof.start).ok_or(Refusal::Cut);
        let mut samples = Vec::new();
        let mut expect = mdat.body;
        for traf in parts(bytes, moof.body, moof.end)? {
            if &traf.kind != b"traf" {
                continue;
            }
            let inside = parts(bytes, traf.body, traf.end)?;
            let tfhd = find(&inside, b"tfhd").ok_or(Refusal::Unknown)?;
            let flags = word(bytes, tfhd.body)? & 0x00ff_ffff;
            // Offsets must count from the start of the moof (0x020000) and
            // not from a place given in the file (0x000001).
            if flags & 0x1 != 0 || flags & 0x02_0000 == 0 {
                return Err(Refusal::CannotRemove);
            }
            let track = word(bytes, add(tfhd.body, 4)?)?;
            let mut at = add(tfhd.body, 8)?;
            for flag in [0x2, 0x8] {
                if flags & flag != 0 {
                    at = add(at, 4)?;
                }
            }
            let default_size = if flags & 0x10 == 0 {
                None
            } else {
                Some(word(bytes, at)?)
            };
            let nal = self.video.filter(|(id, _)| *id == track).map(|(_, n)| n);

            for trun in inside.iter().filter(|p| &p.kind == b"trun") {
                let flags = word(bytes, trun.body)? & 0x00ff_ffff;
                let count = word(bytes, add(trun.body, 4)?)?;
                if flags & 0x1 == 0 {
                    return Err(Refusal::CannotRemove);
                }
                let offset_at = add(trun.body, 8)?;
                let start = add(
                    moof.start,
                    usize::try_from(word(bytes, offset_at)?).map_err(|_| Refusal::Cut)?,
                )?;
                if start != expect {
                    return Err(Refusal::CannotRemove);
                }
                let new_offset = add(add(head.len(), 8)?, samples.len())?;
                set_word(
                    &mut head,
                    in_head(offset_at)?,
                    u32::try_from(new_offset).map_err(|_| Refusal::Cut)?,
                )?;
                // Each entry: duration (0x100), size (0x200), flags (0x400),
                // time offset (0x800), 4 bytes each, those that are there.
                let sized = flags & 0x200 != 0;
                let size_at = if flags & 0x100 == 0 { 0 } else { 4 };
                let step = [0x100, 0x200, 0x400, 0x800]
                    .iter()
                    .filter(|f| flags & **f != 0)
                    .count()
                    .checked_mul(4)
                    .ok_or(Refusal::Cut)?;
                let mut entry = add(offset_at, if flags & 0x4 == 0 { 4 } else { 8 })?;
                let mut at = start;
                for _ in 0..count {
                    let size = if sized {
                        if add(entry, step)? > trun.end {
                            return Err(Refusal::Cut);
                        }
                        word(bytes, add(entry, size_at)?)?
                    } else {
                        default_size.filter(|n| *n > 0).ok_or(Refusal::Unknown)?
                    };
                    let end = add(at, size as usize)?;
                    if end > mdat.end {
                        return Err(Refusal::Cut);
                    }
                    let sample = slice(bytes, at, end)?;
                    let before = samples.len();
                    match nal {
                        Some(nal) => {
                            for range in sei::kept(sample, nal)? {
                                samples.extend_from_slice(sample.get(range).ok_or(Refusal::Cut)?);
                            }
                        }
                        None => samples.extend_from_slice(sample),
                    }
                    let new = samples.len().checked_sub(before).ok_or(Refusal::Cut)?;
                    if new != size as usize {
                        if !sized {
                            return Err(Refusal::CannotRemove);
                        }
                        set_word(
                            &mut head,
                            in_head(add(entry, size_at)?)?,
                            u32::try_from(new).map_err(|_| Refusal::Cut)?,
                        )?;
                    }
                    at = end;
                    entry = add(entry, step)?;
                }
                expect = at;
            }
        }
        out.extend_from_slice(&head);
        put(out, b"mdat", &samples)
    }
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    clippy::cast_possible_truncation,
    reason = "test code: a panic is a failed test"
)]
mod tests {
    use super::*;

    fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = ((body.len() + 8) as u32).to_be_bytes().to_vec();
        out.extend_from_slice(kind);
        out.extend_from_slice(body);
        out
    }

    fn cat(list: &[Vec<u8>]) -> Vec<u8> {
        list.concat()
    }

    // A unit with a 4-byte length.
    fn unit(body: &[u8]) -> Vec<u8> {
        cat(&[(body.len() as u32).to_be_bytes().to_vec(), body.to_vec()])
    }

    // An H.264 SEI unit with x264's settings as user data (type 5).
    fn user_data() -> Vec<u8> {
        let text = b"0123456789abcdefx264 - core 164 PLANTED";
        unit(&cat(&[
            vec![6, 5, text.len() as u8],
            text.to_vec(),
            vec![0x80],
        ]))
    }

    fn trak(id: u32, handler: &[u8; 4], entry: Vec<u8>) -> Vec<u8> {
        let mut tkhd = vec![0u8; 84];
        tkhd[4..12].fill(0xaa); // times
        tkhd[12..16].copy_from_slice(&id.to_be_bytes());
        let mut mdhd = vec![0u8; 24];
        mdhd[4..12].fill(0xbb);
        let hdlr = cat(&[
            vec![0; 8],
            handler.to_vec(),
            vec![0; 12],
            b"PLANTED handler\0".to_vec(),
        ]);
        let stsd = bx(b"stsd", &cat(&[vec![0, 0, 0, 0, 0, 0, 0, 1], entry]));
        let stbl = bx(
            b"stbl",
            &cat(&[stsd, bx(b"stts", &[0; 8]), bx(b"PLNT", b"PLANTED")]),
        );
        let minf = bx(b"minf", &cat(&[bx(b"vmhd", &[0; 12]), stbl]));
        let mdia = bx(
            b"mdia",
            &cat(&[bx(b"mdhd", &mdhd), bx(b"hdlr", &hdlr), minf]),
        );
        bx(
            b"trak",
            &cat(&[bx(b"tkhd", &tkhd), bx(b"udta", b"PLANTED place"), mdia]),
        )
    }

    fn avc1() -> Vec<u8> {
        let mut fixed = vec![0u8; 78];
        fixed[12..16].copy_from_slice(b"appl");
        fixed[42..58].copy_from_slice(b"\x0fPLANTED encoder");
        // avcC: version, profile, compatibility, level, 0xff (4-byte lengths).
        bx(
            b"avc1",
            &cat(&[fixed, bx(b"avcC", &[1, 100, 0, 31, 0xff, 0xe0, 0])]),
        )
    }

    fn init() -> Vec<u8> {
        let mut mvhd = vec![0u8; 100];
        mvhd[4..12].fill(0xcc);
        mvhd[12..16].copy_from_slice(&1000u32.to_be_bytes());
        let trex = |id: u32| {
            bx(
                b"trex",
                &cat(&[vec![0; 4], id.to_be_bytes().to_vec(), vec![0; 16]]),
            )
        };
        let moov = bx(
            b"moov",
            &cat(&[
                bx(b"mvhd", &mvhd),
                trak(1, b"vide", avc1()),
                trak(2, b"soun", bx(b"mp4a", &[0; 28])),
                trak(3, b"meta", bx(b"mebx", &[0; 8])),
                bx(b"udta", b"PLANTED +35.6586"),
                bx(b"mvex", &cat(&[trex(1), trex(2), trex(3)])),
            ]),
        );
        cat(&[bx(b"ftyp", b"isom\0\0\0\0isom"), moov])
    }

    // A moof with one traf per (track, samples) and its mdat.
    fn fragment(runs: &[(u32, Vec<Vec<u8>>)]) -> Vec<u8> {
        let traf = |track: u32, sizes: &[usize], offset: u32| {
            let tfhd = bx(
                b"tfhd",
                &cat(&[vec![0, 2, 0, 0], track.to_be_bytes().to_vec()]),
            );
            let mut trun = vec![0, 0, 2, 1];
            trun.extend_from_slice(&(sizes.len() as u32).to_be_bytes());
            trun.extend_from_slice(&offset.to_be_bytes());
            for size in sizes {
                trun.extend_from_slice(&(*size as u32).to_be_bytes());
            }
            bx(b"traf", &cat(&[tfhd, bx(b"trun", &trun)]))
        };
        let sizes: Vec<Vec<usize>> = runs
            .iter()
            .map(|(_, s)| s.iter().map(Vec::len).collect())
            .collect();
        let moof_len = 8
            + 16
            + runs
                .iter()
                .zip(&sizes)
                .map(|((t, _), s)| traf(*t, s, 0).len())
                .sum::<usize>();
        let mut at = moof_len + 8;
        let mut trafs = Vec::new();
        for ((track, samples), s) in runs.iter().zip(&sizes) {
            trafs.push(traf(*track, s, at as u32));
            at += samples.iter().map(Vec::len).sum::<usize>();
        }
        let moof = bx(
            b"moof",
            &cat(&[bx(b"mfhd", &[0, 0, 0, 0, 0, 0, 0, 1]), cat(&trafs)]),
        );
        assert_eq!(moof.len(), moof_len);
        let data: Vec<u8> = runs.iter().flat_map(|(_, s)| s.concat()).collect();
        cat(&[moof, bx(b"mdat", &data)])
    }

    fn text(bytes: &[u8]) -> String {
        bytes.iter().map(|b| char::from(*b)).collect()
    }

    // req: ATT-12
    #[test]
    fn the_first_piece_keeps_the_tracks_and_loses_names_times_and_other_tracks() {
        let mut pieces = Pieces::new(30_000);
        let out = pieces.piece(&init()).unwrap();
        let seen = text(&out);
        assert!(!seen.contains("PLANTED"), "{seen}");
        assert!(!seen.contains("appl"));
        assert!(!out
            .windows(4)
            .any(|w| w == [0xaa; 4] || w == [0xbb; 4] || w == [0xcc; 4]));
        assert!(!seen.contains("mebx"));
        assert!(seen.contains("avc1") && seen.contains("mp4a"));
        // The whole length: 30 s at 1000 units a second, in mvhd and mehd.
        let top = parts(&out, 0, out.len()).unwrap();
        let moov = parts(&out, top[1].body, top[1].end).unwrap();
        assert_eq!(be32(&out, moov[0].body + 16), Some(30_000));
        let mvex = parts(&out, moov[3].body, moov[3].end).unwrap();
        let kinds: Vec<_> = mvex.iter().map(|p| p.kind).collect();
        assert_eq!(kinds, [*b"mehd", *b"trex", *b"trex"]);
        assert_eq!(be32(&out, mvex[0].body + 8), Some(30_000));
        // Control: without a length, mvhd says 0 and there is no mehd.
        let plain = Pieces::new(0).piece(&init()).unwrap();
        assert!(!text(&plain).contains("mehd"));
    }

    // req: ATT-12
    #[test]
    fn a_later_piece_keeps_each_sample_and_loses_the_user_data_units() {
        let picture = unit(&[0x65, 1, 2, 3, 4, 5]);
        let sound = vec![vec![9u8; 7], vec![8u8; 5]];
        let video = vec![cat(&[user_data(), picture.clone()]), picture.clone()];
        let piece = fragment(&[(1, video), (2, sound.clone())]);
        let mut pieces = Pieces::new(0);
        pieces.piece(&init()).unwrap();
        let out = pieces
            .piece(&cat(&[piece.clone(), bx(b"mfra", b"PLANTED")]))
            .unwrap();
        assert!(!text(&out).contains("x264"));
        assert!(!text(&out).contains("PLANTED"));
        // The same piece made with the clean samples from the start.
        let clean = fragment(&[(1, vec![picture.clone(), picture]), (2, sound)]);
        assert_eq!(out, clean);
        // Control: a movie whose video is not H.264 keeps every byte.
        let mut other = Pieces::new(0);
        let mut vp9 = init();
        let at = vp9.windows(4).position(|w| w == b"avc1").unwrap();
        vp9[at..at + 4].copy_from_slice(b"vp09");
        other.piece(&vp9).unwrap();
        assert_eq!(other.piece(&piece).unwrap(), piece);
    }

    // req: ATT-12
    #[test]
    fn pieces_out_of_order_or_cut_are_refused_and_never_panic() {
        let piece = fragment(&[(1, vec![unit(&[0x65, 1])]), (2, vec![vec![7u8; 3]])]);
        assert!(Pieces::new(0).piece(&piece).is_err(), "moof before moov");
        let mut twice = Pieces::new(0);
        twice.piece(&init()).unwrap();
        assert!(twice.piece(&init()).is_err(), "a second moov");
        let mut alone = Pieces::new(0);
        alone.piece(&init()).unwrap();
        let moof_len = be32(&piece, 0).unwrap() as usize;
        assert!(
            alone.piece(&piece[..moof_len]).is_err(),
            "moof without mdat"
        );
        // Every cut and every changed byte: an answer, no panic.
        let whole = cat(&[init(), piece]);
        for cut in 0..whole.len() {
            let _ = Pieces::new(1).piece(&whole[..cut]);
        }
        for at in 0..whole.len() {
            for bit in [1u8, 0x80] {
                let mut changed = whole.clone();
                changed[at] ^= bit;
                let _ = Pieces::new(1).piece(&changed);
            }
        }
    }
}
