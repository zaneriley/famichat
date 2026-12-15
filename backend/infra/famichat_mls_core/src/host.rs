//! The JSON interface between the core and a host: the browser (WASM) or a
//! test host on the server side. One call is one step.
//!
//! The interface speaks the server's API, so a host only moves JSON between
//! the core and the server:
//!
//! - An event carries a server answer as the API gives it: a row of
//!   `GET /conversations/:id/messages`, the data of `GET .../roster` or the
//!   details of a `stale` error, a Welcome of `GET .../welcomes`, or the
//!   data of `POST .../key_packages/claim`.
//! - An output to post carries the body of `POST .../messages` as it is.
//!
//! A message is one message event (`content`): the host sends a `text` or
//! an `attachment`, and a shown message has the same fields. An application
//! post that carries an attachment names its blob in `blob_ids`, so that the
//! server ties the blob to the message (ATT-01).
//!
//! Ids are UUID strings, bytes are base64, and a row is named by its
//! `message_seq`. The core counts rows from 0, the server from 1: this
//! module is the one place that converts between them.
//!
//! The host gives the time. The provider gives the random bytes.

use std::collections::BTreeMap;

mod approval;

use base64::{engine::general_purpose::STANDARD as BASE64, Engine as _};
use openmls::prelude::OpenMlsProvider;
use serde_json::{json, Value};

use crate::content::{
    self, Attachment, BlobId, DisplayCopy, FileRef, MessageEvent, Packing, Piece,
};
use crate::decide::{ClientMessageId, DeviceId, DeviceSet, Epoch, LogPosition, Report, Roster};
use crate::execute::{Conversation, Device, Event, Output, RosterVersion, ServerRow};
use crate::store::DeviceProvider;

/// Why the host's call was refused. Nothing changed.
#[derive(Debug, PartialEq, Eq)]
pub enum HostError {
    /// The event is not JSON of a known shape. The text names the field.
    BadEvent(String),
    /// The device could not be made.
    Device(String),
}

/// One device with its conversations, kept in memory by the host.
pub struct Client<P: OpenMlsProvider> {
    device: Device<P>,
    user_id: String,
    conversations: BTreeMap<u128, Conversation>,
}

impl<P: OpenMlsProvider> Client<P> {
    /// A new device of the person `user_id`, with a new signature key.
    pub fn new(provider: P, device_id: &str, user_id: &str) -> Result<Self, HostError> {
        let me = DeviceId(uuid(device_id).map_err(HostError::BadEvent)?);
        let device = Device::new(provider, me).map_err(|e| HostError::Device(format!("{e:?}")))?;
        Ok(Self {
            device,
            user_id: user_id.to_owned(),
            conversations: BTreeMap::new(),
        })
    }

    /// A KeyPackage, base64, for `POST /me/key_packages`.
    pub fn key_package(&self, now: u64, last_resort: bool) -> Result<String, HostError> {
        self.device
            .key_package(now, last_resort)
            .map(|bytes| BASE64.encode(bytes))
            .map_err(|e| HostError::Device(format!("{e:?}")))
    }

