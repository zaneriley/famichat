//! Remove the metadata of a movie (MP4, MOV, 3GP, M4A) before it is sealed
//! (media spec rule R2), keep every video and audio sample byte for byte
//! (rule R3), and put the index (`moov`) before the samples, so that a
//! player can start from the first bytes (video loop V2).
//!
//! The file is made again from the parts that play it:
//!
//! - `ftyp`, as it is;
//! - `moov` with only `mvhd` and the video and sound tracks. Each track
//!   keeps `tkhd` (with its matrix: the movie stays the right way up),
//!   `edts` and `mdia`. The times of `mvhd`, `tkhd` and `mdhd` become 0,
//!   handler names become empty, and the vendor and encoder name of a
//!   video sample entry become zeros;
//! - one `mdat` with only the chunks of the kept tracks, in their order in
//!   the file. The chunk offsets (`stco`, `co64`) are written again.
//!
//! Dropped: `udta` and `meta` everywhere (place, make, model, software,
//! serial numbers, dates), every other track (timed metadata such as a
//! GoPro's GPS track or an iPhone's `mebx` track, timecode, chapters) and
//! its samples, and every top-level part that is not `ftyp`, `moov` or
//! `mdat` (`free`, `wide`, `uuid` with XMP, anything after the end).
//!
//! Refused (the page then does not send the movie as it is): a fragmented
//! movie (`moof`), samples in another file (a data reference that is not
//! this file), a chunk outside `mdat`, chunks that overlap, and any length
//! that points past its part.
//!
//! Like `metadata`, this module is pure (scripts/lint/rust-decide-purity.sh).

#![deny(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic
)]

use crate::metadata::Refusal;

pub mod pieces;
mod sei;

/// One part (box) of the file: its type, where its body starts and ends.
#[derive(Clone, Copy, Debug)]
struct Part {
    kind: [u8; 4],
    /// Where the part starts (its size field).
    start: usize,
    /// Where its body starts (after the size and type, and a 64-bit size).
    body: usize,
    /// Where it ends.
    end: usize,
}

fn be32(bytes: &[u8], at: usize) -> Option<u32> {
    let end = at.checked_add(4)?;
    Some(u32::from_be_bytes(bytes.get(at..end)?.try_into().ok()?))
}

fn be64(bytes: &[u8], at: usize) -> Option<u64> {
    let end = at.checked_add(8)?;
    Some(u64::from_be_bytes(bytes.get(at..end)?.try_into().ok()?))
}

/// The parts between `start` and `end`, which must fill it exactly.
fn parts(bytes: &[u8], start: usize, end: usize) -> Result<Vec<Part>, Refusal> {
    let mut found = Vec::new();
    let mut at = start;
    while at < end {
        let size = be32(bytes, at).ok_or(Refusal::Cut)?;
        let kind: [u8; 4] = bytes
            .get(at.checked_add(4).ok_or(Refusal::Cut)?..at.checked_add(8).ok_or(Refusal::Cut)?)
            .ok_or(Refusal::Cut)?
            .try_into()
            .map_err(|_| Refusal::Cut)?;
        let (body, size) = match size {
            1 => {
                let large =
                    be64(bytes, at.checked_add(8).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)?;
                (
                    at.checked_add(16).ok_or(Refusal::Cut)?,
                    usize::try_from(large).map_err(|_| Refusal::Cut)?,
                )
            }
            0 => (
                at.checked_add(8).ok_or(Refusal::Cut)?,
                end.checked_sub(at).ok_or(Refusal::Cut)?,
            ),
            n => (at.checked_add(8).ok_or(Refusal::Cut)?, n as usize),
        };
        let part_end = at.checked_add(size).ok_or(Refusal::Cut)?;
        if size < body.checked_sub(at).ok_or(Refusal::Cut)? || part_end > end {
            return Err(Refusal::Cut);
        }
        found.push(Part {
            kind,
            start: at,
            body,
            end: part_end,
        });
        at = part_end;
    }
    Ok(found)
}

fn find<'p>(list: &'p [Part], kind: &[u8; 4]) -> Option<&'p Part> {
    list.iter().find(|p| &p.kind == kind)
}

/// A part written again: its type and new body.
fn put(out: &mut Vec<u8>, kind: &[u8; 4], body: &[u8]) -> Result<(), Refusal> {
    let size = body.len().checked_add(8).ok_or(Refusal::Cut)?;
    let size = u32::try_from(size).map_err(|_| Refusal::CannotRemove)?;
    out.extend_from_slice(&size.to_be_bytes());
    out.extend_from_slice(kind);
    out.extend_from_slice(body);
    Ok(())
}

fn slice(bytes: &[u8], from: usize, to: usize) -> Result<&[u8], Refusal> {
    bytes.get(from..to).ok_or(Refusal::Cut)
}

/// Sets `len` bytes at `at` of `body` to zero.
fn zero(body: &mut [u8], at: usize, len: usize) -> Result<(), Refusal> {
    let end = at.checked_add(len).ok_or(Refusal::Cut)?;
    body.get_mut(at..end).ok_or(Refusal::Cut)?.fill(0);
    Ok(())
}

/// The body of `mvhd`, `tkhd` or `mdhd` with its creation and change times
/// set to 0 (version 0: two 32-bit times; version 1: two 64-bit times).
fn without_times(bytes: &[u8], part: &Part) -> Result<Vec<u8>, Refusal> {
    let mut body = slice(bytes, part.body, part.end)?.to_vec();
    let version = *body.first().ok_or(Refusal::Cut)?;
    let len = match version {
        0 => 8,
        1 => 16,
        _ => return Err(Refusal::Unknown),
    };
    zero(&mut body, 4, len)?;
    Ok(body)
}

