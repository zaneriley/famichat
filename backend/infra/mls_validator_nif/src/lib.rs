//! The NIF functions of `Famichat.Chat.MlsValidator` (step S3, ADR 013).
//!
//! A thin wrapper of `famichat_mls_validator::check`. The functions run on a
//! dirty CPU scheduler. A panic becomes an Erlang exception (the release
//! profile keeps `panic = "unwind"` for this reason).
//!
//! Return values:
//!
//!   * `{:ok, value}` or `{:error, code, detail}`, where `code` is an atom from
//!     `check::Error::code` and `detail` is text for logs.
//!   * Devices are named by their MLS signature keys (binaries).

use famichat_mls_validator::check;
use rustler::{Atom, Binary, Encoder, Env, OwnedBinary, Term};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        signature_key,
        credential,
        not_after,
        group_id,
        epoch,
        new_epoch,
        sender,
        added,
        removed,
        members,
    }
}

fn bin<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut owned = OwnedBinary::new(bytes.len());
    owned.as_mut_slice().copy_from_slice(bytes);
    owned.release(env).encode(env)
}

fn bins<'a>(env: Env<'a>, list: &[Vec<u8>]) -> Term<'a> {
    list.iter()
        .map(|bytes| bin(env, bytes))
        .collect::<Vec<Term<'a>>>()
        .encode(env)
}

fn map<'a>(env: Env<'a>, pairs: &[(Atom, Term<'a>)]) -> Term<'a> {
    let pairs: Vec<(Term<'a>, Term<'a>)> = pairs
        .iter()
        .map(|(key, value)| (key.encode(env), *value))
        .collect();
    Term::map_from_pairs(env, &pairs).expect("map with unique keys")
}

fn error<'a>(env: Env<'a>, error: check::Error) -> Term<'a> {
    let code = Atom::from_str(env, error.code()).expect("atom");
    (atoms::error(), code, error.detail()).encode(env)
}

fn group_summary_term<'a>(env: Env<'a>, summary: &check::GroupSummary) -> Term<'a> {
    map(
        env,
        &[
            (atoms::group_id(), bin(env, &summary.group_id)),
            (atoms::epoch(), summary.epoch.encode(env)),
            (atoms::members(), bins(env, &summary.members)),
        ],
    )
}

/// `check_key_package(bytes)` →
/// `{:ok, %{signature_key, credential, not_after}}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn check_key_package<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match check::check_key_package(bytes.as_slice()) {
        Ok(info) => (
            atoms::ok(),
            map(
                env,
                &[
                    (atoms::signature_key(), bin(env, &info.signature_key)),
                    (atoms::credential(), bin(env, &info.credential)),
                    (atoms::not_after(), info.not_after.encode(env)),
                ],
            ),
        )
            .encode(env),
        Err(e) => error(env, e),
    }
}

/// `start_group(group_info)` → `{:ok, {state, %{group_id, epoch, members}}}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn start_group<'a>(env: Env<'a>, group_info: Binary<'a>) -> Term<'a> {
    match check::start_group(group_info.as_slice()) {
        Ok((state, summary)) => (
            atoms::ok(),
            (bin(env, &state), group_summary_term(env, &summary)),
        )
            .encode(env),
        Err(e) => error(env, e),
    }
}

/// `apply_commit(state, commit)` →
/// `{:ok, {new_state, %{epoch, new_epoch, sender, added, removed, members}}}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn apply_commit<'a>(env: Env<'a>, state: Binary<'a>, commit: Binary<'a>) -> Term<'a> {
    match check::apply_commit(state.as_slice(), commit.as_slice()) {
        Ok((new_state, summary)) => (
            atoms::ok(),
            (
                bin(env, &new_state),
                map(
                    env,
                    &[
                        (atoms::epoch(), summary.epoch.encode(env)),
                        (atoms::new_epoch(), summary.new_epoch.encode(env)),
                        (atoms::sender(), bin(env, &summary.sender)),
                        (atoms::added(), bins(env, &summary.added)),
                        (atoms::removed(), bins(env, &summary.removed)),
                        (atoms::members(), bins(env, &summary.members)),
                    ],
                ),
            ),
        )
            .encode(env),
        Err(e) => error(env, e),
    }
}

/// `group_summary(state)` → `{:ok, %{group_id, epoch, members}}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn group_summary<'a>(env: Env<'a>, state: Binary<'a>) -> Term<'a> {
    match check::group_summary(state.as_slice()) {
        Ok(summary) => (atoms::ok(), group_summary_term(env, &summary)).encode(env),
        Err(e) => error(env, e),
    }
}

rustler::init!("Elixir.Famichat.Chat.MlsValidator");