    /// One step of the conversation `conversation_id`. `event` is one JSON
    /// object; the answer is a JSON array of outputs, in order.
    pub fn step(
        &mut self,
        conversation_id: &str,
        now: u64,
        event: &str,
    ) -> Result<String, HostError> {
        let id = uuid(conversation_id).map_err(HostError::BadEvent)?;
        let event: Value =
            serde_json::from_str(event).map_err(|e| HostError::BadEvent(e.to_string()))?;
        let event = self.event(&event).map_err(HostError::BadEvent)?;
        let device = &self.device;
        let conversation = self
            .conversations
            .entry(id)
            .or_insert_with(|| device.open(&id.to_be_bytes()));
        let outputs = device.step(conversation, now, event);
        // A post of an attachment names its blobs: the file's, then the
        // display copy's. A follow also names the message it follows, so
        // the server ties its blobs to that message (ATT-10). The core keeps
        // each unsent message until its row is read, so the bytes are there.
        let ties_of = |id: &ClientMessageId| match conversation
            .texts
            .get(id)
            .and_then(|b| content::decode(b))
        {
            Some(MessageEvent::Attachment(attachment)) => Ties {
                blobs: attachment
                    .file
                    .map(|f| f.blob)
                    .into_iter()
                    .chain(attachment.display.map(|d| d.blob))
                    .collect(),
                follows: None,
            },
            Some(MessageEvent::Follow {
                target,
                display,
                file,
            }) => Ties {
                blobs: file
                    .map(|f| f.blob)
                    .into_iter()
                    .chain(display.map(|d| d.blob))
                    .collect(),
                follows: Some(target),
            },
            Some(MessageEvent::Piece { target, piece }) => Ties {
                blobs: vec![piece.file.blob],
                follows: Some(target),
            },
            _ => Ties::default(),
        };
        Ok(Value::Array(outputs.iter().map(|o| output(o, &ties_of)).collect()).to_string())
    }

    fn event(&self, event: &Value) -> Result<Event, String> {
        Ok(match text(event, "type")? {
            "new_conversation" => Event::NewConversation,
            "row" => row(field(event, "row")?)?,
            "roster" => {
                let (roster, version, _) = self.roster(field(event, "state")?)?;
                Event::Roster { roster, version }
            }
            "stale" => {
                let (roster, version, epoch) = self.roster(field(event, "state")?)?;
                Event::Stale {
                    epoch,
                    roster,
                    version,
                }
            }
            "rejected" => {
                Event::Rejected(ClientMessageId(uuid(text(event, "client_message_id")?)?))
            }
            "send" => {
                let message = match (
                    event.get("text"),
                    event.get("attachment"),
                    event.get("follow").or(event.get("piece")),
                ) {
                    (Some(_), None, None) => MessageEvent::Text {
                        text: text(event, "text")?.to_owned(),
                        reply_to: None,
                        mentions: Vec::new(),
                    },
                    (None, Some(given), None) => MessageEvent::Attachment(attachment(given)?),
                    (None, None, Some(given)) if event.get("piece").is_some() => {
                        if event.get("follow").is_some() {
                            return Err("send: a follow or a piece, not both".to_owned());
                        }
                        MessageEvent::Piece {
                            target: ClientMessageId(uuid(text(given, "target")?)?),
                            piece: piece(given)?,
                        }
                    }
                    (None, None, Some(given)) => {
                        let (display, file) = follow_parts(given)?;
                        MessageEvent::Follow {
                            target: ClientMessageId(uuid(text(given, "target")?)?),
                            display: display.map(Box::new),
                            file,
                        }
                    }
                    _ => return Err("send: one of text, attachment, follow or piece".to_owned()),
                };
                Event::Send {
                    id: ClientMessageId(uuid(text(event, "client_message_id")?)?),
                    text: content::encode(&message).ok_or("send: breaks a message rule")?,
                }
            }
            "wait_elapsed" => Event::WaitElapsed,
            "retry" => Event::Retry,
            "key_packages" => {
                let mut claimed = Vec::new();
                for item in list(event, "claimed")? {
                    // A device with no KeyPackage left gets none.
                    if let Some(Value::String(bytes)) = item.get("key_package") {
                        claimed.push((DeviceId(uuid(text(item, "device_id")?)?), base64(bytes)?));
                    }
                }
                Event::KeyPackages(claimed)
            }
            "welcome" => {
                let welcome = field(event, "welcome")?;
                Event::Welcome {
                    position: position(welcome)?,
                    bytes: base64(text(welcome, "welcome")?)?,
                }
            }
            other => return Err(format!("type: unknown {other}")),
        })
    }