/// The body of a `hdlr` with its name made empty: version and flags, the
/// QuickTime component type, the handler type and 12 reserved bytes, then
/// one zero byte (an empty name).
fn without_name(bytes: &[u8], part: &Part) -> Result<(Vec<u8>, [u8; 4]), Refusal> {
    let fixed = part.body.checked_add(24).ok_or(Refusal::Cut)?;
    let mut body = slice(bytes, part.body, fixed)?.to_vec();
    zero(&mut body, 12, 12)?;
    body.push(0);
    let handler: [u8; 4] = body
        .get(8..12)
        .ok_or(Refusal::Cut)?
        .try_into()
        .map_err(|_| Refusal::Cut)?;
    Ok((body, handler))
}

/// The bytes of `sample` that `sei::kept` keeps.
fn kept_len(sample: &[u8], nal: sei::Nal) -> Result<u64, Refusal> {
    sei::kept(sample, nal)?
        .iter()
        .try_fold(0u64, |a, r| {
            a.checked_add(u64::try_from(r.end.checked_sub(r.start)?).ok()?)
        })
        .ok_or(Refusal::Cut)
}

/// How to walk the samples of a video track with one H.264 or HEVC sample
/// entry: its unit length size from `avcC` or `hvcC`. None for any other
/// coding (its samples are kept as they are).
fn sample_nal(bytes: &[u8], stbl: &[Part]) -> Result<Option<sei::Nal>, Refusal> {
    let stsd = find(stbl, b"stsd").ok_or(Refusal::Unknown)?;
    let entries = parts(
        bytes,
        stsd.body.checked_add(8).ok_or(Refusal::Cut)?,
        stsd.end,
    )?;
    let [entry] = entries.as_slice() else {
        return Ok(None);
    };
    let (codec, config, at) = match &entry.kind {
        b"avc1" | b"avc3" => (sei::Codec::Avc, b"avcC", 4usize),
        b"hvc1" | b"hev1" => (sei::Codec::Hevc, b"hvcC", 21usize),
        _ => return Ok(None),
    };
    // The children of a visual sample entry start after its 78 fixed bytes.
    let children = parts(
        bytes,
        entry.body.checked_add(78).ok_or(Refusal::Cut)?,
        entry.end,
    )?;
    let Some(config) = find(&children, config) else {
        return Ok(None);
    };
    let byte = *bytes
        .get(config.body.checked_add(at).ok_or(Refusal::Cut)?)
        .ok_or(Refusal::Cut)?;
    Ok(Some(sei::Nal {
        codec,
        length_size: usize::from(byte & 3).checked_add(1).ok_or(Refusal::Cut)?,
    }))
}

/// The sizes of the samples of one chunk.
enum Sizes {
    /// Every sample has this size (`stsz` with one size for all: PCM
    /// sound). No list: a 4-byte sample would cost an 8-byte entry.
    Same { size: u64, count: usize },
    /// The size of each sample.
    Each(Vec<u32>),
}

impl Sizes {
    fn total(&self) -> Option<u64> {
        match self {
            Sizes::Same { size, count } => size.checked_mul(u64::try_from(*count).ok()?),
            Sizes::Each(list) => list
                .iter()
                .try_fold(0u64, |a, b| a.checked_add(u64::from(*b))),
        }
    }

    fn each(&self) -> impl Iterator<Item = u64> + '_ {
        let (same, list): (_, &[u32]) = match self {
            Sizes::Same { size, count } => (Some((*size, *count)), &[]),
            Sizes::Each(list) => (None, list),
        };
        same.into_iter()
            .flat_map(|(size, count)| std::iter::repeat_n(size, count))
            .chain(list.iter().map(|size| u64::from(*size)))
    }
}

/// The length of each chunk of a track (the tests read chunks with it).
#[cfg(test)]
fn chunk_lengths(bytes: &[u8], stbl: &[Part], count: usize) -> Result<Vec<u64>, Refusal> {
    chunk_samples(bytes, stbl, count, bytes.len())?
        .iter()
        .map(|sizes| sizes.total().ok_or(Refusal::Cut))
        .collect()
}

/// The sizes of the samples of each chunk of a track, from `stsc`
/// (samples per chunk) and `stsz` (sample sizes).
fn chunk_samples(
    bytes: &[u8],
    stbl: &[Part],
    count: usize,
    file_len: usize,
) -> Result<Vec<Sizes>, Refusal> {
    let stsz = find(stbl, b"stsz").ok_or(Refusal::Unknown)?;
    let fixed = be32(bytes, stsz.body.checked_add(4).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)?;
    let samples =
        be32(bytes, stsz.body.checked_add(8).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)? as usize;
    // The claimed sample count is checked before any memory is taken for
    // it: the samples must fit in the file (one size for all), or their
    // sizes must fit in `stsz`. Without this, 449 bytes that claim 2^32
    // samples made this function take 8 bytes for each (4 GiB and more).
    let claimed = if fixed != 0 {
        (samples as u64).checked_mul(u64::from(fixed))
    } else {
        (samples as u64)
            .checked_mul(4)
            .and_then(|n| n.checked_add(12))
    }
    .ok_or(Refusal::Cut)?;
    let room = if fixed != 0 {
        file_len
    } else {
        stsz.end.checked_sub(stsz.body).ok_or(Refusal::Cut)?
    };
    if claimed > room as u64 {
        return Err(Refusal::Cut);
    }
    let size_of = |n: usize| -> Result<u32, Refusal> {
        let at = n
            .checked_mul(4)
            .and_then(|o| o.checked_add(stsz.body.checked_add(12)?))
            .ok_or(Refusal::Cut)?;
        if at.checked_add(4).ok_or(Refusal::Cut)? > stsz.end {
            return Err(Refusal::Cut);
        }
        be32(bytes, at).ok_or(Refusal::Cut)
    };
    let stsc = find(stbl, b"stsc").ok_or(Refusal::Unknown)?;
    let entries =
        be32(bytes, stsc.body.checked_add(4).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)? as usize;
    let entry = |i: usize| -> Result<(usize, usize), Refusal> {
        let at = i
            .checked_mul(12)
            .and_then(|o| o.checked_add(stsc.body.checked_add(8)?))
            .ok_or(Refusal::Cut)?;
        if at.checked_add(12).ok_or(Refusal::Cut)? > stsc.end {
            return Err(Refusal::Cut);
        }
        let first = be32(bytes, at).ok_or(Refusal::Cut)? as usize;
        let per = be32(bytes, at.checked_add(4).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)? as usize;
        Ok((first, per))
    };
    let mut lengths = Vec::with_capacity(count);
    let mut sample = 0usize;
    // The last stsc entry whose first chunk is at or before the chunk: the
    // entries before `taken`. It only moves forward, so each entry is read
    // once (reading them again for each chunk took chunks times entries
    // steps: seconds for a hostile file of 300 kB).
    let mut taken = 0usize;
    let mut per = None;
    for chunk in 1..=count {
        while taken < entries {
            let (first, n) = entry(taken)?;
            if first > chunk {
                break;
            }
            per = Some(n);
            taken = taken.checked_add(1).ok_or(Refusal::Cut)?;
        }
        let per = per.ok_or(Refusal::Unknown)?;
        let end = sample.checked_add(per).ok_or(Refusal::Cut)?;
        if end > samples {
            return Err(Refusal::Cut);
        }
        lengths.push(if fixed != 0 {
            Sizes::Same {
                size: u64::from(fixed),
                count: per,
            }
        } else {
            let mut sizes = Vec::with_capacity(per);
            for n in sample..end {
                sizes.push(size_of(n)?);
            }
            Sizes::Each(sizes)
        });
        sample = end;
    }
    if sample != samples {
        return Err(Refusal::Unknown);
    }
    Ok(lengths)
}

