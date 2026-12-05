//! The browser binding: the JSON host interface (`host`) as a JavaScript
//! class. It holds no rule; each method passes JSON through.
//!
//! The page gives the time (`now`, seconds since the Unix epoch). The random
//! bytes come from `crypto.getRandomValues`. The page saves `save()` after
//! each step, before it carries out the outputs.

use wasm_bindgen::prelude::*;

use crate::host::{Client, HostError};
use crate::store::DeviceProvider;

/// One device in the page.
#[wasm_bindgen]
pub struct Core(Client<DeviceProvider>);

fn js(error: HostError) -> JsError {
    JsError::new(&format!("{error:?}"))
}

/// Seconds as JavaScript gives them, as a whole number.
fn seconds(now: f64) -> u64 {
    if now.is_finite() && now > 0.0 {
        #[expect(
            clippy::cast_possible_truncation,
            clippy::cast_sign_loss,
            reason = "whole seconds; the value is finite and positive"
        )]
        let whole = now as u64;
        whole
    } else {
        0
    }
}

#[wasm_bindgen]
impl Core {
    /// A new device of the person `user_id`, with a new signature key.
    #[wasm_bindgen(constructor)]
    pub fn new(device_id: &str, user_id: &str) -> Result<Core, JsError> {
        Client::new(DeviceProvider::default(), device_id, user_id)
            .map(Core)
            .map_err(js)
    }

    /// The device that `save` wrote.
    pub fn load(saved: &str) -> Result<Core, JsError> {
        Client::load(saved).map(Core).map_err(js)
    }

    /// Everything the device keeps, as JSON.
    pub fn save(&self) -> String {
        self.0.save()
    }

    /// A KeyPackage, base64, for `POST /me/key_packages`.
    #[wasm_bindgen(js_name = keyPackage)]
    pub fn key_package(&self, now: f64, last_resort: bool) -> Result<String, JsError> {
        self.0.key_package(seconds(now), last_resort).map_err(js)
    }

    /// One step: an event (JSON) in, the outputs (a JSON array) out.
    pub fn step(
        &mut self,
        conversation_id: &str,
        now: f64,
        event: &str,
    ) -> Result<String, JsError> {
        self.0
            .step(conversation_id, seconds(now), event)
            .map_err(js)
    }
}
