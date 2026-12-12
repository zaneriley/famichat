//! One ordered queue for outgoing text and attachments. The browser holds the
//! file bytes and runs the effects returned by [`step`]. The queue has no
//! storage, clock or network access.
//!
//! * Each submission has a stable client message ID, including on retry.
//! * Text carries its own body. A file can only request an upload by ID.
//! * Only one entry may be sending. Reconnect can repeat the same request.
//! * Text leaves on server display or explicit discard after failure.
//!   File completion covers all parts. A single part's reply is insufficient.
//!   A person may remove a queued or failed file before completion.
//!
//! See tests/model.rs for text delivery and tests/mixed.rs for mixed queues.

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

/// Keep the existing text wire format. Only one of body or file is valid.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(untagged, deny_unknown_fields)]
pub enum Payload {
    Text { body: String },
    File { file: FileRef },
}

/// The entry ID is the reference. No filename or bytes cross this boundary.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FileRef {}

/// One message that the server list does not show yet.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Entry {
    pub cid: String,
    #[serde(flatten)]
    pub payload: Payload,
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
/// time, status and reason are read loosely.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct StoredEntry {
    pub cid: String,
    #[serde(flatten)]
    pub payload: Payload,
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
    /// The caller supplies the ID and the content at submit time.
    Submit {
        cid: String,
        #[serde(flatten)]
        payload: Payload,
        #[serde(default, deserialize_with = "loose_millis")]
        at: Option<u64>,
    },
    /// Remove local work. This cannot recall a completed send.
    CancelFile {
        cid: String,
    },
    /// All parts of this transfer are done.
    Uploaded {
        cid: String,
    },
    /// The transfer stopped, possibly after a disconnect.
    FileFailed {
        cid: String,
        reason: Option<String>,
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
    /// Look up the file by ID. Never send a text if it is missing.
    Upload { cid: String },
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

    let is_text = |id: &str| {
        entries
            .iter()
            .any(|e| e.cid == id && matches!(e.payload, Payload::Text { .. }))
    };
    match event {
        Event::Submit { cid, payload, at } => {
            let blank = matches!(&payload, Payload::Text{body} if body.trim().is_empty());
            if !blank && status_of(entries, &cid).is_none() {
                entries.push(Entry {
                    cid,
                    payload,
                    at,
                    status: Status::Queued,
                    reason: None,
                });
            }
        }
        Event::CancelFile { cid } => entries.retain(|e| {
            !(e.cid == cid
                && matches!(e.payload, Payload::File { .. })
                && matches!(e.status, Status::Queued | Status::Failed))
        }),
        Event::Uploaded { cid } => {
            entries.retain(|e| !(e.cid == cid && matches!(e.payload, Payload::File { .. })))
        }
        // A disconnect can requeue a file while its transfer is still running.
        Event::FileFailed { cid, reason } => {
            if let Some(e) = entries
                .iter_mut()
                .find(|e| e.cid == cid && matches!(e.payload, Payload::File { .. }))
            {
                e.status = Status::Failed;
                e.reason = reason;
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
                    payload: item.payload,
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

        Event::Ack { cid } if is_text(&cid) => {
            if matches!(status_of(entries, &cid), Some(status) if status != Status::Acked) {
                set_status(entries, &cid, Status::Acked, None);
            }
        }

        Event::Reject { cid, reason } if is_text(&cid) => {
            if status_of(entries, &cid) == Some(Status::Sending) {
                set_status(entries, &cid, Status::Failed, reason);
            }
        }

        Event::Timeout { cid } if is_text(&cid) => {
            if status_of(entries, &cid) == Some(Status::Sending) {
                set_status(entries, &cid, Status::Queued, None);
            }
        }

        // This can come before the reply (after a reconnect, for example).
        Event::Shown { cid } if is_text(&cid) => entries.retain(|entry| entry.cid != cid),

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

        Event::Ack { .. }
        | Event::Timeout { .. }
        | Event::Reject { .. }
        | Event::Shown { .. }
        | Event::Unknown => {}
    }

    next
}

/// Send the oldest queued entry, and only when nothing is in flight.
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
            let cid = next.cid.clone();
            let effect = match &next.payload {
                Payload::Text { body } => Effect::Send {
                    cid,
                    body: body.clone(),
                },
                Payload::File { .. } => Effect::Upload { cid },
            };
            (state, vec![effect])
        }
    }
}

/// The next state and the effects to run.
pub fn step(state: &State, event: Event) -> (State, Vec<Effect>) {
    pump(apply(state, event))
}

/// Text for local storage. The browser persists files with their bytes in IndexedDB.
pub fn stored_entries(state: &State) -> Vec<Entry> {
    state
        .entries
        .iter()
        .filter(|entry| {
            entry.status != Status::Acked && matches!(entry.payload, Payload::Text { .. })
        })
        .cloned()
        .collect()
}
