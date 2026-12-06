//! Packs each JPEG given and writes `<file>.packed` beside it, for the size
//! ratchet of verification/media/check.sh. A JPEG that Lepton does not pack
//! (CMYK, for example) is sent as it is, so it gets no `.packed` file.
//! Fails (exit 1) when a packed file does not unpack to the same bytes.
//!
//! Usage: cargo run --release -p famichat_packing --example pack -- FILE...

fn main() {
    let mut failed = false;
    for path in std::env::args().skip(1) {
        let jpeg = std::fs::read(&path).unwrap_or_else(|e| panic!("{path}: {e}"));
        match famichat_packing::pack(&jpeg) {
            Some(packed) if famichat_packing::unpack(&packed).as_deref() == Some(&jpeg[..]) => {
                println!("packed {path}: {} -> {} bytes", jpeg.len(), packed.len());
                std::fs::write(format!("{path}.packed"), packed)
                    .unwrap_or_else(|e| panic!("{path}.packed: {e}"));
            }
            Some(_) => {
                println!("FAIL {path}: does not unpack to the same bytes");
                failed = true;
            }
            None => println!("not packed {path}: sent as it is"),
        }
    }
    if failed {
        std::process::exit(1);
    }
}