/// True when the data reference says "the samples are in this file".
fn self_contained(bytes: &[u8], minf: &[Part]) -> Result<bool, Refusal> {
    let Some(dinf) = find(minf, b"dinf") else {
        return Ok(true);
    };
    let dinf = parts(bytes, dinf.body, dinf.end)?;
    let Some(dref) = find(&dinf, b"dref") else {
        return Ok(true);
    };
    let entries = parts(
        bytes,
        dref.body.checked_add(8).ok_or(Refusal::Cut)?,
        dref.end,
    )?;
    for entry in entries {
        // Flag 1: the data is in this file.
        let flags = be32(bytes, entry.body).ok_or(Refusal::Cut)? & 0x00ff_ffff;
        if flags & 1 == 0 {
            return Ok(false);
        }
    }
    Ok(true)
}

/// The `stsd` body with the vendor (4 bytes at 20: "appl" on an iPhone) and
/// the encoder name (32 bytes at 50) of each visual sample entry set to
/// zeros, and an `hvcC` without its user data units.
fn stsd_without_names(bytes: &[u8], stsd: &Part, video: bool) -> Result<Vec<u8>, Refusal> {
    if !video {
        return Ok(slice(bytes, stsd.body, stsd.end)?.to_vec());
    }
    let head = stsd.body.checked_add(8).ok_or(Refusal::Cut)?;
    let mut body = slice(bytes, stsd.body, head)?.to_vec();
    for entry in parts(bytes, head, stsd.end)? {
        // The fixed part of a visual sample entry: size+type (8), 6
        // reserved, data reference (2), version, revision, vendor (4 at
        // 20), ..., the encoder name (32 at 50); 86 bytes in all.
        let fixed = entry.start.checked_add(86).ok_or(Refusal::Cut)?;
        if fixed > entry.end {
            return Err(Refusal::Cut);
        }
        let mut new = slice(bytes, entry.start, fixed)?.to_vec();
        zero(&mut new, 50, 32)?;
        zero(&mut new, 20, 4)?;
        // Its children: an `hvcC` loses its user data units (sei.rs); the
        // rest as it is. Children that do not read as parts stay as bytes.
        match parts(bytes, fixed, entry.end) {
            Ok(children) => {
                for child in children {
                    if &child.kind == b"hvcC" {
                        let clean =
                            sei::hvcc_without_user_data(slice(bytes, child.body, child.end)?)?;
                        put(&mut new, b"hvcC", &clean)?;
                    } else {
                        new.extend_from_slice(slice(bytes, child.start, child.end)?);
                    }
                }
            }
            Err(_) => new.extend_from_slice(slice(bytes, fixed, entry.end)?),
        }
        let size = u32::try_from(new.len()).map_err(|_| Refusal::Cut)?;
        new.get_mut(0..4)
            .ok_or(Refusal::Cut)?
            .copy_from_slice(&size.to_be_bytes());
        body.extend_from_slice(&new);
    }
    Ok(body)
}

/// What `moov` says about one kept track. Nothing of the samples is read
/// for it.
struct Kept {
    video: bool,
    children: Vec<Part>,
    mdia_parts: Vec<Part>,
    minf_parts: Vec<Part>,
    stbl_parts: Vec<Part>,
    hdlr_body: Vec<u8>,
    /// (old offset, old length, new length) of each chunk, in chunk order.
    chunks: Vec<(u64, u64, u64)>,
    /// The old sizes of the samples of each chunk (only for a track whose
    /// samples are walked: `cleaned`).
    per_chunk: Vec<Sizes>,
    /// For a video track whose samples lose their user data units
    /// (sei.rs): how to walk a sample, the number of the first sample of
    /// each chunk, the new size of each sample, and whether any changed.
    cleaned: Option<Cleaned>,
    /// Where the new offset table's first entry is, in the new `moov` body.
    table: usize,
}

struct Cleaned {
    nal: sei::Nal,
    first: Vec<usize>,
    sizes: Vec<u32>,
    changed: bool,
}

