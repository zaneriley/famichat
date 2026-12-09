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

/// What a kept track needs to move its chunks: where each chunk is, how
/// long, and where its offset table is in the new `moov`.
struct Track {
    /// (old offset, old length, new length) of each chunk, in chunk order.
    chunks: Vec<(u64, u64, u64)>,
    /// Where the new offset table's first entry is, in the new `moov` body.
    table: usize,
    /// For a video track whose samples lose their user data units: how to
    /// walk a sample, and the old sizes of the samples of each chunk.
    cleaned: Option<(sei::Nal, Vec<Sizes>)>,
}

/// The lengths of the chunks of a track, from `stsc` (samples per chunk)
/// and `stsz` (sample sizes).
#[cfg(test)]
fn chunk_lengths(bytes: &[u8], stbl: &[Part], count: usize) -> Result<Vec<u64>, Refusal> {
    chunk_samples(bytes, stbl, count)?
        .iter()
        .map(|sizes| sizes.total().ok_or(Refusal::Cut))
        .collect()
}

/// The sizes of the samples of each chunk of a track, from `stsc`
/// (samples per chunk) and `stsz` (sample sizes).
fn chunk_samples(bytes: &[u8], stbl: &[Part], count: usize) -> Result<Vec<Sizes>, Refusal> {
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
        bytes.len()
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

/// One kept track written again into `out` (the new `moov` body), or None
/// when the track is not video or sound.
fn track(
    bytes: &[u8],
    trak: &Part,
    out: &mut Vec<u8>,
    wide_out: bool,
) -> Result<Option<Track>, Refusal> {
    let children = parts(bytes, trak.body, trak.end)?;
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
    let (offsets, wide) = match (find(&stbl_parts, b"stco"), find(&stbl_parts, b"co64")) {
        (Some(p), None) => (p, false),
        (None, Some(p)) => (p, true),
        _ => return Err(Refusal::Unknown),
    };
    let count =
        be32(bytes, offsets.body.checked_add(4).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)? as usize;
    let step = if wide { 8 } else { 4 };
    let table_end = count
        .checked_mul(step)
        .and_then(|n| n.checked_add(offsets.body.checked_add(8)?))
        .ok_or(Refusal::Cut)?;
    if table_end > offsets.end {
        return Err(Refusal::Cut);
    }
    let per_chunk = chunk_samples(bytes, &stbl_parts, count)?;
    let mut chunks = Vec::with_capacity(count);
    for (i, sizes) in per_chunk.iter().enumerate() {
        let length = sizes.total().ok_or(Refusal::Cut)?;
        let at = i
            .checked_mul(step)
            .and_then(|n| n.checked_add(offsets.body.checked_add(8)?))
            .ok_or(Refusal::Cut)?;
        let offset = if wide {
            be64(bytes, at)
        } else {
            be32(bytes, at).map(u64::from)
        }
        .ok_or(Refusal::Cut)?;
        chunks.push((offset, length, length));
    }

    // A video track's samples lose their user data units (sei.rs): new
    // sample sizes and chunk lengths. The bytes are copied in `written`.
    let nal = if video {
        sample_nal(bytes, &stbl_parts)?
    } else {
        None
    };
    let mut new_sizes = None;
    if let Some(nal) = nal {
        let mut sizes = Vec::new();
        let mut changed = false;
        for (chunk, old) in chunks.iter_mut().zip(&per_chunk) {
            let mut at = usize::try_from(chunk.0).map_err(|_| Refusal::Cut)?;
            let mut total = 0u64;
            for size in old.each() {
                let end = at
                    .checked_add(usize::try_from(size).map_err(|_| Refusal::Cut)?)
                    .ok_or(Refusal::Cut)?;
                let kept = kept_len(slice(bytes, at, end)?, nal)?;
                changed |= kept != size;
                sizes.push(u32::try_from(kept).map_err(|_| Refusal::Cut)?);
                total = total.checked_add(kept).ok_or(Refusal::Cut)?;
                at = end;
            }
            chunk.2 = total;
        }
        if changed {
            new_sizes = Some(sizes);
        }
    }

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
    for p in &stbl_parts {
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
                &stsd_without_names(bytes, p, video)?,
            )?,
            b"stsz" if new_sizes.is_some() => {
                let sizes = new_sizes.as_deref().unwrap_or_default();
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
            kind => put(&mut stbl_body, kind, slice(bytes, p.body, p.end)?)?,
        }
    }
    let table_in_stbl = table_in_stbl.ok_or(Refusal::Unknown)?;

    // minf: the media header and data reference as they are, a QuickTime
    // data handler without its name, then stbl.
    let mut minf_body = Vec::new();
    let mut stbl_at = None;
    for p in &minf_parts {
        match &p.kind {
            b"vmhd" | b"smhd" | b"dinf" => {
                put(&mut minf_body, &p.kind, slice(bytes, p.body, p.end)?)?
            }
            b"hdlr" => put(&mut minf_body, b"hdlr", &without_name(bytes, p)?.0)?,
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
    for p in &mdia_parts {
        match &p.kind {
            b"mdhd" => put(&mut mdia_body, b"mdhd", &without_times(bytes, p)?)?,
            b"hdlr" => put(&mut mdia_body, b"hdlr", &hdlr_body)?,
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
    for p in &children {
        match &p.kind {
            b"tkhd" => put(&mut trak_body, b"tkhd", &without_times(bytes, p)?)?,
            b"edts" => put(&mut trak_body, b"edts", slice(bytes, p.body, p.end)?)?,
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
    let table = [trak_at, mdia_at, minf_at, stbl_at, table_in_stbl]
        .into_iter()
        .try_fold(0usize, |a, b| a.checked_add(b))
        .ok_or(Refusal::Cut)?;
    let cleaned = match (nal, new_sizes) {
        (Some(nal), Some(_)) => Some((nal, per_chunk)),
        _ => None,
    };
    Ok(Some(Track {
        chunks,
        table,
        cleaned,
    }))
}

/// The movie without its metadata, with `moov` first (see the module
/// documentation). The offsets are 32-bit (`stco`) when the new file is
/// shorter than 4 GiB, so the file does not grow; 64-bit (`co64`) after.
pub fn movie(input: &[u8]) -> Result<Vec<u8>, Refusal> {
    match written(input, false)? {
        Some(out) => Ok(out),
        None => written(input, true)?.ok_or(Refusal::Cut),
    }
}

/// The new file with 32-bit or 64-bit offsets; None when 32 bits are not
/// enough.
fn written(input: &[u8], wide: bool) -> Result<Option<Vec<u8>>, Refusal> {
    let top = parts(input, 0, input.len())?;
    let ftyp = top
        .first()
        .filter(|p| &p.kind == b"ftyp")
        .ok_or(Refusal::NotThisFormat)?;
    if top
        .iter()
        .any(|p| matches!(&p.kind, b"moof" | b"mfra" | b"sidx"))
    {
        return Err(Refusal::CannotRemove);
    }
    let mut moovs = top.iter().filter(|p| &p.kind == b"moov");
    let moov = moovs.next().ok_or(Refusal::NoPicture)?;
    if moovs.next().is_some() {
        return Err(Refusal::Unknown);
    }
    let mdats: Vec<&Part> = top.iter().filter(|p| &p.kind == b"mdat").collect();

    let moov_parts = parts(input, moov.body, moov.end)?;
    let mut moov_body = Vec::new();
    let mut tracks = Vec::new();
    for p in &moov_parts {
        match &p.kind {
            b"mvhd" => put(&mut moov_body, b"mvhd", &without_times(input, p)?)?,
            b"trak" => {
                if let Some(t) = track(input, p, &mut moov_body, wide)? {
                    tracks.push(t);
                }
            }
            _ => {}
        }
    }
    if tracks.is_empty() {
        return Err(Refusal::NoPicture);
    }

    // Every chunk of the kept tracks, in file order: inside an mdat body,
    // with no overlap.
    let mut all: Vec<(u64, u64, u64, usize, usize)> = Vec::new();
    for (t, track) in tracks.iter().enumerate() {
        for (c, (offset, length, new)) in track.chunks.iter().enumerate() {
            all.push((*offset, *length, *new, t, c));
        }
    }
    all.sort_unstable();
    let mut last_end = 0u64;
    for (offset, length, _, _, _) in &all {
        let end = offset.checked_add(*length).ok_or(Refusal::Cut)?;
        let inside = mdats.iter().any(|m| {
            u64::try_from(m.body).is_ok_and(|b| b <= *offset)
                && u64::try_from(m.end).is_ok_and(|e| end <= e)
        });
        if !inside || *offset < last_end {
            return Err(Refusal::Cut);
        }
        last_end = end;
    }

    // Layout: ftyp, moov, mdat (a 64-bit size only with 64-bit offsets).
    let ftyp_bytes = slice(input, ftyp.start, ftyp.end)?;
    let moov_len = moov_body.len().checked_add(8).ok_or(Refusal::Cut)?;
    let (step, mdat_head) = if wide { (8usize, 16usize) } else { (4, 8) };
    let data_start = [ftyp_bytes.len(), moov_len, mdat_head]
        .into_iter()
        .try_fold(0usize, |a, b| a.checked_add(b))
        .ok_or(Refusal::Cut)?;
    let total = all
        .iter()
        .try_fold(u64::try_from(data_start).ok(), |a, (_, _, new, _, _)| {
            Some(a?.checked_add(*new))
        })
        .flatten()
        .ok_or(Refusal::Cut)?;
    if !wide && u32::try_from(total).is_err() {
        return Ok(None);
    }
    let mut at = u64::try_from(data_start).map_err(|_| Refusal::Cut)?;
    for (_, _, new, t, c) in &all {
        let track = tracks.get(*t).ok_or(Refusal::Cut)?;
        let entry = c
            .checked_mul(step)
            .and_then(|n| n.checked_add(track.table))
            .ok_or(Refusal::Cut)?;
        let end = entry.checked_add(step).ok_or(Refusal::Cut)?;
        let field = moov_body.get_mut(entry..end).ok_or(Refusal::Cut)?;
        if wide {
            field.copy_from_slice(&at.to_be_bytes());
        } else {
            field.copy_from_slice(&u32::try_from(at).map_err(|_| Refusal::Cut)?.to_be_bytes());
        }
        at = at.checked_add(*new).ok_or(Refusal::Cut)?;
    }

    let data_len = at
        .checked_sub(u64::try_from(data_start).map_err(|_| Refusal::Cut)?)
        .ok_or(Refusal::Cut)?;
    let mut out = Vec::with_capacity(usize::try_from(at).map_err(|_| Refusal::Cut)?);
    out.extend_from_slice(ftyp_bytes);
    put(&mut out, b"moov", &moov_body)?;
    let mdat_len = data_len
        .checked_add(u64::try_from(mdat_head).map_err(|_| Refusal::Cut)?)
        .ok_or(Refusal::Cut)?;
    if wide {
        out.extend_from_slice(&1u32.to_be_bytes());
        out.extend_from_slice(b"mdat");
        out.extend_from_slice(&mdat_len.to_be_bytes());
    } else {
        out.extend_from_slice(
            &u32::try_from(mdat_len)
                .map_err(|_| Refusal::Cut)?
                .to_be_bytes(),
        );
        out.extend_from_slice(b"mdat");
    }
    for (offset, length, _, t, c) in &all {
        let from = usize::try_from(*offset).map_err(|_| Refusal::Cut)?;
        let to = from
            .checked_add(usize::try_from(*length).map_err(|_| Refusal::Cut)?)
            .ok_or(Refusal::Cut)?;
        let chunk = slice(input, from, to)?;
        let cleaned = tracks.get(*t).and_then(|track| track.cleaned.as_ref());
        match cleaned {
            None => out.extend_from_slice(chunk),
            Some((nal, per_chunk)) => {
                let mut at = 0usize;
                for size in per_chunk.get(*c).ok_or(Refusal::Cut)?.each() {
                    let end = at
                        .checked_add(usize::try_from(size).map_err(|_| Refusal::Cut)?)
                        .ok_or(Refusal::Cut)?;
                    let sample = slice(chunk, at, end)?;
                    for range in sei::kept(sample, *nal)? {
                        out.extend_from_slice(slice(sample, range.start, range.end)?);
                    }
                    at = end;
                }
            }
        }
    }
    Ok(Some(out))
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
