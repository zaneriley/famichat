//! User data inside a movie's coded video (media spec R2, video metadata
//! round M1): an encoder may put an SEI message of type 5
//! ("user data unregistered") in the samples themselves. x264 and x265
//! write their name, version and every setting there; an iPhone writes its
//! own block (UUID 47564adc-5c4c-433f-94ef-c5113cd143a8, not documented).
//! No player needs it to draw a frame, so `movie` leaves out each SEI unit
//! that carries one, and every other unit stays byte for byte.
//!
//! H.264 (`avc1`, `avc3`) and HEVC (`hvc1`, `hev1`) samples are length-
//! prefixed units; the length size is in `avcC` or `hvcC`.

use std::ops::Range;

use crate::metadata::Refusal;

/// The coding of a video track's samples.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Codec {
    Avc,
    Hevc,
}

/// How to walk a sample: its coding and the bytes of each unit's length.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Nal {
    pub codec: Codec,
    pub length_size: usize,
}

/// The ranges of `sample` to keep, each with its length field: every unit
/// but an SEI unit that carries user data. Refused: a unit that runs past
/// the sample.
pub(super) fn kept(sample: &[u8], nal: Nal) -> Result<Vec<Range<usize>>, Refusal> {
    let mut out: Vec<Range<usize>> = Vec::new();
    let mut at = 0usize;
    while at < sample.len() {
        let start = at.checked_add(nal.length_size).ok_or(Refusal::Cut)?;
        let len = sample
            .get(at..start)
            .ok_or(Refusal::Cut)?
            .iter()
            .try_fold(0usize, |n, b| {
                n.checked_mul(256)?.checked_add(usize::from(*b))
            })
            .ok_or(Refusal::Cut)?;
        let end = start.checked_add(len).ok_or(Refusal::Cut)?;
        let unit = sample.get(start..end).ok_or(Refusal::Cut)?;
        if !user_data(unit, nal.codec) {
            match out.last_mut() {
                Some(last) if last.end == at => last.end = end,
                _ => out.push(at..end),
            }
        }
        at = end;
    }
    Ok(out)
}

/// True for an SEI unit with a user data message (payload type 5).
fn user_data(unit: &[u8], codec: Codec) -> bool {
    let Some(first) = unit.first() else {
        return false;
    };
    let (sei, header) = match codec {
        Codec::Avc => (first & 0x1f == 6, 1),
        Codec::Hevc => (matches!((first >> 1) & 0x3f, 39 | 40), 2),
    };
    if !sei {
        return false;
    }
    let rbsp = unescape(unit.get(header..).unwrap_or_default());
    let mut at = 0usize;
    // Each message: its type and size, each as 0xFF bytes and a last byte.
    while let Some(&byte) = rbsp.get(at) {
        if byte == 0x80 && at.checked_add(1) == Some(rbsp.len()) {
            break;
        }
        let Some((kind, after)) = ff_number(&rbsp, at) else {
            return false;
        };
        if kind == 5 {
            return true;
        }
        let Some((size, body)) = ff_number(&rbsp, after) else {
            return false;
        };
        match body.checked_add(size) {
            Some(next) => at = next,
            None => return false,
        }
    }
    false
}

/// A number written as bytes of 0xFF (each 255) and one last byte, read
/// at `at`: the number and where it ends.
fn ff_number(bytes: &[u8], mut at: usize) -> Option<(usize, usize)> {
    let mut n = 0usize;
    loop {
        let b = *bytes.get(at)?;
        n = n.checked_add(usize::from(b))?;
        at = at.checked_add(1)?;
        if b != 0xff {
            return Some((n, at));
        }
    }
}

/// The unit's bytes without emulation prevention (00 00 03 -> 00 00).
fn unescape(bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len());
    let mut zeros = 0u8;
    for &b in bytes {
        if zeros >= 2 && b == 3 {
            zeros = 0;
            continue;
        }
        out.push(b);
        zeros = if b == 0 { zeros.saturating_add(1) } else { 0 };
    }
    out
}

/// An `hvcC` body without the SEI units with user data that its parameter
/// set arrays may hold (x265 puts its settings there): each other unit
/// byte for byte, the array and unit counts fixed. Refused: an array or a
/// unit that runs past the body.
pub(super) fn hvcc_without_user_data(body: &[u8]) -> Result<Vec<u8>, Refusal> {
    let count = usize::from(*body.get(22).ok_or(Refusal::Cut)?);
    let mut out = body.get(..22).ok_or(Refusal::Cut)?.to_vec();
    let mut arrays: Vec<Vec<u8>> = Vec::new();
    let mut at = 23usize;
    for _ in 0..count {
        let head = *body.get(at).ok_or(Refusal::Cut)?;
        let units = be16(body, at.checked_add(1).ok_or(Refusal::Cut)?)?;
        at = at.checked_add(3).ok_or(Refusal::Cut)?;
        let mut kept = Vec::new();
        let mut n = 0u16;
        for _ in 0..units {
            let len = usize::from(be16(body, at)?);
            let start = at.checked_add(2).ok_or(Refusal::Cut)?;
            let end = start.checked_add(len).ok_or(Refusal::Cut)?;
            let unit = body.get(start..end).ok_or(Refusal::Cut)?;
            if !user_data(unit, Codec::Hevc) {
                kept.extend_from_slice(body.get(at..end).ok_or(Refusal::Cut)?);
                n = n.checked_add(1).ok_or(Refusal::Cut)?;
            }
            at = end;
        }
        if n > 0 {
            let mut array = vec![head];
            array.extend_from_slice(&n.to_be_bytes());
            array.extend_from_slice(&kept);
            arrays.push(array);
        }
    }
    out.push(u8::try_from(arrays.len()).map_err(|_| Refusal::Cut)?);
    for array in arrays {
        out.extend_from_slice(&array);
    }
    // Anything after the arrays stays as it is.
    out.extend_from_slice(body.get(at..).ok_or(Refusal::Cut)?);
    Ok(out)
}