    /// The roster answer: the data of `GET .../roster`, or the details of a
    /// `stale` error.
    fn roster(&self, state: &Value) -> Result<(Roster, RosterVersion, Epoch), String> {
        let mut devices = DeviceSet::new();
        let mut own_person = DeviceSet::new();
        for entry in list(state, "roster")? {
            let device = DeviceId(uuid(text(entry, "device_id")?)?);
            devices.insert(device);
            if text(entry, "user_id")? == self.user_id {
                own_person.insert(device);
            }
        }
        // The last row at that time is the end of the old group's rows.
        let orphaned = match state.get("group_orphaned") {
            Some(Value::Bool(true)) => Some(LogPosition::new(number(state, "latest_message_seq")?)),
            _ => None,
        };
        // `null` while there is no group.
        let epoch = Epoch::new(
            state
                .get("security_epoch")
                .and_then(Value::as_u64)
                .unwrap_or(0),
        );
        Ok((
            Roster {
                devices,
                own_person,
                orphaned,
            },
            RosterVersion(number(state, "roster_version")?),
            epoch,
        ))
    }
}

/// A row of `GET /conversations/:id/messages`.
fn row(row: &Value) -> Result<Event, String> {
    let position = position(row)?;
    Ok(match text(row, "kind")? {
        "application" | "commit" => Event::Row(ServerRow {
            position,
            epoch: Epoch::new(number(row, "epoch")?),
            sender: DeviceId(uuid(text(row, "sender_device_id")?)?),
            id: ClientMessageId(uuid(text(row, "client_message_id")?)?),
            bytes: base64(text(row, "ciphertext")?)?,
        }),
        "system" => Event::SystemRow {
            position,
            closes: text(row, "event")? == "closed",
        },
        "tombstone" => Event::Tombstone {
            position,
            id: ClientMessageId(uuid(text(row, "client_message_id")?)?),
        },
        other => return Err(format!("kind: unknown {other}")),
    })
}

/// What a post asks the server to tie: its blobs, and for a follow the
/// message they belong to.
#[derive(Default)]
struct Ties {
    blobs: Vec<BlobId>,
    follows: Option<ClientMessageId>,
}

fn output(output: &Output, ties_of: &dyn Fn(&ClientMessageId) -> Ties) -> Value {
    match output {
        Output::PostMessage { id, bytes, .. } => {
            let ties = ties_of(id);
            let blob_ids: Vec<String> = ties.blobs.iter().map(|b| uuid_text(b.0)).collect();
            let mut body = json!({
                "kind": "application",
                "ciphertext": BASE64.encode(bytes),
                "client_message_id": uuid_text(id.0),
                "blob_ids": blob_ids,
            });
            if let (Some(target), Some(body)) = (ties.follows, body.as_object_mut()) {
                body.insert("follows".into(), uuid_text(target.0).into());
            }
            json!({ "type": "post", "body": body })
        }
        Output::PostCommit {
            id,
            bytes,
            welcome,
            group_info,
            adds,
            removes,
            ..
        } => {
            let mut body = serde_json::Map::new();
            body.insert("kind".into(), "commit".into());
            body.insert("ciphertext".into(), BASE64.encode(bytes).into());
            body.insert("client_message_id".into(), uuid_text(id.0).into());
            body.insert("welcome_device_ids".into(), devices(adds).into());
            body.insert("removed_device_ids".into(), devices(removes).into());
            if let Some(welcome) = welcome {
                body.insert("welcome".into(), BASE64.encode(welcome).into());
            }
            if let Some(group_info) = group_info {
                body.insert("group_info".into(), BASE64.encode(group_info).into());
            }
            json!({ "type": "post", "body": body })
        }
        Output::ClaimKeyPackages(set) => json!({
            "type": "claim_key_packages",
            "body": { "device_ids": devices(set) },
        }),
        Output::StartWait => json!({ "type": "start_wait" }),
        // Rows after `from`: their seq is larger than its position.
        Output::FetchLog { from } => json!({ "type": "fetch_log", "after": from.get() }),
        Output::FetchRoster => json!({ "type": "fetch_roster" }),
        Output::FetchWelcome => json!({ "type": "fetch_welcome" }),
        Output::Show {
            position,
            sender,
            id,
            text,
        } => {
            let mut shown = serde_json::Map::new();
            shown.insert("type".into(), "show".into());
            shown.insert("message_seq".into(), seq(*position).into());
            shown.insert("sender_device_id".into(), uuid_text(sender.0).into());
            shown.insert("client_message_id".into(), uuid_text(id.0).into());
            // Edits and reactions are not shown yet; bytes that are no
            // message event show nothing.
            let event = content::decode(text);
            if !content::starts_message(event.as_ref()) {
                shown.insert("hidden".into(), true.into());
            }
            match event {
                Some(MessageEvent::Text { text, .. }) => {
                    shown.insert("text".into(), text.into());
                }
                Some(MessageEvent::Attachment(attachment)) => {
                    shown.insert("text".into(), attachment.caption.clone().into());
                    shown.insert("attachment".into(), attachment_json(&attachment));
                }
                // What follows an earlier attachment: the page puts it on
                // that attachment (same sender) and shows no message for it.
                Some(MessageEvent::Follow {
                    target,
                    display,
                    file,
                }) => {
                    shown.insert(
                        "follow".into(),
                        json!({
                            "target": uuid_text(target.0),
                            "display": display.as_deref().map(display_json),
                            "file": file.as_ref().map(|f| Value::Object(file_json(Some(f)))),
                        }),
                    );
                }
                // One more piece of an earlier attachment's display copy:
                // the page puts it with that attachment's pieces.
                Some(MessageEvent::Piece { target, piece }) => {
                    let mut given = piece_json(&piece);
                    given.insert("target".into(), uuid_text(target.0).into());
                    shown.insert("piece".into(), Value::Object(given));
                }
                _ => {}
            }
            Value::Object(shown)
        }
        Output::Sent { position, id } => json!({
            "type": "sent",
            "message_seq": seq(*position),
            "client_message_id": uuid_text(id.0),
        }),
        Output::WelcomeRefused => json!({ "type": "welcome_refused" }),
        Output::Stopped(report) => json!({ "type": "stopped", "report": report_name(*report) }),
    }
}

