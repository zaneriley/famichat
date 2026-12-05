//! What a message says, and what a person sees (MSG-06, MSG-07, MSG-10,
//! MSG-11).
//!
//! The server holds only encrypted bytes, so these rules live on the device.
//! A device puts one `MessageEvent` in the bytes that MLS encrypts (`encode`), and
//! reads it back (`decode`). `fold` turns the log of one conversation into
//! the messages a person sees:
//!
//! - A reply names the client message id of an earlier text in the same log.
//!   If that text is not there (erased, or never sent), the reply shows a
//!   stub (`Reply::Gone`).
//! - An edit counts only when its sender is the person who sent the text.
//!   The last edit in the log wins. An edit of an erased text does nothing.
//! - A reaction is one per person, per emoji, per text. The last reaction
//!   event in the log for that person and emoji wins.
//! - A mention names a person. Only members are kept.
//!
//! Unsend has no event here: the server erases the entry (ADR 014), and the
//! erased row comes to `fold` as a row with no event.
//!
//! Like `decide`, this module is pure (scripts/lint/rust-decide-purity.sh).

#![deny(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic
)]

use crate::decide::{ClientMessageId, LogPosition};
use std::collections::{BTreeMap, BTreeSet};

/// A person: the user id that the server gives for the sender's device.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct PersonId(pub u128);

/// The most people that one text can mention.
pub const MAX_MENTIONS: usize = 32;
/// The most bytes in the emoji of a reaction.
pub const MAX_EMOJI_BYTES: usize = 32;

/// One message event (lexicon): the one item inside an encrypted message.
///
/// `repr(u8)` gives the enum a plain tag. Without it, `Option<MessageEvent>`
/// keeps its tag in a `String` capacity, and Kani 0.68 cannot build that.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum MessageEvent {
    /// A new text. It can reply to an earlier text and mention people.
    Text {
        /// The words. Not empty.
        text: String,
        /// The client message id of the earlier text that this replies to.
        reply_to: Option<ClientMessageId>,
        /// The people named, each once, at most `MAX_MENTIONS`.
        mentions: Vec<PersonId>,
    },
    /// New words for an earlier text of the same person.
    Edit {
        /// The client message id of the text.
        target: ClientMessageId,
        /// The new words. Not empty.
        text: String,
    },
    /// Put an emoji on a text (`on`), or take it back.
    Reaction {
        /// The client message id of the text.
        target: ClientMessageId,
        /// 1 to `MAX_EMOJI_BYTES` bytes.
        emoji: String,
        /// True to put the emoji on, false to take it back.
        on: bool,
    },
}

const VERSION: u8 = 1;
const TEXT: u8 = 1;
const EDIT: u8 = 2;
const REACT: u8 = 3;

/// The bytes of an event, or `None` when the event breaks a rule of `decode`
/// (empty words, a long emoji, too many mentions or one person twice).
/// `decode` of the bytes gives the same event back.
pub fn encode(event: &MessageEvent) -> Option<Vec<u8>> {
    let mut out = vec![VERSION];
    match event {
        MessageEvent::Text {
            text,
            reply_to,
            mentions,
        } => {
            out.push(TEXT);
            match reply_to {
                None => out.push(0),
                Some(target) => {
                    out.push(1);
                    out.extend_from_slice(&target.0.to_be_bytes());
                }
            }
            out.push(u8::try_from(mentions.len()).ok()?);
            for person in mentions {
                out.extend_from_slice(&person.0.to_be_bytes());
            }
            out.extend_from_slice(text.as_bytes());
        }
        MessageEvent::Edit { target, text } => {
            out.push(EDIT);
            out.extend_from_slice(&target.0.to_be_bytes());
            out.extend_from_slice(text.as_bytes());
        }
        MessageEvent::Reaction { target, emoji, on } => {
            out.push(REACT);
            out.extend_from_slice(&target.0.to_be_bytes());
            out.push(u8::from(*on));
            out.extend_from_slice(emoji.as_bytes());
        }
    }
    // The rules are in one place: `decode`.
    (decode(&out).as_ref() == Some(event)).then_some(out)
}

/// The event in these bytes, or `None` when they are not an event.
///
/// Each event has one encoding: when `decode` gives an event, `encode` of it
/// gives the same bytes. So the bytes that a person signed have one meaning.
/// Text and edit words are not empty; an emoji has 1 to `MAX_EMOJI_BYTES`
/// bytes; mentions are at most `MAX_MENTIONS`, each person once.
pub fn decode(bytes: &[u8]) -> Option<MessageEvent> {
    let mut reader = Reader(bytes);
    if reader.byte()? != VERSION {
        return None;
    }
    match reader.byte()? {
        TEXT => {
            let reply_to = match reader.byte()? {
                0 => None,
                1 => Some(ClientMessageId(reader.id()?)),
                _ => return None,
            };
            let count = usize::from(reader.byte()?);
            if count > MAX_MENTIONS {
                return None;
            }
            let mut mentions = Vec::with_capacity(count);
            for _ in 0..count {
                let person = PersonId(reader.id()?);
                if mentions.contains(&person) {
                    return None;
                }
                mentions.push(person);
            }
            Some(MessageEvent::Text {
                text: reader.words()?,
                reply_to,
                mentions,
            })
        }
        EDIT => {
            let target = ClientMessageId(reader.id()?);
            Some(MessageEvent::Edit {
                target,
                text: reader.words()?,
            })
        }
        REACT => {
            let target = ClientMessageId(reader.id()?);
            let on = match reader.byte()? {
                0 => false,
                1 => true,
                _ => return None,
            };
            let emoji = reader.words()?;
            if emoji.len() > MAX_EMOJI_BYTES {
                return None;
            }
            Some(MessageEvent::Reaction { target, emoji, on })
        }
        _ => None,
    }
}