/// One kept track read from `moov` (the body of the file's `moov`, in a
/// file of `file_len` bytes), or None when the track is not video or sound.
fn survey(moov: &[u8], trak: &Part, file_len: usize) -> Result<Option<Kept>, Refusal> {
    let children = parts(moov, trak.body, trak.end)?;
    let mdia = find(&children, b"mdia").ok_or(Refusal::Unknown)?;
    let mdia_parts = parts(moov, mdia.body, mdia.end)?;
    let hdlr = find(&mdia_parts, b"hdlr").ok_or(Refusal::Unknown)?;
    let (hdlr_body, handler) = without_name(moov, hdlr)?;
    let video = &handler == b"vide";
    if !video && &handler != b"soun" {
        return Ok(None);
    }
    let minf = find(&mdia_parts, b"minf").ok_or(Refusal::Unknown)?;
    let minf_parts = parts(moov, minf.body, minf.end)?;
    if !self_contained(moov, &minf_parts)? {
        return Err(Refusal::CannotRemove);
    }
    let stbl = find(&minf_parts, b"stbl").ok_or(Refusal::Unknown)?;
    let stbl_parts = parts(moov, stbl.body, stbl.end)?;
    let (offsets, wide) = match (find(&stbl_parts, b"stco"), find(&stbl_parts, b"co64")) {
        (Some(p), None) => (p, false),
        (None, Some(p)) => (p, true),
        _ => return Err(Refusal::Unknown),
    };
    let count =
        be32(moov, offsets.body.checked_add(4).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)? as usize;
    let step = if wide { 8 } else { 4 };
    let table_end = count
        .checked_mul(step)
        .and_then(|n| n.checked_add(offsets.body.checked_add(8)?))
        .ok_or(Refusal::Cut)?;
    if table_end > offsets.end {
        return Err(Refusal::Cut);
    }
    let per_chunk = chunk_samples(moov, &stbl_parts, count, file_len)?;
    let mut chunks = Vec::with_capacity(count);
    for (i, sizes) in per_chunk.iter().enumerate() {
        let length = sizes.total().ok_or(Refusal::Cut)?;
        let at = i
            .checked_mul(step)
            .and_then(|n| n.checked_add(offsets.body.checked_add(8)?))
            .ok_or(Refusal::Cut)?;
        let offset = if wide {
            be64(moov, at)
        } else {
            be32(moov, at).map(u64::from)
        }
        .ok_or(Refusal::Cut)?;
        chunks.push((offset, length, length));
    }

    // A video track's samples lose their user data units (sei.rs): the
    // new sample sizes and chunk lengths come when the samples are read
    // (`Kept::size_chunk`).
    let nal = if video {
        sample_nal(moov, &stbl_parts)?
    } else {
        None
    };
    let cleaned = match nal {
        None => None,
        Some(nal) => {
            let mut first = Vec::with_capacity(count);
            let mut samples = 0usize;
            for sizes in &per_chunk {
                first.push(samples);
                samples = samples
                    .checked_add(sizes.each().count())
                    .ok_or(Refusal::Cut)?;
            }
            Some(Cleaned {
                nal,
                first,
                sizes: vec![0; samples],
                changed: false,
            })
        }
    };
    Ok(Some(Kept {
        video,
        children,
        mdia_parts,
        minf_parts,
        stbl_parts,
        hdlr_body,
        chunks,
        // The sample sizes are needed again only to walk the samples.
        per_chunk: if cleaned.is_some() {
            per_chunk
        } else {
            Vec::new()
        },
        cleaned,
        table: 0,
    }))
}

impl Kept {
    /// Reads the samples of chunk `c` of a track that loses user data
    /// units: the new size of each sample and of the chunk.
    fn size_chunk(&mut self, c: usize, chunk: &[u8]) -> Result<(), Refusal> {
        let Some(cleaned) = self.cleaned.as_mut() else {
            return Ok(());
        };
        let mut n = *cleaned.first.get(c).ok_or(Refusal::Cut)?;
        let mut at = 0usize;
        let mut total = 0u64;
        for size in self.per_chunk.get(c).ok_or(Refusal::Cut)?.each() {
            let end = at
                .checked_add(usize::try_from(size).map_err(|_| Refusal::Cut)?)
                .ok_or(Refusal::Cut)?;
            let kept = kept_len(slice(chunk, at, end)?, cleaned.nal)?;
            cleaned.changed |= kept != size;
            *cleaned.sizes.get_mut(n).ok_or(Refusal::Cut)? =
                u32::try_from(kept).map_err(|_| Refusal::Cut)?;
            total = total.checked_add(kept).ok_or(Refusal::Cut)?;
            n = n.checked_add(1).ok_or(Refusal::Cut)?;
            at = end;
        }
        self.chunks.get_mut(c).ok_or(Refusal::Cut)?.2 = total;
        Ok(())
    }

    /// The bytes of chunk `c` that the new file keeps, put at the end of
    /// `out`.
    fn copy_chunk(&self, c: usize, chunk: &[u8], out: &mut Vec<u8>) -> Result<(), Refusal> {
        let Some(cleaned) = self.cleaned.as_ref().filter(|cleaned| cleaned.changed) else {
            out.extend_from_slice(chunk);
            return Ok(());
        };
        let mut at = 0usize;
        for size in self.per_chunk.get(c).ok_or(Refusal::Cut)?.each() {
            let end = at
                .checked_add(usize::try_from(size).map_err(|_| Refusal::Cut)?)
                .ok_or(Refusal::Cut)?;
            let sample = slice(chunk, at, end)?;
            for range in sei::kept(sample, cleaned.nal)? {
                out.extend_from_slice(slice(sample, range.start, range.end)?);
            }
            at = end;
        }
        Ok(())
    }

