//! Cleans each PDF named on the command line with the same code as the
//! browser and writes the result to the output folder under the same
//! name. Used by verification/media/check.sh. A file that is not written
//! again (locked, signed, refused) is listed, not written.
//!
//! Usage: cargo run -p famichat_pdf --example clean_pdf -- <out dir> <file>...

use famichat_pdf::{clean, problems, Outcome};
use std::path::Path;
use std::time::Instant;

fn main() -> std::io::Result<()> {
    let mut args = std::env::args().skip(1);
    let out_dir = args.next().unwrap_or_default();
    for path in args {
        let input = std::fs::read(&path)?;
        let name = Path::new(&path)
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        let start = Instant::now();
        let outcome = clean(&input);
        let ms = start.elapsed().as_millis();
        match outcome {
            Outcome::Clean(bytes) => {
                let left = problems(&bytes);
                let again = clean(&bytes) == Outcome::Clean(bytes.clone());
                std::fs::write(Path::new(&out_dir).join(&name), &bytes)?;
                println!(
                    "clean {name}: {} -> {} bytes, {ms} ms, problems {left:?}, second pass same: {again}",
                    input.len(),
                    bytes.len()
                );
            }
            Outcome::Locked => println!("locked {name}: sent as it is"),
            Outcome::Signed => println!("signed {name}: sent as it is"),
            Outcome::Refused => println!("refused {name}"),
        }
    }
    Ok(())
}