fn report_name(report: Report) -> &'static str {
    match report {
        Report::BadCommit => "bad_commit",
        Report::BadRow => "bad_row",
        Report::OwnCommitUnknown => "own_commit_unknown",
        Report::CounterFull => "counter_full",
        Report::LocalError => "local_error",
        Report::Closed => "closed",
    }
}

fn devices(set: &DeviceSet) -> Vec<String> {
    set.iter().map(|device| uuid_text(device.0)).collect()
}

/// The server's `message_seq` of a position: one more.
fn seq(position: LogPosition) -> u64 {
    position.get().saturating_add(1)
}

/// The position of a row from its `message_seq` (1 or more).
fn position(row: &Value) -> Result<LogPosition, String> {
    number(row, "message_seq")?
        .checked_sub(1)
        .map(LogPosition::new)
        .ok_or_else(|| "message_seq: 0".to_owned())
}

fn field<'v>(value: &'v Value, name: &str) -> Result<&'v Value, String> {
    value.get(name).ok_or_else(|| format!("{name}: missing"))
}

fn text<'v>(value: &'v Value, name: &str) -> Result<&'v str, String> {
    field(value, name)?
        .as_str()
        .ok_or_else(|| format!("{name}: not a string"))
}

fn number(value: &Value, name: &str) -> Result<u64, String> {
    field(value, name)?
        .as_u64()
        .ok_or_else(|| format!("{name}: not a number"))
}

fn list<'v>(value: &'v Value, name: &str) -> Result<&'v Vec<Value>, String> {
    field(value, name)?
        .as_array()
        .ok_or_else(|| format!("{name}: not a list"))
}