struct Reader<'a>(&'a [u8]);

impl Reader<'_> {
    fn byte(&mut self) -> Option<u8> {
        let (first, rest) = self.0.split_first()?;
        self.0 = rest;
        Some(*first)
    }

    fn id(&mut self) -> Option<u128> {
        let (id, rest) = self.0.split_at_checked(16)?;
        self.0 = rest;
        Some(u128::from_be_bytes(id.try_into().ok()?))
    }

    /// The rest of the bytes, as words that are not empty.
    fn words(&mut self) -> Option<String> {
        let rest = std::mem::take(&mut self.0);
        if rest.is_empty() {
            return None;
        }
        String::from_utf8(rest.to_vec()).ok()
    }
}

/// One row of the log, as the device read it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Row {
    /// The position of the row in the log.
    pub position: LogPosition,
    /// The client message id of the row.
    pub id: ClientMessageId,
    /// The person of the device that sent the row.
    pub author: PersonId,
    /// `None` for a row that the server erased, or for bytes that are not
    /// a message event.
    pub event: Option<MessageEvent>,
}

/// What a reply shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Reply {
    /// The earlier text that it replies to.
    To(ClientMessageId),
    /// A stub: the text is not in the log, or was erased.
    Gone,
}

/// One text, as a person sees it.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Shown {
    /// The position of the text in the log.
    pub position: LogPosition,
    /// The client message id of the text.
    pub id: ClientMessageId,
    /// The person who sent the text.
    pub author: PersonId,
    /// The words of the last edit by the author, or of the text.
    pub text: String,
    /// True when an edit by the author counted.
    pub edited: bool,
    /// What the reply shows, for a text that replies.
    pub reply: Option<Reply>,
    /// The mentioned people who are members, in the order written.
    pub mentions: Vec<PersonId>,
    /// Each emoji, with the people whose last event for it is `on`.
    pub reactions: BTreeMap<String, BTreeSet<PersonId>>,
}

/// The texts that a person sees, in log order.
///
/// `rows` is the log in position order. A row whose position is not after
/// the row before it, or whose id came before, changes nothing: the server
/// gives each position and each client message id once.
pub fn fold(rows: &[Row], is_member: impl Fn(PersonId) -> bool) -> Vec<Shown> {
    let mut shown: Vec<Shown> = Vec::new();
    let mut texts: BTreeMap<ClientMessageId, usize> = BTreeMap::new();
    let mut seen: BTreeSet<ClientMessageId> = BTreeSet::new();
    let mut last: Option<LogPosition> = None;
    for row in rows {
        if last.is_some_and(|last| row.position <= last) || !seen.insert(row.id) {
            continue;
        }
        last = Some(row.position);
        let text_of = |target: &ClientMessageId| texts.get(target).copied();
        match &row.event {
            None => {}
            Some(MessageEvent::Text {
                text,
                reply_to,
                mentions,
            }) => {
                let reply = reply_to.map(|target| match text_of(&target) {
                    Some(_) => Reply::To(target),
                    None => Reply::Gone,
                });
                texts.insert(row.id, shown.len());
                shown.push(Shown {
                    position: row.position,
                    id: row.id,
                    author: row.author,
                    text: text.clone(),
                    edited: false,
                    reply,
                    mentions: mentions.iter().copied().filter(|p| is_member(*p)).collect(),
                    reactions: BTreeMap::new(),
                });
            }
            Some(MessageEvent::Edit { target, text }) => {
                if let Some(item) = text_of(target).and_then(|i| shown.get_mut(i)) {
                    if item.author == row.author {
                        item.text.clone_from(text);
                        item.edited = true;
                    }
                }
            }
            Some(MessageEvent::Reaction { target, emoji, on }) => {
                if let Some(item) = text_of(target).and_then(|i| shown.get_mut(i)) {
                    let people = item.reactions.entry(emoji.clone()).or_default();
                    if *on {
                        people.insert(row.author);
                    } else {
                        people.remove(&row.author);
                    }
                    if people.is_empty() {
                        item.reactions.remove(emoji);
                    }
                }
            }
        }
    }
    shown
}

#[cfg(test)]
mod cases;
#[cfg(test)]
mod model;

#[cfg(kani)]
mod proofs {
    use super::{decode, encode};

    /// Every byte string up to 24 bytes decodes without a panic, and an event
    /// that decodes encodes back to the same bytes (one meaning per bytes).
    /// 24 bytes cover a reaction with a short emoji, an edit with words, and
    /// a text with a reply.
    #[kani::proof]
    #[kani::unwind(26)]
    fn decode_is_total_and_canonical() {
        let all: [u8; 24] = kani::any();
        let bytes = all.get(..usize::from(kani::any::<u8>())).unwrap_or(&[]);
        if let Some(event) = decode(bytes) {
            assert!(encode(&event).as_deref() == Some(bytes));
        }
    }
}
