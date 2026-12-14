//! Test-only adapter for scripts/check-mls-suite.mjs. Synthetic state crosses
//! the local pipe so the native device reopens its save after every step.
use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use famichat_mls_core::{execute::CIPHERSUITE, host::Client, store::DeviceProvider};
use famichat_mls_validator::check;
use serde_json::{json, Value};
use std::io;

fn main() -> Result<(), Box<dyn std::error::Error>> {
    assert_eq!(CIPHERSUITE, check::CIPHERSUITE);
    assert_eq!(u16::from(CIPHERSUITE), 0x004f);
    let args: Value = serde_json::from_reader(io::stdin().lock())?;
    let field = |name: &str| {
        args[name]
            .as_str()
            .ok_or(io::Error::from(io::ErrorKind::InvalidInput))
    };
    if args.get("commit").is_some() {
        let (state, initial) = check::start_group(&B64.decode(field("group_info")?)?)
            .map_err(|_| io::Error::from(io::ErrorKind::InvalidData))?;
        let (state, change) = check::apply_commit(&state, &B64.decode(field("commit")?)?)
            .map_err(|_| io::Error::from(io::ErrorKind::InvalidData))?;
        let after = check::group_summary(&state)
            .map_err(|_| io::Error::from(io::ErrorKind::InvalidData))?;
        assert_eq!(change.members, after.members);
        assert_eq!(change.epoch, initial.epoch);
        assert_eq!(change.new_epoch, after.epoch);
        let keys = |members: Vec<Vec<u8>>| {
            members
                .iter()
                .map(|key| B64.encode(key))
                .collect::<Vec<_>>()
        };
        println!(
            "{}",
            json!({"before":keys(initial.members),"after":keys(after.members),
          "epochs":[initial.epoch,after.epoch],"added":keys(change.added),"removed":keys(change.removed)})
        );
    } else if let Some(package) = args["package"].as_str() {
        let bytes = B64.decode(package)?;
        let key = check::check_key_package(&bytes)
            .ok()
            .map(|info| B64.encode(info.signature_key));
        println!("{}", json!(key));
    } else {
        let now = args["now"]
            .as_u64()
            .ok_or(io::Error::from(io::ErrorKind::InvalidInput))?;
        let mut client = match args["saved"].as_str() {
            Some(save) => Client::load(save),
            None => Client::new(DeviceProvider::default(), field("device")?, field("user")?),
        }
        .map_err(|_| io::Error::from(io::ErrorKind::InvalidData))?;
        let conversation = field("conversation")?;
        let output = if let Some(event) = args["event"].as_str() {
            client.step(conversation, now, event)
        } else {
            client.key_package(now, false)
        }
        .map_err(|_| io::Error::from(io::ErrorKind::InvalidData))?;
        let recipients = client
            .recipients(conversation)
            .map_err(|_| io::Error::from(io::ErrorKind::InvalidData))?;
        println!(
            "{}",
            json!({"saved":client.save(),"output":output,"identity":client.identity(),"recipients":recipients})
        );
    }
    Ok(())
}