fn be16(bytes: &[u8], at: usize) -> Result<u16, Refusal> {
    let end = at.checked_add(2).ok_or(Refusal::Cut)?;
    let pair: [u8; 2] = bytes
        .get(at..end)
        .ok_or(Refusal::Cut)?
        .try_into()
        .map_err(|_| Refusal::Cut)?;
    Ok(u16::from_be_bytes(pair))
}

#[cfg(test)]
#[allow(
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::arithmetic_side_effects,
    reason = "tests"
)]
mod tests {
    use super::*;

    const AVC: Nal = Nal {
        codec: Codec::Avc,
        length_size: 4,
    };

    fn unit(bytes: &[u8]) -> Vec<u8> {
        let mut out = u32::try_from(bytes.len()).unwrap().to_be_bytes().to_vec();
        out.extend_from_slice(bytes);
        out
    }

    /// An SEI message of `kind` with `body`.
    fn message(kind: u8, body: &[u8]) -> Vec<u8> {
        let mut out = vec![kind, u8::try_from(body.len()).unwrap()];
        out.extend_from_slice(body);
        out
    }

    fn sample(ranges: &[Range<usize>], bytes: &[u8]) -> Vec<u8> {
        ranges
            .iter()
            .flat_map(|r| bytes[r.clone()].to_vec())
            .collect()
    }

    // req: ATT-06
    #[test]
    fn a_user_data_sei_leaves_the_sample_and_every_other_unit_stays() {
        let x264 = [
            &[6u8][..],
            &message(5, b"0123456789abcdefx264 core"),
            &[0x80],
        ]
        .concat();
        // A recovery point SEI (type 6) stays: no user data in it.
        let recovery = [&[6u8][..], &message(6, &[0x84]), &[0x80]].concat();
        let slice = [0x65u8, 0x88, 0x84, 0x00, 0x00, 0x03, 0x01];
        let input = [unit(&x264), unit(&recovery), unit(&slice)].concat();
        let kept_bytes = sample(&kept(&input, AVC).unwrap(), &input);
        assert_eq!(kept_bytes, [unit(&recovery), unit(&slice)].concat());
        // Nothing to take: the same bytes, one range.
        let plain = [unit(&recovery), unit(&slice)].concat();
        assert_eq!(kept(&plain, AVC).unwrap(), vec![0..plain.len()]);
    }

    // req: ATT-06
    #[test]
    fn a_unit_past_the_sample_is_refused_and_any_cut_never_panics() {
        let input = [unit(&[6u8, 5, 3, 1, 2, 3, 0x80]), unit(&[0x65, 1, 2])].concat();
        assert_eq!(kept(&input[..input.len() - 1], AVC), Err(Refusal::Cut));
        for cut in 0..input.len() {
            let _ = kept(&input[..cut], AVC);
            let mut changed = input.clone();
            changed[cut] ^= 0xff;
            let _ = kept(&changed, AVC);
        }
    }

    // req: ATT-06
    #[test]
    fn an_hevc_prefix_sei_with_user_data_leaves_hvcc_and_its_counts_follow() {
        let hevc = Nal {
            codec: Codec::Hevc,
            length_size: 4,
        };
        // HEVC unit header: type 39 (prefix SEI) is 0x4e 0x01.
        let sei = [
            &[0x4e, 0x01][..],
            &message(5, b"0123456789abcdefx265"),
            &[0x80],
        ]
        .concat();
        let vps = [0x40u8, 0x01, 0x0c];
        let array = |kind: u8, units: &[&[u8]]| {
            let mut out = vec![0x80 | kind];
            out.extend_from_slice(&u16::try_from(units.len()).unwrap().to_be_bytes());
            for u in units {
                out.extend_from_slice(&u16::try_from(u.len()).unwrap().to_be_bytes());
                out.extend_from_slice(u);
            }
            out
        };
        let mut body = vec![1u8; 22];
        body.push(2);
        body.extend(array(32, &[&vps]));
        body.extend(array(39, &[&sei]));
        let clean = hvcc_without_user_data(&body).unwrap();
        let mut want = vec![1u8; 22];
        want.push(1);
        want.extend(array(32, &[&vps]));
        assert_eq!(clean, want);
        // In a sample too.
        let input = [unit(&sei), unit(&vps)].concat();
        assert_eq!(sample(&kept(&input, hevc).unwrap(), &input), unit(&vps));
        // Cut anywhere: refused or clean, never a panic.
        for cut in 0..body.len() {
            let _ = hvcc_without_user_data(&body[..cut]);
        }
    }
}
