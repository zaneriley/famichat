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
    /// A text message that the browser can save in local storage.
    Text {
        /// The exact text to send.
        body: String,
    },
    /// An attachment stored separately with its caption.
    File {
        /// An empty marker. The entry ID identifies the stored file.
        file: FileRef,
    },
}

/// The entry ID is the reference. No filename or bytes cross this boundary.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct FileRef {}

/// One message that the server list does not show yet.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Entry {
    /// The stable client message ID.
    pub cid: String,
    /// The original submission.
    #[serde(flatten)]
    pub payload: Payload,
    /// Time of submit in milliseconds. Used only to sort entries after a reload.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<u64>,
    /// The current delivery state.
    pub status: Status,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    /// Failure code for the retry or removal prompt.
    pub reason: Option<String>,
}

/// The ordered queue and connection status for one conversation.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct State {
    /// Entries in submission order.
    pub entries: Vec<Entry>,
    /// Whether to issue new delivery requests.
    pub online: bool,
}

/// An entry read from storage after a reload. Storage is not trusted, so
/// time, status and reason are read loosely.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct StoredEntry {
    /// The stable client message ID.
    pub cid: String,
    /// The original submission.
    #[serde(flatten)]
    pub payload: Payload,
    /// Optional submission time in milliseconds.
    #[serde(default, deserialize_with = "loose_millis")]
    pub at: Option<u64>,
    #[serde(default, deserialize_with = "loose_text")]
    /// Failed entries still require user action after a reload.
    pub status: Option<String>,
    #[serde(default, deserialize_with = "loose_text")]
    /// Failure code for the retry or removal prompt.
    pub reason: Option<String>,
}

/// An input from the composer, storage, connection or delivery adapter.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Event {
    /// The caller supplies the ID and the content at submit time.
    Submit {
        /// The affected client message ID.
        cid: String,
        #[serde(flatten)]
        /// Either the typed text or a reference to a stored file.
        payload: Payload,
        #[serde(default, deserialize_with = "loose_millis")]
        /// Local submission time in milliseconds.
        at: Option<u64>,
    },
    /// Remove local work. This cannot recall a completed send.
    CancelFile {
        /// The affected client message ID.
        cid: String,
    },
    /// All parts of this transfer are done.
    Uploaded {
        /// The affected client message ID.
        cid: String,
    },
    /// The transfer stopped, possibly after a disconnect.
    FileFailed {
        /// The affected client message ID.
        cid: String,
        /// The failure code, if available.
        reason: Option<String>,
    },
    /// Entries loaded from storage after a reload. They keep their order.
    Restore {
        /// Older submissions in their original order.
        entries: Vec<StoredEntry>,
    },
    /// A connection is ready for delivery.
    Online,
    /// The connection closed. Keep unfinished work for retry.
    Offline,
    /// The server stored the message.
    Ack {
        /// The affected client message ID.
        cid: String,
    },
    /// The server refused the message.
    Reject {
        /// The affected client message ID.
        cid: String,
        #[serde(default, deserialize_with = "loose_text")]
        /// The failure code, if available.
        reason: Option<String>,
    },
    /// No reply in time. The same `cid` is sent again.
    Timeout {
        /// The affected client message ID.
        cid: String,
    },
    /// The server list now shows this message.
    Shown {
        /// The affected client message ID.
        cid: String,
    },
    /// The person asked to send a failed message again.
    Retry {
        /// The affected client message ID.
        cid: String,
    },
    /// The person removed a failed message.
    Discard {
        /// The affected client message ID.
        cid: String,
    },
    /// An event that this version does not know. It changes nothing.
    #[serde(other)]
    Unknown,
}

/// Work the browser must perform after applying a transition.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Effect {
    /// Look up the file by ID. Never send a text if it is missing.
    Upload {
        /// The transfer to start or resume.
        cid: String,
    },
    /// Push this message to the server.
    Send {
        /// The original client message ID, also used on retries.
        cid: String,
        /// Text from the submission.
        body: String,
    },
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