    /// The track written again into `out` (the new `moov` body). Sets
    /// `table`.
    fn rebuild(&mut self, moov: &[u8], out: &mut Vec<u8>, wide_out: bool) -> Result<(), Refusal> {
        let count = self.chunks.len();
        let new_sizes = self
            .cleaned
            .as_ref()
            .filter(|cleaned| cleaned.changed)
            .map(|cleaned| cleaned.sizes.as_slice());

        // stbl: every table as it is, but the offsets as a new table (filled
        // in later; 64-bit only when the file needs it) and the sample entries
        // without encoder names.
        let (out_kind, out_step) = if wide_out {
            (b"co64", 8usize)
        } else {
            (b"stco", 4usize)
        };
        let mut stbl_body = Vec::new();
        let mut table_in_stbl = None;
        for p in &self.stbl_parts {
            match &p.kind {
                b"stco" | b"co64" => {
                    let mut body = vec![0u8; 8];
                    body.get_mut(4..8).ok_or(Refusal::Cut)?.copy_from_slice(
                        &u32::try_from(count)
                            .map_err(|_| Refusal::Cut)?
                            .to_be_bytes(),
                    );
                    table_in_stbl = Some(stbl_body.len().checked_add(16).ok_or(Refusal::Cut)?);
                    body.resize(
                        count
                            .checked_mul(out_step)
                            .and_then(|n| n.checked_add(8))
                            .ok_or(Refusal::Cut)?,
                        0,
                    );
                    put(&mut stbl_body, out_kind, &body)?;
                }
                b"stsd" => put(
                    &mut stbl_body,
                    b"stsd",
                    &stsd_without_names(moov, p, self.video)?,
                )?,
                b"stsz" if new_sizes.is_some() => {
                    let sizes = new_sizes.unwrap_or_default();
                    let mut body = vec![0u8; 8];
                    body.extend_from_slice(
                        &u32::try_from(sizes.len())
                            .map_err(|_| Refusal::Cut)?
                            .to_be_bytes(),
                    );
                    for size in sizes {
                        body.extend_from_slice(&size.to_be_bytes());
                    }
                    put(&mut stbl_body, b"stsz", &body)?;
                }
                kind => put(&mut stbl_body, kind, slice(moov, p.body, p.end)?)?,
            }
        }
        let table_in_stbl = table_in_stbl.ok_or(Refusal::Unknown)?;

        // minf: the media header and data reference as they are, a QuickTime
        // data handler without its name, then stbl.
        let mut minf_body = Vec::new();
        let mut stbl_at = None;
        for p in &self.minf_parts {
            match &p.kind {
                b"vmhd" | b"smhd" | b"dinf" => {
                    put(&mut minf_body, &p.kind, slice(moov, p.body, p.end)?)?
                }
                b"hdlr" => put(&mut minf_body, b"hdlr", &without_name(moov, p)?.0)?,
                b"stbl" => {
                    stbl_at = Some(minf_body.len().checked_add(8).ok_or(Refusal::Cut)?);
                    put(&mut minf_body, b"stbl", &stbl_body)?;
                }
                _ => {}
            }
        }
        let stbl_at = stbl_at.ok_or(Refusal::Unknown)?;

        let mut mdia_body = Vec::new();
        let mut minf_at = None;
        for p in &self.mdia_parts {
            match &p.kind {
                b"mdhd" => put(&mut mdia_body, b"mdhd", &without_times(moov, p)?)?,
                b"hdlr" => put(&mut mdia_body, b"hdlr", &self.hdlr_body)?,
                b"minf" => {
                    minf_at = Some(mdia_body.len().checked_add(8).ok_or(Refusal::Cut)?);
                    put(&mut mdia_body, b"minf", &minf_body)?;
                }
                _ => {}
            }
        }
        let minf_at = minf_at.ok_or(Refusal::Unknown)?;

        let mut trak_body = Vec::new();
        let mut mdia_at = None;
        for p in &self.children {
            match &p.kind {
                b"tkhd" => put(&mut trak_body, b"tkhd", &without_times(moov, p)?)?,
                b"edts" => put(&mut trak_body, b"edts", slice(moov, p.body, p.end)?)?,
                b"mdia" => {
                    mdia_at = Some(trak_body.len().checked_add(8).ok_or(Refusal::Cut)?);
                    put(&mut trak_body, b"mdia", &mdia_body)?;
                }
                _ => {}
            }
        }
        let mdia_at = mdia_at.ok_or(Refusal::Unknown)?;

        let trak_at = out.len().checked_add(8).ok_or(Refusal::Cut)?;
        put(out, b"trak", &trak_body)?;
        self.table = [trak_at, mdia_at, minf_at, stbl_at, table_in_stbl]
            .into_iter()
            .try_fold(0usize, |a, b| a.checked_add(b))
            .ok_or(Refusal::Cut)?;
        Ok(())
    }
}

/// The bytes of the file that a `Cleaner` needs next: at least `len` bytes
/// from `at`. More may be given (a window of some MiB): the cleaner then
/// takes all of it that it can use.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Want {
    /// Where in the file the bytes start.
    pub at: u64,
    /// How many bytes are needed at least (0: none).
    pub len: u64,
}

enum Phase {
    /// Reads the size and type of each top-level part.
    Top {
        at: usize,
    },
    Ftyp,
    Moov,
    /// Reads the chunks of the tracks that lose user data units, for the
    /// new sample sizes (needed before the first byte of the new file).
    Sizes,
    /// Reads each kept chunk, in file order, and gives it to the new file.
    Copy,
    Done,
}

/// Makes a movie again without its metadata (see the module
/// documentation) from parts of the file, so that the file is never held
/// whole (media round M4): `want` says which bytes are needed next and
/// `give` takes them and gives the next bytes of the new file. The new
/// file is the same, byte for byte, for any sizes of the parts given.
///
/// Held at one time: the file's `moov` and the new one, some lists (about
/// 100 bytes for each chunk) and the bytes given.
pub struct Cleaner {
    len: usize,
    phase: Phase,
    wide: bool,
    top: Vec<Part>,
    ftyp: Vec<u8>,
    /// The body of the file's `moov`; empty once the new one is made.
    moov: Vec<u8>,
    tracks: Vec<Kept>,
    /// (old offset, old length, track, chunk) of every chunk of the kept
    /// tracks, in file order.
    all: Vec<(u64, u64, usize, usize)>,
    next: usize,
    /// `ftyp`, the new `moov` and the head of `mdat`.
    head: Vec<u8>,
    /// The head is the next bytes of the new file.
    head_due: bool,
    out_len: u64,
}