/// An attachment as the host gives it in `send`. `content::encode` checks
/// the rules of each field.
/// A null `blob` means the file follows (`MessageEvent::Follow`).
fn attachment(given: &Value) -> Result<Attachment, String> {
    let small = |name: &str| -> Result<u32, String> {
        u32::try_from(number(given, name)?).map_err(|_| format!("{name}: too large"))
    };
    Ok(Attachment {
        file: match given.get("blob") {
            None | Some(Value::Null) => None,
            Some(_) => Some(file_ref(given)?),
        },
        mime: text(given, "mime")?.to_owned(),
        name: text(given, "name")?.to_owned(),
        width: small("width")?,
        height: small("height")?,
        duration_ms: small("duration_ms")?,
        preview: base64(text(given, "preview")?)?,
        inline: match given.get("inline") {
            None | Some(Value::Null) => Vec::new(),
            Some(_) => base64(text(given, "inline")?)?,
        },
        display: match given.get("display") {
            None | Some(Value::Null) => None,
            Some(display) => Some(Box::new(display_copy(display)?)),
        },
        caption: text(given, "caption")?.to_owned(),
    })
}

/// The display copy and the file of a follow, as the host gives them (each
/// may be null).
fn follow_parts(given: &Value) -> Result<(Option<DisplayCopy>, Option<FileRef>), String> {
    Ok((
        match given.get("display") {
            None | Some(Value::Null) => None,
            Some(display) => Some(display_copy(display)?),
        },
        match given.get("file") {
            None | Some(Value::Null) => None,
            Some(file) => Some(file_ref(file)?),
        },
    ))
}

/// What a follow brings, put on the attachment it follows, by the rule of
/// `content::follow_into`. Both are JSON as `step` shows them; the caller
/// has checked that they have the same sender. The new attachment, or None
/// when the follow adds nothing.
pub fn follow_into(attachment: &str, follow: &str) -> Result<Option<String>, HostError> {
    let parse = |text: &str| -> Result<Value, HostError> {
        serde_json::from_str(text).map_err(|e| HostError::BadEvent(e.to_string()))
    };
    let mut attachment = self::attachment(&parse(attachment)?).map_err(HostError::BadEvent)?;
    let (display, file) = follow_parts(&parse(follow)?).map_err(HostError::BadEvent)?;
    Ok(
        content::follow_into(&mut attachment, display.as_ref(), file.as_ref())
            .then(|| attachment_json(&attachment).to_string()),
    )
}

/// A piece of a display copy as the host gives it: index, last, file.
fn piece(given: &Value) -> Result<Piece, String> {
    Ok(Piece {
        index: u8::try_from(number(given, "index")?).map_err(|_| "index: too large")?,
        last: field(given, "last")?
            .as_bool()
            .ok_or("last: not true or false")?,
        file: file_ref(field(given, "file")?)?,
    })
}

fn piece_json(piece: &Piece) -> serde_json::Map<String, Value> {
    let mut out = serde_json::Map::new();
    out.insert("index".into(), piece.index.into());
    out.insert("last".into(), piece.last.into());
    out.insert("file".into(), Value::Object(file_json(Some(&piece.file))));
    out
}

/// A piece put with the pieces of its attachment, by the rule of
/// `content::piece_into`. `pieces` is a JSON list of pieces and `piece` a
/// piece, as `step` shows them; the caller has checked that the piece and
/// the attachment have the same sender. The new list, or None when the
/// piece adds nothing.
pub fn piece_into(pieces: &str, piece: &str) -> Result<Option<String>, HostError> {
    let parse = |text: &str| -> Result<Value, HostError> {
        serde_json::from_str(text).map_err(|e| HostError::BadEvent(e.to_string()))
    };
    let given = parse(pieces)?;
    let mut list = given
        .as_array()
        .ok_or_else(|| HostError::BadEvent("pieces: not a list".into()))?
        .iter()
        .map(self::piece)
        .collect::<Result<Vec<Piece>, String>>()
        .map_err(HostError::BadEvent)?;
    let new = self::piece(&parse(piece)?).map_err(HostError::BadEvent)?;
    if !(1..=content::MAX_PIECES).contains(&new.index) || new.file.packing != Packing::None {
        return Err(HostError::BadEvent("piece: breaks a message rule".into()));
    }
    Ok(content::piece_into(&mut list, &new).then(|| {
        Value::Array(list.iter().map(|p| Value::Object(piece_json(p))).collect()).to_string()
    }))
}

