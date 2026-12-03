//! Planted by backend/test/tooling/rust_workspace_lints_test.sh as a binary
//! of famichat_mls_validator. Each line breaks one lint of
//! `[workspace.lints]` in backend/infra/Cargo.toml.

fn stop_the_server() {
    std::process::exit(1); // clippy::exit
}

#[allow(dead_code)] // clippy::allow_attributes_without_reason
fn unused() {}

fn main() {
    let text = String::from("héllo");
    let _slice = &text[0..2]; // clippy::string_slice
    let _value = dbg!(text.len()); // clippy::dbg_macro
    let number = 1_i32;
    let pointer: *const i32 = &number;
    let _read = unsafe { *pointer }; // unsafe_code, clippy::undocumented_unsafe_blocks
    if text.is_empty() {
        todo!(); // clippy::todo
    }
    if text.len() == 3 {
        unimplemented!(); // clippy::unimplemented
    }
    stop_the_server();
}