impl Cleaner {
    /// A cleaner for a file of `len` bytes.
    #[must_use]
    pub fn new(len: u64) -> Option<Self> {
        Some(Self {
            len: usize::try_from(len).ok()?,
            phase: Phase::Top { at: 0 },
            wide: false,
            top: Vec::new(),
            ftyp: Vec::new(),
            moov: Vec::new(),
            tracks: Vec::new(),
            all: Vec::new(),
            next: 0,
            head: Vec::new(),
            head_due: false,
            out_len: 0,
        })
    }

    /// The length of the new file: known before `give` gives its first
    /// bytes.
    #[must_use]
    pub fn out_len(&self) -> Option<u64> {
        matches!(self.phase, Phase::Copy | Phase::Done).then_some(self.out_len)
    }

    /// The bytes needed next, or None when the new file is complete.
    #[must_use]
    pub fn want(&self) -> Option<Want> {
        let range = |from: usize, to: usize| {
            Some(Want {
                at: u64::try_from(from).ok()?,
                len: u64::try_from(to.saturating_sub(from)).ok()?,
            })
        };
        match self.phase {
            Phase::Top { at } => range(at, at.saturating_add(16).min(self.len)),
            Phase::Ftyp => self.top.first().and_then(|p| range(p.start, p.end)),
            Phase::Moov => find(&self.top, b"moov").and_then(|p| range(p.body, p.end)),
            Phase::Sizes | Phase::Copy => match self.all.get(self.next) {
                Some((offset, length, _, _)) => Some(Want {
                    at: *offset,
                    len: *length,
                }),
                // No chunk has bytes: the head is the whole new file.
                None => self.head_due.then_some(Want { at: 0, len: 0 }),
            },
            Phase::Done => None,
        }
    }

    /// Takes the bytes that `want` asked for (`bytes` starts at `want().at`
    /// and has at least `want().len` bytes) and gives the next bytes of
    /// the new file (often none). After a refusal the cleaner is at its
    /// end.
    ///
    /// # Errors
    ///
    /// A `Refusal` as `movie` gives it.
    pub fn give(&mut self, bytes: &[u8]) -> Result<Vec<u8>, Refusal> {
        let mut out = Vec::new();
        self.give_into(bytes, &mut out)?;
        Ok(out)
    }

    fn give_into(&mut self, bytes: &[u8], out: &mut Vec<u8>) -> Result<(), Refusal> {
        let done = self.step(bytes, out);
        if done.is_err() {
            self.phase = Phase::Done;
        }
        done
    }

    /// The copy starts again from the head (the new file is given a second
    /// time, with the same bytes). False before the new file's length is
    /// known.
    pub fn again(&mut self) -> bool {
        if self.out_len().is_none() || self.head.is_empty() {
            return false;
        }
        self.next = 0;
        self.head_due = true;
        self.phase = Phase::Copy;
        self.skip_empty();
        true
    }

    fn step(&mut self, bytes: &[u8], out: &mut Vec<u8>) -> Result<(), Refusal> {
        let want = self.want().ok_or(Refusal::Cut)?;
        if u64::try_from(bytes.len()).map_err(|_| Refusal::Cut)? < want.len {
            return Err(Refusal::Cut);
        }
        match self.phase {
            Phase::Top { at } => self.top_part(at, bytes),
            Phase::Ftyp => {
                let len = usize::try_from(want.len).map_err(|_| Refusal::Cut)?;
                self.ftyp = slice(bytes, 0, len)?.to_vec();
                self.phase = Phase::Moov;
                Ok(())
            }
            Phase::Moov => {
                let len = usize::try_from(want.len).map_err(|_| Refusal::Cut)?;
                self.moov = slice(bytes, 0, len)?.to_vec();
                self.survey()?;
                self.phase = Phase::Sizes;
                self.next = 0;
                self.skip_sized();
                if self.next >= self.all.len() {
                    self.plan()?;
                }
                Ok(())
            }
            Phase::Sizes => {
                self.each_in(want.at, bytes, |cleaner, t, c, chunk| {
                    cleaner
                        .tracks
                        .get_mut(t)
                        .ok_or(Refusal::Cut)?
                        .size_chunk(c, chunk)?;
                    cleaner.next = cleaner.next.checked_add(1).ok_or(Refusal::Cut)?;
                    cleaner.skip_sized();
                    Ok(())
                })?;
                if self.next >= self.all.len() {
                    self.plan()?;
                }
                Ok(())
            }
            Phase::Copy => {
                if self.head_due {
                    out.extend_from_slice(&self.head);
                    self.head_due = false;
                }
                self.each_in(want.at, bytes, |cleaner, t, c, chunk| {
                    cleaner
                        .tracks
                        .get(t)
                        .ok_or(Refusal::Cut)?
                        .copy_chunk(c, chunk, out)?;
                    cleaner.next = cleaner.next.checked_add(1).ok_or(Refusal::Cut)?;
                    cleaner.skip_empty();
                    Ok(())
                })?;
                if self.next >= self.all.len() {
                    self.phase = Phase::Done;
                }
                Ok(())
            }
            Phase::Done => Err(Refusal::Cut),
        }
    }