/// Where a file is, as the host gives it: blob, key, sha256, size, packing.
fn file_ref(given: &Value) -> Result<FileRef, String> {
    let bytes32 = |name: &str| -> Result<[u8; 32], String> {
        base64(text(given, name)?)?
            .try_into()
            .map_err(|_| format!("{name}: not 32 bytes"))
    };
    Ok(FileRef {
        blob: BlobId(uuid(text(given, "blob")?)?),
        key: bytes32("key")?,
        sha256: bytes32("sha256")?,
        size: number(given, "size")?,
        packing: packing(given)?,
    })
}

fn file_json(file: Option<&FileRef>) -> serde_json::Map<String, Value> {
    let mut out = serde_json::Map::new();
    out.insert(
        "blob".into(),
        file.map_or(Value::Null, |f| uuid_text(f.blob.0).into()),
    );
    out.insert(
        "key".into(),
        file.map_or(Value::Null, |f| BASE64.encode(f.key).into()),
    );
    out.insert(
        "sha256".into(),
        file.map_or(Value::Null, |f| BASE64.encode(f.sha256).into()),
    );
    out.insert("size".into(), file.map_or(Value::Null, |f| f.size.into()));
    out.insert(
        "packing".into(),
        file.map_or(Value::Null, |f| packing_json(f.packing)),
    );
    out
}

/// The display copy of an attachment as the host gives it.
fn display_copy(given: &Value) -> Result<DisplayCopy, String> {
    let bytes32 = |name: &str| -> Result<[u8; 32], String> {
        base64(text(given, name)?)?
            .try_into()
            .map_err(|_| format!("display.{name}: not 32 bytes"))
    };
    let small = |name: &str| -> Result<u32, String> {
        u32::try_from(number(given, name)?).map_err(|_| format!("display.{name}: too large"))
    };
    Ok(DisplayCopy {
        blob: BlobId(uuid(text(given, "blob")?)?),
        key: bytes32("key")?,
        sha256: bytes32("sha256")?,
        size: number(given, "size")?,
        mime: text(given, "mime")?.to_owned(),
        width: small("width")?,
        height: small("height")?,
        packing: packing(given)?,
    })
}

/// The packing that the host gives: null (or none) or "lepton".
fn packing(given: &Value) -> Result<Packing, String> {
    match given.get("packing") {
        None | Some(Value::Null) => Ok(Packing::None),
        Some(Value::String(name)) if name == "lepton" => Ok(Packing::Lepton),
        Some(_) => Err("packing: not null or \"lepton\"".into()),
    }
}

fn packing_json(packing: Packing) -> Value {
    match packing {
        Packing::None => Value::Null,
        Packing::Lepton => json!("lepton"),
    }
}

fn display_json(d: &DisplayCopy) -> Value {
    json!({
        "blob": uuid_text(d.blob.0),
        "key": BASE64.encode(d.key),
        "sha256": BASE64.encode(d.sha256),
        "size": d.size,
        "mime": d.mime,
        "width": d.width,
        "height": d.height,
        "packing": packing_json(d.packing),
    })
}

/// An attachment for the host: the file's fields (null while it follows),
/// then the rest.
fn attachment_json(attachment: &Attachment) -> Value {
    let mut out = file_json(attachment.file.as_ref());
    let rest = json!({
        "mime": attachment.mime,
        "name": attachment.name,
        "width": attachment.width,
        "height": attachment.height,
        "duration_ms": attachment.duration_ms,
        "preview": BASE64.encode(&attachment.preview),
        "inline": BASE64.encode(&attachment.inline),
        "display": attachment.display.as_deref().map(display_json),
        "caption": attachment.caption,
    });
    if let Value::Object(rest) = rest {
        out.extend(rest);
    }
    Value::Object(out)
}

fn base64(text: &str) -> Result<Vec<u8>, String> {
    BASE64.decode(text).map_err(|_| "base64".to_owned())
}

const SAVED_FORM: u64 = 1;

