//! Outbox: the sender's list of messages that the server has not yet shown.
//!
//! This crate is pure. It has no socket, no clock and no storage.
//! [`step`] takes a state and an event and returns the next state and the
//! effects to run. The browser hook (`assets/js/hooks/message_channel_hook.js`)
//! runs the effects and feeds events back. `tests/model.rs` runs this same
//! function against a model server and a faulty network, for every order of
//! events inside a bound.
//!
//! Rules (each one has a planted-bug test that fails without it):
//!   1. The text is an argument of `submit`. It is never read from a copy.
//!   2. Each message gets one client message id (`cid`) for its whole life.
//!      A retry sends the same `cid`, so the server stores it once.
//!   3. Only one message is in flight. The next one waits for the reply.
//!      Without this, a late request from a dead connection can break order.
//!   4. An entry leaves the outbox only when the server list shows it
//!      (`shown`), or when the person discards a failed entry.

use serde::{Deserialize, Deserializer, Serialize};

pub mod abi;

/// Where an entry is in its life.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Status {
    /// Waiting for its turn or for the connection.
    Queued,
    /// Sent on this connection, no reply yet.
    Sending,
    /// The server stored it; the server list does not show it yet.
    Acked,
    /// The server refused it; it stays visible until retry or discard.
    Failed,
}

/// One message that the server list does not show yet.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Entry {
    pub cid: String,
    pub body: String,
    /// Time of submit in milliseconds. Used only to sort entries after a reload.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
    pub status: Status,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct State {
    pub entries: Vec<Entry>,
    pub online: bool,
}

/// An entry read from storage after a reload. Storage is not trusted, so
/// every field except `cid` and `body` is read loosely.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct StoredEntry {
    pub cid: String,
    pub body: String,
    #[serde(default, deserialize_with = "loose_millis")]
    pub at: Option<u64>,
    #[serde(default, deserialize_with = "loose_text")]
    pub status: Option<String>,
    #[serde(default, deserialize_with = "loose_text")]
    pub reason: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Event {
    /// The person sent `body`. The caller makes the `cid`.
    Submit {
        cid: String,
        body: String,
        #[serde(default, deserialize_with = "loose_millis")]
        at: Option<u64>,
    },
    /// Entries loaded from storage after a reload. They keep their order.
    Restore {
        entries: Vec<StoredEntry>,
    },
    Online,
    Offline,
    /// The server stored the message.
    Ack {
        cid: String,
    },
    /// The server refused the message.
    Reject {
        cid: String,
        #[serde(default, deserialize_with = "loose_text")]
        reason: Option<String>,
    },
    /// No reply in time. The same `cid` is sent again.
    Timeout {
        cid: String,
    },
    /// The server list now shows this message.
    Shown {
        cid: String,
    },
    /// The person asked to send a failed message again.
    Retry {
        cid: String,
    },
    /// The person removed a failed message.
    Discard {
        cid: String,
    },
    /// An event that this version does not know. It changes nothing.
    #[serde(other)]
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Effect {
    /// Push this message to the server.
    Send { cid: String, body: String },
}

fn loose_millis<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<u64>, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(value.as_u64())
}

fn loose_text<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<String>, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(value.as_str().map(str::to_owned))
}

fn set_status(entries: &mut [Entry], cid: &str, status: Status, reason: Option<String>) {
    if let Some(entry) = entries.iter_mut().find(|entry| entry.cid == cid) {
        entry.status = status;
        entry.reason = reason;
    }
}

fn status_of(entries: &[Entry], cid: &str) -> Option<Status> {
    entries
        .iter()
        .find(|entry| entry.cid == cid)
        .map(|entry| entry.status)
}

fn requeue_sending(entries: &mut [Entry]) {
    for entry in entries.iter_mut() {
        if entry.status == Status::Sending {
            entry.status = Status::Queued;
        }
    }
}

fn apply(state: &State, event: Event) -> State {
    let mut next = state.clone();
    let entries = &mut next.entries;

    match event {
        Event::Submit { cid, body, at } => {
            let blank = body.trim().is_empty();
            let known = status_of(entries, &cid).is_some();
            if !blank && !known {
                entries.push(Entry {
                    cid,
                    body,
                    at,
                    status: Status::Queued,
                    reason: None,
                });
            }
        }

        Event::Restore { entries: stored } => {
            let mut restored: Vec<Entry> = Vec::new();
            for item in stored {
                let known = status_of(entries, &item.cid).is_some()
                    || status_of(&restored, &item.cid).is_some();
                if known {
                    continue;
                }
                let failed = item.status.as_deref() == Some("failed");
                restored.push(Entry {
                    cid: item.cid,
                    body: item.body,
                    at: item.at,
                    status: if failed {
                        Status::Failed
                    } else {
                        Status::Queued
                    },
                    reason: if failed { item.reason } else { None },
                });
            }
            restored.append(entries);
            *entries = restored;
        }

        Event::Online => {
            next.online = true;
            requeue_sending(entries);
        }

        Event::Offline => {
            next.online = false;
            requeue_sending(entries);
        }

        Event::Ack { cid } => {
            if matches!(status_of(entries, &cid), Some(status) if status != Status::Acked) {
                set_status(entries, &cid, Status::Acked, None);
            }
        }

        Event::Reject { cid, reason } => {
            if status_of(entries, &cid) == Some(Status::Sending) {
                set_status(entries, &cid, Status::Failed, reason);
            }
        }

        Event::Timeout { cid } => {
            if status_of(entries, &cid) == Some(Status::Sending) {
                set_status(entries, &cid, Status::Queued, None);
            }
        }

        // This can come before the reply (after a reconnect, for example).
        Event::Shown { cid } => entries.retain(|entry| entry.cid != cid),

        Event::Retry { cid } => {
            if status_of(entries, &cid) == Some(Status::Failed) {
                set_status(entries, &cid, Status::Queued, None);
            }
        }

        Event::Discard { cid } => {
            if status_of(entries, &cid) == Some(Status::Failed) {
                entries.retain(|entry| entry.cid != cid);
            }
        }

        Event::Unknown => {}
    }

    next
}

/// Rule 3: send the oldest queued entry, and only when nothing is in flight.
fn pump(mut state: State) -> (State, Vec<Effect>) {
    let in_flight = state
        .entries
        .iter()
        .any(|entry| entry.status == Status::Sending);
    if !state.online || in_flight {
        return (state, Vec::new());
    }

    match state
        .entries
        .iter_mut()
        .find(|entry| entry.status == Status::Queued)
    {
        None => (state, Vec::new()),
        Some(next) => {
            next.status = Status::Sending;
            let effect = Effect::Send {
                cid: next.cid.clone(),
                body: next.body.clone(),
            };
            (state, vec![effect])
        }
    }
}

/// The next state and the effects to run.
pub fn step(state: &State, event: Event) -> (State, Vec<Effect>) {
    pump(apply(state, event))
}

/// The entries to keep across a reload. An acked entry is on the server.
pub fn stored_entries(state: &State) -> Vec<Entry> {
    state
        .entries
        .iter()
        .filter(|entry| entry.status != Status::Acked)
        .cloned()
        .collect()
}
