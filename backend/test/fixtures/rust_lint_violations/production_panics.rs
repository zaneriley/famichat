//! Planted by backend/test/tooling/rust_clippy_ratchet_test.sh as a binary
//! of famichat_mls_validator. Each line is a new finding for
//! `./run rust:clippy:ratchet`.

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let first = args.first().cloned().unwrap(); // clippy::unwrap_used
    let second = &args[1]; // clippy::indexing_slicing
    println!("{first} {second}"); // clippy::print_stdout
}
