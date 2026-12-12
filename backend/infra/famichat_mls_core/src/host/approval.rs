//! DEV-07. Only the device in front of the person supplies the request.
//! The signature covers fixed-width fields and a domain distinct from MLS.
//! See also Famichat.Chat.DeviceApproval for the wire format.
use base64::{engine::general_purpose::STANDARD as BASE64, Engine as _};
use openmls::prelude::{OpenMlsCrypto as _, OpenMlsProvider, SignatureScheme};
use serde_json::{json, Value};

use super::{base64, text, uuid, uuid_text, Client, HostError};

fn statement(account: &str, signer: &Value, target: &Value) -> Result<Vec<u8>, String> {
    let mut bytes = b"Famichat device approval v1\0".to_vec();
    bytes.extend_from_slice(&uuid(account)?.to_be_bytes());
    let mut seen = None;
    for identity in [signer, target] {
        let id = uuid(text(identity, "device_id")?)?;
        let key = base64(text(identity, "signature_key")?)?;
        if text(identity, "user_id")? != account || key.len() != 32 || seen == Some(id) {
            return Err("wrong device".into());
        }
        bytes.extend_from_slice(&id.to_be_bytes());
        bytes.extend_from_slice(&key);
        seen = Some(id);
    }
    Ok(bytes)
}

impl<P: OpenMlsProvider> Client<P> {
    /// A public identity suitable for scanning on another device.
    pub fn identity(&self) -> String {
        json!({
            "user_id": self.user_id,
            "device_id": uuid_text(self.device.me().0),
            "signature_key": BASE64.encode(self.device.signature_key()),
        })
        .to_string()
    }

    /// Sign only a same-account pairing request. No generic signing API.
    pub fn approve(&self, request: &str) -> Result<String, HostError> {
        let parse = |s: &str| {
            serde_json::from_str(s).map_err(|_| HostError::BadEvent("invalid request".into()))
        };
        let statement = statement(&self.user_id, &parse(&self.identity())?, &parse(request)?)
            .map_err(HostError::BadEvent)?;
        self.device
            .sign_approval(&statement)
            .map(|s| BASE64.encode(s))
            .ok_or_else(|| HostError::Device("approval failed".into()))
    }

    /// The caller supplies an independently trusted signer's identity.
    pub fn verifies(&self, signer: &str, request: &str, proof: &str) -> bool {
        let Ok(signer) = serde_json::from_str::<Value>(signer) else {
            return false;
        };
        let Ok(target) = serde_json::from_str::<Value>(request) else {
            return false;
        };
        let Ok(account) = text(&signer, "user_id") else {
            return false;
        };
        let Ok(bytes) = statement(account, &signer, &target) else {
            return false;
        };
        let Ok(key) = text(&signer, "signature_key").and_then(base64) else {
            return false;
        };
        let Ok(signature) = base64(proof) else {
            return false;
        };
        self.device
            .provider()
            .crypto()
            .verify_signature(SignatureScheme::ED25519, &bytes, &key, &signature)
            .is_ok()
    }

    /// Extract the real OpenMLS leaf keys before the host persists a step
    /// or publishes any output, including a retried post after a restart.
    pub fn recipients(&self, conversation_id: &str) -> Result<String, HostError> {
        let id = uuid(conversation_id).map_err(HostError::BadEvent)?;
        let Some(conversation) = self.conversations.get(&id) else {
            return Ok("[]".to_owned());
        };
        let keys = self
            .device
            .recipient_keys(conversation)
            .map_err(|e| HostError::Device(format!("{e:?}")))?;
        let recipients: Vec<_> = keys
            .into_iter()
            .map(|(device, key)| json!([uuid_text(device.0), BASE64.encode(key)]))
            .collect();
        Ok(Value::Array(recipients).to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::DeviceProvider;

    fn client(id: u128, user: u128) -> Client<DeviceProvider> {
        Client::new(DeviceProvider::default(), &uuid_text(id), &uuid_text(user)).unwrap()
    }

    #[test]
    fn approval_binds_both_device_ids_both_keys_and_the_account() {
        let a = client(1, 10);
        let b = client(2, 10);
        let observer = client(3, 20);
        let signature = a.approve(&b.identity()).unwrap();
        let valid = |left: &Client<DeviceProvider>, right: &Client<DeviceProvider>| {
            observer.verifies(&left.identity(), &right.identity(), &signature)
        };
        assert!(valid(&a, &b));
        assert!(!valid(&b, &a));
        assert!(!valid(&client(1, 10), &b));
        assert!(!valid(&a, &client(2, 10)));
        for (from, to) in [(1, 4), (2, 4), (10, 20)] {
            let change = |s: String| s.replace(&uuid_text(from), &uuid_text(to));
            assert!(!observer.verifies(&change(a.identity()), &change(b.identity()), &signature));
        }
        assert!(a.approve(&observer.identity()).is_err());
        assert!(a.approve(&a.identity()).is_err());
        assert!(a.approve("{}").is_err());
        assert!(!observer.verifies(&a.identity(), &b.identity(), "broken"));
    }
}
