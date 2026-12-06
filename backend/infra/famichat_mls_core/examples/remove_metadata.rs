//! Removes the metadata of each file named on the command line with the
//! same code as the browser (`metadata::jpeg`, `metadata::png`, `metadata::heif`,
//! `movie::movie`) and writes
//! the result to the output folder under the same name. Used by
//! verification/media/check.sh. A refused file is listed, not written.
//!
//! Usage: cargo run --example remove_metadata -- <out dir> <file>...

use std::path::Path;

use famichat_mls_core::{metadata, movie};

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
            movie::movie(&bytes)
        } else if lower.ends_with(".png") {
            metadata::png(&bytes)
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
