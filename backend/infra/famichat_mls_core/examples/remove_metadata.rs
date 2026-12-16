//! Removes the metadata of each file named on the command line with the
//! same code as the browser (`metadata::jpeg`, `metadata::png`, `metadata::webp`, `metadata::gif`, `metadata::mp3`, `metadata::heif`,
//! `movie::movie`, or `movie::pieces` for a movie in fragments) and writes
//! the result to the output folder under the same name. Used by
//! verification/media/check.sh. A refused file is listed, not written.
//!
//! Usage: cargo run --example remove_metadata -- <out dir> <file>...

use std::path::Path;

use famichat_mls_core::metadata::Refusal;
use famichat_mls_core::movie::pieces::Pieces;
use famichat_mls_core::{metadata, movie};

/// A movie in fragments, cleaned as the browser cleans a display copy that
/// is still being made: one piece for the parts before the first `moof`,
/// then one piece for each `moof` with what follows it.
fn in_pieces(bytes: &[u8]) -> Result<Vec<u8>, Refusal> {
    let mut starts = vec![0];
    let mut at = 0usize;
    while let Some(head) = bytes.get(at..at + 8) {
        let size = u32::from_be_bytes([head[0], head[1], head[2], head[3]]) as usize;
        if size < 8 {
            return Err(Refusal::Cut);
        }
        if &head[4..8] == b"moof" && at > 0 {
            starts.push(at);
        }
        at += size;
    }
    if at != bytes.len() {
        return Err(Refusal::Cut);
    }
    starts.push(bytes.len());
    let mut pieces = Pieces::new(0);
    let mut out = Vec::new();
    for pair in starts.windows(2) {
        out.extend(pieces.piece(&bytes[pair[0]..pair[1]])?);
    }
    Ok(out)
}

fn main() -> std::io::Result<()> {
    let mut args = std::env::args().skip(1);
    let out = args.next().unwrap_or_else(|| ".".into());
    for name in args {
        let mut bytes = std::fs::read(&name)?;
        let lower = name.to_lowercase();
        let result = if lower.ends_with(".jpg") || lower.ends_with(".jpeg") {
            metadata::jpeg(&bytes)
        } else if [".mp4", ".mov", ".m4v", ".3gp"]
            .iter()
            .any(|e| lower.ends_with(e))
        {
            movie::movie(&bytes).or_else(|_| in_pieces(&bytes))
        } else if lower.ends_with(".png") {
            metadata::png(&bytes)
        } else if lower.ends_with(".webp") {
            metadata::webp(&bytes)
        } else if lower.ends_with(".gif") {
            metadata::gif(&bytes)
        } else if lower.ends_with(".mp3") {
            metadata::mp3(&bytes)
        } else {
            metadata::heif(&mut bytes).map(|_| bytes)
        };
        let file = Path::new(&name).file_name().unwrap_or_default();
        match result {
            Ok(clean) => std::fs::write(Path::new(&out).join(file), clean)?,
            Err(refusal) => println!("refused {} {refusal:?}", file.to_string_lossy()),
        }
    }
    Ok(())
}