    /// Runs `with` for the next chunk and each chunk after it that lies
    /// whole in `bytes` (which start at `at` in the file).
    fn each_in(
        &mut self,
        at: u64,
        bytes: &[u8],
        mut with: impl FnMut(&mut Self, usize, usize, &[u8]) -> Result<(), Refusal>,
    ) -> Result<(), Refusal> {
        while let Some((offset, length, t, c)) = self.all.get(self.next).copied() {
            let Some(from) = offset
                .checked_sub(at)
                .and_then(|from| usize::try_from(from).ok())
            else {
                break;
            };
            let Some(chunk) = usize::try_from(length)
                .ok()
                .and_then(|length| from.checked_add(length))
                .and_then(|to| bytes.get(from..to))
            else {
                break;
            };
            with(self, t, c, chunk)?;
        }
        Ok(())
    }

    /// Moves `next` over the chunks that the size pass does not read.
    fn skip_sized(&mut self) {
        while let Some((_, length, t, _)) = self.all.get(self.next) {
            let read = *length > 0 && self.tracks.get(*t).is_some_and(|k| k.cleaned.is_some());
            if read {
                break;
            }
            self.next = self.next.saturating_add(1);
        }
    }

    /// Moves `next` over the chunks without bytes.
    fn skip_empty(&mut self) {
        while self.all.get(self.next).is_some_and(|chunk| chunk.1 == 0) {
            self.next = self.next.saturating_add(1);
        }
    }

    /// One top-level part: its size and type from the 16 bytes at `at`.
    fn top_part(&mut self, at: usize, bytes: &[u8]) -> Result<(), Refusal> {
        if at < self.len {
            let end = self.len;
            let size = be32(bytes, 0).ok_or(Refusal::Cut)?;
            let kind: [u8; 4] = bytes
                .get(4..8)
                .ok_or(Refusal::Cut)?
                .try_into()
                .map_err(|_| Refusal::Cut)?;
            let (body, size) = match size {
                1 => {
                    let large = be64(bytes, 8).ok_or(Refusal::Cut)?;
                    (
                        at.checked_add(16).ok_or(Refusal::Cut)?,
                        usize::try_from(large).map_err(|_| Refusal::Cut)?,
                    )
                }
                0 => (
                    at.checked_add(8).ok_or(Refusal::Cut)?,
                    end.checked_sub(at).ok_or(Refusal::Cut)?,
                ),
                n => (at.checked_add(8).ok_or(Refusal::Cut)?, n as usize),
            };
            let part_end = at.checked_add(size).ok_or(Refusal::Cut)?;
            if size < body.checked_sub(at).ok_or(Refusal::Cut)? || part_end > end {
                return Err(Refusal::Cut);
            }
            self.top.push(Part {
                kind,
                start: at,
                body,
                end: part_end,
            });
            if part_end < end {
                self.phase = Phase::Top { at: part_end };
                return Ok(());
            }
        }
        // Every top-level part is known.
        if self.top.first().map(|p| &p.kind) != Some(b"ftyp") {
            return Err(Refusal::NotThisFormat);
        }
        if self
            .top
            .iter()
            .any(|p| matches!(&p.kind, b"moof" | b"mfra" | b"sidx"))
        {
            return Err(Refusal::CannotRemove);
        }
        let mut moovs = self.top.iter().filter(|p| &p.kind == b"moov");
        moovs.next().ok_or(Refusal::NoPicture)?;
        if moovs.next().is_some() {
            return Err(Refusal::Unknown);
        }
        self.phase = Phase::Ftyp;
        Ok(())
    }

    /// Reads the kept tracks from `moov` and puts their chunks in file
    /// order: each inside an `mdat` body, with no overlap.
    fn survey(&mut self) -> Result<(), Refusal> {
        let moov = std::mem::take(&mut self.moov);
        for p in &parts(&moov, 0, moov.len())? {
            if &p.kind == b"trak" {
                if let Some(kept) = survey(&moov, p, self.len)? {
                    self.tracks.push(kept);
                }
            }
        }
        self.moov = moov;
        if self.tracks.is_empty() {
            return Err(Refusal::NoPicture);
        }
        for (t, track) in self.tracks.iter().enumerate() {
            for (c, (offset, length, _)) in track.chunks.iter().enumerate() {
                self.all.push((*offset, *length, t, c));
            }
        }
        self.all.sort_unstable();
        let mut last_end = 0u64;
        for (offset, length, _, _) in &self.all {
            let end = offset.checked_add(*length).ok_or(Refusal::Cut)?;
            let inside = self.top.iter().filter(|p| &p.kind == b"mdat").any(|m| {
                u64::try_from(m.body).is_ok_and(|b| b <= *offset)
                    && u64::try_from(m.end).is_ok_and(|e| end <= e)
            });
            if !inside || *offset < last_end {
                return Err(Refusal::Cut);
            }
            last_end = end;
        }
        Ok(())
    }

    /// Makes the new `moov` (every new size is known now): the head of the
    /// new file is its next bytes. The offsets are 32-bit (`stco`) when the
    /// new file is shorter than 4 GiB, so the file does not grow; 64-bit
    /// (`co64`) after.
    fn plan(&mut self) -> Result<(), Refusal> {
        if !self.wide && !self.laid_out(false)? {
            self.wide = true;
        }
        if self.wide && !self.laid_out(true)? {
            return Err(Refusal::Cut);
        }
        // What only the new `moov` needed goes.
        self.moov = Vec::new();
        for track in &mut self.tracks {
            track.children = Vec::new();
            track.mdia_parts = Vec::new();
            track.minf_parts = Vec::new();
            track.stbl_parts = Vec::new();
            track.hdlr_body = Vec::new();
            // The copy walks the samples only when a sample changed.
            match track.cleaned.as_mut() {
                Some(cleaned) if cleaned.changed => {
                    cleaned.first = Vec::new();
                    cleaned.sizes = Vec::new();
                }
                _ => {
                    track.cleaned = None;
                    track.per_chunk = Vec::new();
                }
            }
        }
        self.next = 0;
        self.head_due = true;
        self.phase = Phase::Copy;
        self.skip_empty();
        Ok(())
    }

