//! Planted by backend/test/tooling/rust_workspace_lints_test.sh as a binary
//! of famichat_mls_validator, the server crate. It names client types that
//! hold private keys, which infra/mls_validator/clippy.toml bans.

use openmls::group::MlsGroup;
use openmls_rust_crypto::OpenMlsRustCrypto;

fn main() {
    let provider = OpenMlsRustCrypto::default();
    let group: Option<MlsGroup> = None;
    let _unused = (provider, group);
}