impl Client<DeviceProvider> {
    /// Everything this device keeps, as JSON: its keys and group secrets
    /// (the OpenMLS store) and the state of each conversation. The host
    /// saves it after each step, before it carries out the outputs, in a
    /// place only this device reads (the browser: IndexedDB).
    pub fn save(&self) -> String {
        let store: Vec<Value> = self
            .device
            .provider()
            .entries()
            .iter()
            .map(|(k, v)| json!([BASE64.encode(k), BASE64.encode(v)]))
            .collect();
        let conversations: serde_json::Map<String, Value> = self
            .conversations
            .iter()
            .map(|(id, c)| (uuid_text(*id), BASE64.encode(c.to_saved()).into()))
            .collect();
        json!({
            "form": SAVED_FORM,
            "device_id": uuid_text(self.device.me().0),
            "user_id": self.user_id,
            "signature_key": BASE64.encode(self.device.signature_key()),
            "store": store,
            "conversations": conversations,
        })
        .to_string()
    }

    /// The device that `save` wrote, after a restart.
    pub fn load(saved: &str) -> Result<Self, HostError> {
        let saved: Value =
            serde_json::from_str(saved).map_err(|e| HostError::BadEvent(e.to_string()))?;
        let bad = HostError::BadEvent;
        if number(&saved, "form").map_err(bad)? != SAVED_FORM {
            return Err(HostError::BadEvent("form: unknown".to_owned()));
        }
        let mut entries = Vec::new();
        for entry in list(&saved, "store").map_err(bad)? {
            let (Some(Value::String(k)), Some(Value::String(v))) = (entry.get(0), entry.get(1))
            else {
                return Err(HostError::BadEvent("store: entry".to_owned()));
            };
            entries.push((base64(k).map_err(bad)?, base64(v).map_err(bad)?));
        }
        let me = DeviceId(uuid(text(&saved, "device_id").map_err(bad)?).map_err(bad)?);
        let signature_key = base64(text(&saved, "signature_key").map_err(bad)?).map_err(bad)?;
        let device = Device::load(DeviceProvider::from_entries(entries), me, &signature_key)
            .map_err(|e| HostError::Device(format!("{e:?}")))?;
        let mut conversations = BTreeMap::new();
        let Some(Value::Object(saved_conversations)) = saved.get("conversations") else {
            return Err(HostError::BadEvent("conversations: missing".to_owned()));
        };
        for (id, form) in saved_conversations {
            let form = form
                .as_str()
                .ok_or_else(|| HostError::BadEvent("conversations: not a string".to_owned()))?;
            let conversation =
                Conversation::from_saved(&base64(form).map_err(bad)?).ok_or_else(|| {
                    HostError::BadEvent(format!("conversation {id}: not a saved form"))
                })?;
            conversations.insert(uuid(id).map_err(bad)?, conversation);
        }
        Ok(Self {
            device,
            user_id: text(&saved, "user_id").map_err(bad)?.to_owned(),
            conversations,
        })
    }
}

/// A UUID string, as the server writes it, to its 128 bits.
fn uuid(text: &str) -> Result<u128, String> {
    let hex: String = text.chars().filter(|c| *c != '-').collect();
    let dashes_in_place = text.len() == 36
        && [8, 13, 18, 23]
            .iter()
            .all(|&i| text.as_bytes().get(i) == Some(&b'-'));
    if !dashes_in_place || hex.len() != 32 || !hex.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(format!("uuid: {text}"));
    }
    u128::from_str_radix(&hex, 16).map_err(|_| format!("uuid: {text}"))
}

