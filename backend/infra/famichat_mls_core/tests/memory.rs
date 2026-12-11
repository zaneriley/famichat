//! Peak memory of the media path (media loop metric "peak memory"): how many
//! bytes each step holds at one time, beyond its input, as a multiple of the
//! input. Each step has a limit that is ratcheted down (verification/media/
//! loop.md); a step that goes over its limit fails here.
//!
//! A hostile file must not make a step take memory that its size does not
//! pay for: the allocator in this file refuses any single request above
//! `HARD_CAP`, so such a file stops the test at once instead of taking the
//! machine's memory (the 449-byte movie of the 2026-12-08 review asked for
//! 4 GiB).
//!
//! All measurements are in one test function: the counter is for the whole
//! process, so two tests at the same time would count each other.

#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    clippy::indexing_slicing,
    clippy::arithmetic_side_effects,
    reason = "tests"
)]

use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};

use famichat_mls_core::metadata::{self, Refusal};
use famichat_mls_core::movie::pieces::Pieces;
use famichat_mls_core::movie::{movie, Cleaner};
use famichat_mls_core::seal;

/// No single request may be larger than this (256 MiB).
const HARD_CAP: usize = 256 << 20;

static NOW: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

struct Counting;

#[allow(
    unsafe_code,
    reason = "a counting allocator must implement GlobalAlloc"
)]
// SAFETY: every call goes to `System` unchanged; this type only counts.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if layout.size() > HARD_CAP {
            return std::ptr::null_mut();
        }
        // SAFETY: the caller's contract is passed on unchanged.
        let p = unsafe { System.alloc(layout) };
        if !p.is_null() {
            let now = NOW.fetch_add(layout.size(), Relaxed) + layout.size();
            PEAK.fetch_max(now, Relaxed);
        }
        p
    }

    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) {
        NOW.fetch_sub(layout.size(), Relaxed);
        // SAFETY: the caller's contract is passed on unchanged.
        unsafe { System.dealloc(p, layout) }
    }

    unsafe fn realloc(&self, p: *mut u8, layout: Layout, new: usize) -> *mut u8 {
        if new > HARD_CAP {
            return std::ptr::null_mut();
        }
        // SAFETY: the caller's contract is passed on unchanged.
        let q = unsafe { System.realloc(p, layout, new) };
        if !q.is_null() {
            if new >= layout.size() {
                let now = NOW.fetch_add(new - layout.size(), Relaxed) + (new - layout.size());
                PEAK.fetch_max(now, Relaxed);
            } else {
                NOW.fetch_sub(layout.size() - new, Relaxed);
            }
        }
        q
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

/// The most bytes held at one time while `step` runs, above what was held
/// when it started (so the input is not counted, the result is).
fn peak<T>(step: impl FnOnce() -> T) -> (T, usize) {
    let before = NOW.load(Relaxed);
    PEAK.store(before, Relaxed);
    let out = step();
    (out, PEAK.load(Relaxed).saturating_sub(before))
}

fn bx(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let mut out = u32::try_from(body.len() + 8)
        .unwrap()
        .to_be_bytes()
        .to_vec();
    out.extend_from_slice(kind);
    out.extend_from_slice(body);
    out
}

fn full(rest: &[u8]) -> Vec<u8> {
    [&[0u8; 4][..], rest].concat()
}

fn be(n: usize) -> [u8; 4] {
    u32::try_from(n).unwrap().to_be_bytes()
}

/// How the sample sizes of the sound track are written.
enum Sizes {
    /// A table with one size for each sample.
    Table,
    /// One size for all samples (PCM sound): `stsz` has no table.
    Fixed,
}

/// A movie with one sound track: `samples` samples of `size` bytes, one
/// chunk for each `per_chunk` samples, `mdat` first.
fn sound_movie(samples: usize, size: usize, per_chunk: usize, sizes: Sizes) -> Vec<u8> {
    let ftyp = bx(b"ftyp", b"isom\0\0\0\0isom");
    let data = vec![0x5A; samples * size];
    let base = ftyp.len() + 8;
    let chunks = samples.div_ceil(per_chunk);
    assert_eq!(samples % per_chunk, 0, "whole chunks only");
    let stsd = bx(b"stsd", &full(&be(0)));
    let stsz = match sizes {
        Sizes::Fixed => bx(b"stsz", &full(&[be(size), be(samples)].concat())),
        Sizes::Table => {
            let mut body = full(&[be(0), be(samples)].concat());
            for _ in 0..samples {
                body.extend_from_slice(&be(size));
            }
            bx(b"stsz", &body)
        }
    };
    let stsc = bx(
        b"stsc",
        &full(&[be(1), be(1), be(per_chunk), be(1)].concat()),
    );
    let mut stco = full(&be(chunks));
    for c in 0..chunks {
        stco.extend_from_slice(&be(base + c * per_chunk * size));
    }
    let stbl = bx(b"stbl", &[stsd, stsz, stsc, bx(b"stco", &stco)].concat());
    let minf = bx(b"minf", &[bx(b"smhd", &full(&[0; 4])), stbl].concat());
    let hdlr = bx(
        b"hdlr",
        &full(&[&[0u8; 4][..], b"soun", &[0; 12], &[0]].concat()),
    );
    let mdia = bx(
        b"mdia",
        &[bx(b"mdhd", &full(&[0; 20])), hdlr, minf].concat(),
    );
    let trak = bx(b"trak", &[bx(b"tkhd", &full(&[0; 80])), mdia].concat());
    let moov = bx(b"moov", &[bx(b"mvhd", &full(&[0; 96])), trak].concat());
    [ftyp, bx(b"mdat", &data), moov].concat()
}

/// The 449-byte movie of the 2026-12-08 review (repro/make.py): one sound
/// track whose `stsz` says "every sample is 1 byte, and there are `claimed`
/// of them", and whose `stsc` puts them all in chunk 1.
fn claims_samples(claimed: u32) -> Vec<u8> {
    let mut m = sound_movie(16, 1, 16, Sizes::Fixed);
    let at = m.windows(4).position(|w| w == b"stsz").unwrap() + 12;
    m[at..at + 4].copy_from_slice(&claimed.to_be_bytes());
    let at = m.windows(4).position(|w| w == b"stsc").unwrap() + 16;
    m[at..at + 4].copy_from_slice(&claimed.to_be_bytes());
    m
}

/// A movie of about 530 kB whose chunk table (`stsc`) has an entry for
/// each of the first 24,000 chunks, and 60,000 chunks: reading the entries
/// again for each chunk took 1,150 million steps (6 s in a test build).
fn many_chunk_entries() -> Vec<u8> {
    let mut m = sound_movie(60_000, 1, 1, Sizes::Fixed);
    let at = m.windows(4).position(|w| w == b"stsc").unwrap() - 4;
    let old = u32::from_be_bytes(m[at..at + 4].try_into().unwrap()) as usize;
    let mut body = full(&be(24_000));
    for chunk in 1..=24_000 {
        body.extend_from_slice(&[be(chunk), be(1), be(1)].concat());
    }
    let stsc = bx(b"stsc", &body);
    let grown = stsc.len() - old;
    m.splice(at..at + old, stsc);
    // stbl, minf, mdia, trak and moov each hold it: their sizes grow.
    for kind in [b"stbl", b"minf", b"mdia", b"trak", b"moov"] {
        let at = m.windows(4).position(|w| w == kind).unwrap() - 4;
        let size = u32::from_be_bytes(m[at..at + 4].try_into().unwrap()) as usize;
        m[at..at + 4].copy_from_slice(&be(size + grown));
    }
    m
}

/// One measured step: its name, peak bytes above the input, the input
/// size, and its limit in hundredths of the input size.
struct Row {
    name: &'static str,
    peak: usize,
    input: usize,
    limit_percent: usize,
}

fn corpus(name: &str) -> Vec<u8> {
    let path = format!(
        "{}/../../../verification/media/corpus/{name}",
        env!("CARGO_MANIFEST_DIR")
    );
    std::fs::read(&path).unwrap_or_else(|e| panic!("{path}: {e}"))
}

// req: ATT-06
/// Limits of the from-parts rows, in hundredths of the input size.
const STREAM_TABLE: usize = 8;
const STREAM_PCM: usize = 4;

/// Cleans `input` from windows of `window` bytes and says if the new file
/// is `whole`. Each part of the new file is dropped when it has been seen.
fn from_parts(input: &[u8], window: usize, whole: &[u8]) -> bool {
    let mut cleaner = Cleaner::new(input.len() as u64).unwrap();
    let mut at = 0usize;
    let mut same = true;
    while let Some(want) = cleaner.want() {
        let from = usize::try_from(want.at).unwrap();
        let len = usize::try_from(want.len).unwrap().max(window);
        let to = from.saturating_add(len).min(input.len());
        let out = cleaner.give(&input[from..to]).unwrap();
        same &= whole.get(at..at + out.len()) == Some(&out[..]);
        at += out.len();
    }
    same && at == whole.len()
}

#[test]
fn each_media_step_holds_no_more_than_its_limit() {
    // 1. Hostile claims: refused, and with almost no memory taken.
    for claimed in [u32::MAX, 1 << 28, 1 << 20, 17] {
        let input = claims_samples(claimed);
        let (out, taken) = peak(|| movie(&input));
        assert_eq!(out, Err(Refusal::Cut), "{claimed} claimed samples");
        assert!(
            taken <= 64 * 1024,
            "{claimed} claimed samples in {} bytes took {taken} bytes",
            input.len()
        );
    }

    // A hostile chunk table: the work is one pass, not chunks x entries.
    let input = many_chunk_entries();
    let started = std::time::Instant::now();
    let (out, taken) = peak(|| movie(&input));
    assert_eq!(out.map(|o| o.len()), Ok(input.len()));
    assert!(
        started.elapsed() < std::time::Duration::from_secs(2),
        "a {} byte movie took {:?}",
        input.len(),
        started.elapsed()
    );
    assert!(
        taken <= 16 * input.len(),
        "{taken} bytes for {}",
        input.len()
    );

    // 2. Honest files: the peak of each step against its limit.
    let mut rows = Vec::new();
    let mut row = |name, input: usize, limit_percent, taken: usize| {
        rows.push(Row {
            name,
            peak: taken,
            input,
            limit_percent,
        });
    };

    // A phone movie's sound is in many small samples: 8 MiB in samples of
    // 512 bytes (AAC at 128 kbit/s is about 370 bytes a sample).
    let m = sound_movie(16 * 1024, 512, 8, Sizes::Table);
    let (out, taken) = peak(|| movie(&m));
    assert_eq!(out.unwrap().len(), m.len());
    row("movie: 8 MiB, table of sizes", m.len(), 103, taken);

    // PCM sound: one size for all samples, 4 bytes each.
    let m = sound_movie(2 * 1024 * 1024, 4, 1024, Sizes::Fixed);
    let (out, taken) = peak(|| movie(&m));
    assert_eq!(out.unwrap().len(), m.len());
    row("movie: 8 MiB, PCM 4-byte samples", m.len(), 102, taken);

    let m = corpus("movie-phone.mp4");
    let (out, taken) = peak(|| movie(&m));
    out.unwrap();
    // Since round M4 the cleaner holds the file's moov beside the new one
    // while it makes it: 624 bytes more on this file, nothing on a large one.
    row("movie: corpus phone (9 kB)", m.len(), 125, taken);

    // From parts of the file (round M4): 64 KiB at a time, and each part of
    // the new file leaves at once. What is held is the tables, not the file.
    for (name, m, limit) in [
        (
            "movie from parts: 8 MiB, table",
            sound_movie(16 * 1024, 512, 8, Sizes::Table),
            STREAM_TABLE,
        ),
        (
            "movie from parts: 8 MiB, PCM",
            sound_movie(2 * 1024 * 1024, 4, 1024, Sizes::Fixed),
            STREAM_PCM,
        ),
    ] {
        let whole = movie(&m).unwrap();
        let (same, taken) = peak(|| from_parts(&m, 64 * 1024, &whole));
        assert!(same, "{name}: not the bytes of the whole-file path");
        row(name, m.len(), limit, taken);
    }

    let m = corpus("movie-pieces.mp4");
    let (out, taken) = peak(|| Pieces::new(0).piece(&m));
    out.unwrap();
    row("pieces: corpus (9 kB), one piece", m.len(), 153, taken);

    let j = corpus("jpeg-phone.jpg");
    let (out, taken) = peak(|| metadata::jpeg(&j));
    out.unwrap();
    row("jpeg: corpus phone (87 kB)", j.len(), 101, taken);

    let p = corpus("png-screenshot.png");
    let (out, taken) = peak(|| metadata::png(&p));
    out.unwrap();
    row("png: corpus screenshot (330 kB)", p.len(), 100, taken);

    // Rounds M7, M8, M10: one buffer of the size of the file (a GIF: one
    // byte more, for an end byte that the file may not have).
    let w = corpus("webp-photo.webp");
    let (out, taken) = peak(|| metadata::webp(&w));
    out.unwrap();
    row("webp: corpus photo (19 kB)", w.len(), 100, taken);

    let g = corpus("gif-moving.gif");
    let (out, taken) = peak(|| metadata::gif(&g));
    out.unwrap();
    row("gif: corpus animation (44 kB)", g.len(), 101, taken);

    let s = corpus("mp3-voice.mp3");
    let (out, taken) = peak(|| metadata::mp3(&s));
    out.unwrap();
    row("mp3: corpus voice (8 kB)", s.len(), 100, taken);

    // The core's own cipher. The page does not seal or open with it
    // since media round M2 (the browser's AES-GCM does that; the core's
    // cipher is the second cipher of the tests and of the fuzz target).
    // The page's way is measured by verification/media/bench/
    // seal_memory.mjs.
    let file = vec![7u8; 8 << 20];
    let (sealed, taken) = peak(|| seal::seal(&file).unwrap());
    row("core's seal, not the page's: 8 MiB", file.len(), 101, taken);

    let (opened, taken) =
        peak(|| seal::open(&sealed.key, &sealed.sha256, sealed.size, &sealed.blob).unwrap());
    assert_eq!(opened.len(), file.len());
    row(
        "core's open, not the page's: 8 MiB",
        file.len(),
        100,
        taken,
    );

    println!(
        "\n{:<36} {:>10} {:>10} {:>7} {:>7}",
        "step", "input", "peak", "x input", "limit"
    );
    let mut over = Vec::new();
    for r in &rows {
        let percent = r.peak * 100 / r.input;
        println!(
            "{:<36} {:>10} {:>10} {:>6}.{:02} {:>4}.{:02}",
            r.name,
            r.input,
            r.peak,
            percent / 100,
            percent % 100,
            r.limit_percent / 100,
            r.limit_percent % 100
        );
        if percent > r.limit_percent {
            over.push(r.name);
        }
    }
    assert!(over.is_empty(), "over the limit: {over:?}");
}
