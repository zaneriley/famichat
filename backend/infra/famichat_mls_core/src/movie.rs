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

/// What a kept track needs to move its chunks: where each chunk is, how
/// long, and where its offset table is in the new `moov`.
struct Track {
    /// (old offset, length) of each chunk, in chunk order.
    chunks: Vec<(u64, u64)>,
    /// Where the new offset table's first entry is, in the new `moov` body.
    table: usize,
}

/// The lengths of the chunks of a track, from `stsc` (samples per chunk)
/// and `stsz` (sample sizes).
fn chunk_lengths(bytes: &[u8], stbl: &[Part], count: usize) -> Result<Vec<u64>, Refusal> {
    let stsz = find(stbl, b"stsz").ok_or(Refusal::Unknown)?;
    let fixed = be32(bytes, stsz.body.checked_add(4).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)?;
    let samples =
        be32(bytes, stsz.body.checked_add(8).ok_or(Refusal::Cut)?).ok_or(Refusal::Cut)? as usize;
    let size_of = |n: usize| -> Result<u64, Refusal> {
        if fixed != 0 {
            return Ok(u64::from(fixed));
        }
        let at = n
            .checked_mul(4)
            .and_then(|o| o.checked_add(stsz.body.checked_add(12)?))
            .ok_or(Refusal::Cut)?;
        if at.checked_add(4).ok_or(Refusal::Cut)? > stsz.end {
            return Err(Refusal::Cut);
        }
        be32(bytes, at).map(u64::from).ok_or(Refusal::Cut)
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
    for chunk in 1..=count {
        // The last stsc entry whose first chunk is at or before this one.
        let mut per = None;
        for i in 0..entries {
            let (first, n) = entry(i)?;
            if first <= chunk {
                per = Some(n);
            } else {
                break;
            }
        }
        let per = per.ok_or(Refusal::Unknown)?;
        let mut length = 0u64;
        for _ in 0..per {
            if sample >= samples {
                return Err(Refusal::Cut);
            }
            length = length.checked_add(size_of(sample)?).ok_or(Refusal::Cut)?;
            sample = sample.checked_add(1).ok_or(Refusal::Cut)?;
        }
        lengths.push(length);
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
/// zeros.
fn stsd_without_names(bytes: &[u8], stsd: &Part, video: bool) -> Result<Vec<u8>, Refusal> {
    let mut body = slice(bytes, stsd.body, stsd.end)?.to_vec();
    if video {
        let entries = parts(
            bytes,
            stsd.body.checked_add(8).ok_or(Refusal::Cut)?,
            stsd.end,
        )?;
        for entry in entries {
            // The name, inside this body: after size+type (8), 6 reserved,
            // data reference (2), 16 pre-defined, width, height (4),
            // resolutions (8), reserved (4), frame count (2).
            let at = entry
                .start
                .checked_sub(stsd.body)
                .ok_or(Refusal::Cut)?
                .checked_add(50)
                .ok_or(Refusal::Cut)?;
            if entry.start.checked_add(82).ok_or(Refusal::Cut)? > entry.end {
                return Err(Refusal::Cut);
            }
            zero(&mut body, at, 32)?;
            zero(&mut body, at.checked_sub(30).ok_or(Refusal::Cut)?, 4)?;
        }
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
    let lengths = chunk_lengths(bytes, &stbl_parts, count)?;
    let mut chunks = Vec::with_capacity(count);
    for (i, length) in lengths.into_iter().enumerate() {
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
        chunks.push((offset, length));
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
    Ok(Some(Track { chunks, table }))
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
    let mut all: Vec<(u64, u64, usize, usize)> = Vec::new();
    for (t, track) in tracks.iter().enumerate() {
        for (c, (offset, length)) in track.chunks.iter().enumerate() {
            all.push((*offset, *length, t, c));
        }
    }
    all.sort_unstable();
    let mut last_end = 0u64;
    for (offset, length, _, _) in &all {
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
        .try_fold(u64::try_from(data_start).ok(), |a, (_, length, _, _)| {
            Some(a?.checked_add(*length))
        })
        .flatten()
        .ok_or(Refusal::Cut)?;
    if !wide && u32::try_from(total).is_err() {
        return Ok(None);
    }
    let mut at = u64::try_from(data_start).map_err(|_| Refusal::Cut)?;
    for (_, length, t, c) in &all {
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
        at = at.checked_add(*length).ok_or(Refusal::Cut)?;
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
    for (offset, length, _, _) in &all {
        let from = usize::try_from(*offset).map_err(|_| Refusal::Cut)?;
        let to = from
            .checked_add(usize::try_from(*length).map_err(|_| Refusal::Cut)?)
            .ok_or(Refusal::Cut)?;
        out.extend_from_slice(slice(input, from, to)?);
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