    /// The head of the new file with 32-bit or 64-bit offsets; false when
    /// 32 bits are not enough.
    fn laid_out(&mut self, wide: bool) -> Result<bool, Refusal> {
        // The head is written in its place: ftyp, then moov (its size is
        // set at the end), then the head of mdat.
        let moov = std::mem::take(&mut self.moov);
        // Room for the old `moov` (the new one is not larger but for 64-bit
        // offsets), its 8-byte head and the head of `mdat`.
        let room = [self.ftyp.len(), moov.len(), 8, 16]
            .into_iter()
            .fold(0usize, usize::saturating_add);
        let mut head = Vec::with_capacity(room);
        head.extend_from_slice(&self.ftyp);
        let moov_at = head.len();
        head.extend_from_slice(&[0, 0, 0, 0]);
        head.extend_from_slice(b"moov");
        let mut t = 0usize;
        for p in &parts(&moov, 0, moov.len())? {
            match &p.kind {
                b"mvhd" => put(&mut head, b"mvhd", &without_times(&moov, p)?)?,
                b"trak" => {
                    // The kept tracks are in the order of their `trak`.
                    if survey_kind(&moov, p)? {
                        self.tracks
                            .get_mut(t)
                            .ok_or(Refusal::Cut)?
                            .rebuild(&moov, &mut head, wide)?;
                        t = t.checked_add(1).ok_or(Refusal::Cut)?;
                    }
                }
                _ => {}
            }
        }
        self.moov = moov;
        let moov_len = head.len().checked_sub(moov_at).ok_or(Refusal::Cut)?;
        let moov_len = u32::try_from(moov_len).map_err(|_| Refusal::CannotRemove)?;
        head.get_mut(moov_at..moov_at.saturating_add(4))
            .ok_or(Refusal::Cut)?
            .copy_from_slice(&moov_len.to_be_bytes());

        // Layout: ftyp, moov, mdat (a 64-bit size only with 64-bit offsets).
        let (step, mdat_head) = if wide { (8usize, 16usize) } else { (4, 8) };
        let data_start = head.len().checked_add(mdat_head).ok_or(Refusal::Cut)?;
        let data_start = u64::try_from(data_start).map_err(|_| Refusal::Cut)?;
        let mut at = data_start;
        for (_, _, t, c) in &self.all {
            let track = self.tracks.get(*t).ok_or(Refusal::Cut)?;
            let new = track.chunks.get(*c).ok_or(Refusal::Cut)?.2;
            let entry = c
                .checked_mul(step)
                .and_then(|n| n.checked_add(track.table))
                .ok_or(Refusal::Cut)?;
            let end = entry.checked_add(step).ok_or(Refusal::Cut)?;
            let field = head.get_mut(entry..end).ok_or(Refusal::Cut)?;
            if wide {
                field.copy_from_slice(&at.to_be_bytes());
            } else {
                // A file of 4 GiB or more: the entry is written again in
                // the 64-bit form.
                field.copy_from_slice(&u32::try_from(at).unwrap_or(u32::MAX).to_be_bytes());
            }
            at = at.checked_add(new).ok_or(Refusal::Cut)?;
        }
        if !wide && u32::try_from(at).is_err() {
            return Ok(false);
        }

        let mdat_len = at
            .checked_sub(data_start)
            .and_then(|data| data.checked_add(u64::try_from(mdat_head).ok()?))
            .ok_or(Refusal::Cut)?;
        if wide {
            head.extend_from_slice(&1u32.to_be_bytes());
            head.extend_from_slice(b"mdat");
            head.extend_from_slice(&mdat_len.to_be_bytes());
        } else {
            head.extend_from_slice(
                &u32::try_from(mdat_len)
                    .map_err(|_| Refusal::Cut)?
                    .to_be_bytes(),
            );
            head.extend_from_slice(b"mdat");
        }
        head.shrink_to_fit();
        self.head = head;
        self.out_len = at;
        Ok(true)
    }
}

/// True when `trak` is a video or sound track (a kept one).
fn survey_kind(moov: &[u8], trak: &Part) -> Result<bool, Refusal> {
    let children = parts(moov, trak.body, trak.end)?;
    let mdia = find(&children, b"mdia").ok_or(Refusal::Unknown)?;
    let mdia_parts = parts(moov, mdia.body, mdia.end)?;
    let hdlr = find(&mdia_parts, b"hdlr").ok_or(Refusal::Unknown)?;
    let (_, handler) = without_name(moov, hdlr)?;
    Ok(&handler == b"vide" || &handler == b"soun")
}

/// The movie without its metadata, with `moov` first (see the module
/// documentation): a `Cleaner` run on the whole file.
pub fn movie(input: &[u8]) -> Result<Vec<u8>, Refusal> {
    written(input, false)
}

/// `movie`, with 64-bit offsets when `wide` (else only when needed).
fn written(input: &[u8], wide: bool) -> Result<Vec<u8>, Refusal> {
    let len = u64::try_from(input.len()).map_err(|_| Refusal::Cut)?;
    let mut cleaner = Cleaner::new(len).ok_or(Refusal::Cut)?;
    cleaner.wide = wide;
    let mut out = Vec::new();
    let mut reserved = false;
    while let Some(want) = cleaner.want() {
        // All of the file from the place wanted: each pass over the chunks
        // is then one step.
        let from = usize::try_from(want.at).map_err(|_| Refusal::Cut)?;
        cleaner.give_into(input.get(from..).ok_or(Refusal::Cut)?, &mut out)?;
        if let (false, Some(whole)) = (reserved, cleaner.out_len()) {
            // One buffer of the new file's size, as soon as it is known
            // (only the head is in `out` then).
            let whole = usize::try_from(whole).map_err(|_| Refusal::Cut)?;
            out.reserve_exact(whole.saturating_sub(out.len()));
            reserved = true;
        }
    }
    Ok(out)
}

#[cfg(test)]
#[allow(
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::panic,
    clippy::arithmetic_side_effects,
    reason = "tests"
)]
mod tests;