/// 128 bits as a lower-case UUID string.
fn uuid_text(value: u128) -> String {
    format!(
        "{:08x}-{:04x}-{:04x}-{:04x}-{:012x}",
        value >> 96,
        (value >> 80) & 0xffff,
        (value >> 64) & 0xffff,
        (value >> 48) & 0xffff,
        value & 0xffff_ffff_ffff
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_uuid_goes_there_and_back() {
        let text = "db6ede30-6993-53f2-8266-30fe2bb9c372";
        assert_eq!(uuid_text(uuid(text).unwrap()), text);
        assert_eq!(uuid_text(uuid(&text.to_uppercase()).unwrap()), text);
        assert!(uuid("db6ede30699353f2826630fe2bb9c372").is_err());
        assert!(uuid("db6ede30-6993-53f2-8266-30fe2bb9c37").is_err());
        assert!(uuid("db6ede30-6993-53f2-8266-30fe2bb9c37g").is_err());
        assert!(uuid("+b6ede30-6993-53f2-8266-30fe2bb9c372").is_err());
    }

    fn photo(mime: &str) -> Attachment {
        Attachment {
            file: None,
            mime: mime.to_owned(),
            name: "a".to_owned(),
            width: 4,
            height: 3,
            duration_ms: 0,
            preview: vec![1],
            inline: vec![0xff, 0xd8, 0xff, 0xe0],
            display: None,
            caption: String::new(),
        }
    }

    fn follow_json(display: bool, packing: Packing) -> String {
        let file = FileRef {
            blob: BlobId(7),
            key: [1; 32],
            sha256: [2; 32],
            size: 100,
            packing,
        };
        let copy = DisplayCopy {
            blob: BlobId(8),
            key: [3; 32],
            sha256: [4; 32],
            size: 50,
            mime: "image/jpeg".to_owned(),
            width: 2,
            height: 1,
            packing: Packing::None,
        };
        json!({
            "target": uuid_text(1),
            "display": display.then(|| display_json(&copy)),
            "file": Value::Object(file_json(Some(&file))),
        })
        .to_string()
    }

    // req: ATT-10
    #[test]
    fn the_page_puts_a_follow_on_its_attachment_by_the_core_rule() {
        let jpeg = attachment_json(&photo("image/jpeg")).to_string();
        let filled = follow_into(&jpeg, &follow_json(true, Packing::Lepton))
            .unwrap()
            .expect("the first follow fills both parts");
        let a = attachment(&serde_json::from_str(&filled).unwrap()).unwrap();
        assert_eq!(a.file.as_ref().map(|f| f.blob), Some(BlobId(7)));
        assert_eq!(a.display.as_ref().map(|d| d.blob), Some(BlobId(8)));
        // A second follow adds nothing: the first wins.
        assert_eq!(
            follow_into(&filled, &follow_json(true, Packing::None)).unwrap(),
            None
        );

        // A packed file never goes on a PNG, as in the fold.
        let png = attachment_json(&photo("image/png")).to_string();
        assert_eq!(
            follow_into(&png, &follow_json(false, Packing::Lepton)).unwrap(),
            None
        );
        assert!(follow_into(&png, &follow_json(false, Packing::None))
            .unwrap()
            .is_some());
        assert!(follow_into("{}", &follow_json(false, Packing::None)).is_err());
    }

    // req: NTF-02
    #[test]
    fn the_display_decision_stays_on_the_device() {
        let id = ClientMessageId(1);
        let show = |text| {
            output(
                &Output::Show {
                    position: LogPosition::new(0),
                    sender: DeviceId(2),
                    id,
                    text,
                },
                &|_| Ties::default(),
            )
        };
        let edit = MessageEvent::Edit {
            target: ClientMessageId(3),
            text: "later".into(),
        };
        assert_eq!(show(content::encode(&edit).unwrap())["hidden"], true);
        assert_eq!(show(Vec::new())["hidden"], true);

        let post = Output::PostMessage {
            id,
            epoch: Epoch::new(1),
            bytes: vec![1, 2, 3],
        };
        assert_eq!(
            output(&post, &|_| Ties::default())["body"],
            json!({
                "kind": "application",
                "client_message_id": uuid_text(id.0),
                "ciphertext": "AQID",
                "blob_ids": []
            })
        );
    }

    #[test]
    fn seq_is_position_plus_one() {
        let row = json!({ "message_seq": 1 });
        assert_eq!(position(&row), Ok(LogPosition::new(0)));
        assert_eq!(seq(LogPosition::new(0)), 1);
        assert!(position(&json!({ "message_seq": 0 })).is_err());
    }
}
