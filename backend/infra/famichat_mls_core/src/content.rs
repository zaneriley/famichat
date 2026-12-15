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
//! - Hide (MSG-08) is for this person only and lives on the device: the
//!   server stores nothing. A hidden text is not shown, a reply to it shows
//!   `Reply::Hidden`, and its edits and reactions still count, so showing it
//!   again shows it as everyone else sees it.
//!
//! - An attachment (ATT-03) is a text whose words are its caption, with the
//!   file named by its blob, key and hash (`seal`). Replies, edits (of the
//!   caption), reactions and hide work on it as on a text.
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

/// The most bytes in the media type of an attachment.
pub const MAX_MIME_BYTES: usize = 127;
/// The most bytes in the name of an attached file.
pub const MAX_NAME_BYTES: usize = 255;
/// The most bytes in the preview of an attachment: a ThumbHash (about 25
/// bytes) of the picture.
pub const MAX_PREVIEW_BYTES: usize = 64;

/// The most bytes in the inline copy of an attachment: it goes inside the
/// message, and an application message is at most 64 KiB on the server.
pub const MAX_INLINE_BYTES: usize = 60_000;

/// The most pieces of one display copy (video loop V7). A sender makes each
/// piece at least twice as large as the one before when few are left, so
/// 16 pieces hold any movie.
pub const MAX_PIECES: u8 = 16;

/// The id of a blob: the encrypted bytes of a file on the server.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct BlobId(pub u128);

/// A file in a message (ATT-03). The server never reads it: it is inside
/// the encrypted message, like a text.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct Attachment {
    /// Where the file is, or `None` when it follows in a `Follow` event of
    /// the same person: the message then goes before the file is packed
    /// and uploaded (photo loop round 6). `None` needs a display copy or an
    /// inline copy to show meanwhile.
    pub file: Option<FileRef>,
    /// The media type that the sender gives, for example `image/jpeg`:
    /// 1 to `MAX_MIME_BYTES` printable ASCII bytes with one `/`. A device
    /// checks the real type in the bytes before it shows a file.
    pub mime: String,
    /// The file name, or empty: at most `MAX_NAME_BYTES`, no control or
    /// direction characters, no `/` or `\\`, not `.` or `..`.
    pub name: String,
    /// Pixels across and down, or 0 when not a picture or video.
    pub width: u32,
    /// See `width`.
    pub height: u32,
    /// Milliseconds of sound or video, or 0.
    pub duration_ms: u32,
    /// A ThumbHash of the picture (`preview`), drawn as a blur before any
    /// file arrives, or empty: at most `MAX_PREVIEW_BYTES`.
    pub preview: Vec<u8>,
    /// A small JPEG of the picture inside the message itself, shown before
    /// any blob arrives (photo loop round 8), or empty: at most
    /// `MAX_INLINE_BYTES`, and it starts with the JPEG start bytes.
    pub inline: Vec<u8>,
    /// The display copy of a picture (media spec R3, the named lossy
    /// exception): a smaller copy in its own blob, shown first, or `None`
    /// when the file itself is small enough to show.
    pub display: Option<Box<DisplayCopy>>,
    /// Words with the file, or empty.
    pub caption: String,
}

/// Where a file is: its blob, the key and SHA-256 of the blob, the size of
/// the blob, and how the blob holds the file.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct FileRef {
    /// The blob on the server.
    pub blob: BlobId,
    /// The key of this file only (`seal`).
    pub key: [u8; 32],
    /// The SHA-256 of the blob. A device opens the blob only if it matches.
    pub sha256: [u8; 32],
    /// The size of the blob's plaintext (`seal`).
    pub size: u64,
    /// How the blob holds the file: as it is, or packed. The receiver
    /// unpacks a packed blob to the file before it shows or keeps it.
    pub packing: Packing,
}

impl std::fmt::Debug for FileRef {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // The key never goes to a log.
        f.debug_struct("FileRef")
            .field("blob", &self.blob)
            .field("size", &self.size)
            .field("packing", &self.packing)
            .finish_non_exhaustive()
    }
}

/// How a blob holds its file. `size` and `sha256` of an attachment are
/// always of the blob.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Packing {
    /// The blob is the file.
    #[default]
    None,
    /// The blob is a JPEG packed with Lepton (`infra/packing`), which gives
    /// the same JPEG again byte for byte. Only `image/jpeg` is packed.
    Lepton,
}

/// One more piece of a movie's display copy (video loop V7): the copy
/// leaves the sender in pieces while its encoder runs. The display copy
/// itself is the first piece; the bytes of piece 1, 2, ... go after it, in
/// that order, each in a blob of its own with its own key and SHA-256.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Piece {
    /// 1 to `MAX_PIECES`: its place after the display copy.
    pub index: u8,
    /// True for the last piece: the copy is whole when this piece and each
    /// piece before it are here.
    pub last: bool,
    /// Where the piece is. It is never packed.
    pub file: FileRef,
}

/// Puts a piece with the pieces of its attachment: only if no piece with
/// its index is there yet (the first wins). The pieces stay in index order.
/// The caller checks that the piece and the attachment have the same
/// author. True if the pieces changed. `fold` and the page (wasm
/// `pieceInto`) both use this rule.
pub fn piece_into(pieces: &mut Vec<Piece>, piece: &Piece) -> bool {
    match pieces.binary_search_by_key(&piece.index, |p| p.index) {
        Ok(_) => false,
        Err(at) => {
            pieces.insert(at, piece.clone());
            true
        }
    }
}

/// The display copy of an attachment: a smaller picture in a blob of its
/// own, sealed with its own key. Its blob is never the file's blob.
#[derive(Clone, PartialEq, Eq, Hash)]
pub struct DisplayCopy {
    /// The blob on the server.
    pub blob: BlobId,
    /// The key of this copy only (`seal`).
    pub key: [u8; 32],
    /// The SHA-256 of the blob.
    pub sha256: [u8; 32],
    /// The size of the copy.
    pub size: u64,
    /// The media type of the copy, with the rules of `Attachment::mime`.
    pub mime: String,
    /// Pixels across.
    pub width: u32,
    /// Pixels down.
    pub height: u32,
    /// How the blob holds the copy (`Attachment::packing`).
    pub packing: Packing,
}

impl std::fmt::Debug for DisplayCopy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // The key never goes to a log.
        f.debug_struct("DisplayCopy")
            .field("blob", &self.blob)
            .field("size", &self.size)
            .field("mime", &self.mime)
            .finish_non_exhaustive()
    }
}

impl std::fmt::Debug for Attachment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // The key never goes to a log.
        f.debug_struct("Attachment")
            .field("file", &self.file)
            .field("mime", &self.mime)
            .field("name", &self.name)
            .field("caption", &self.caption)
            .finish_non_exhaustive()
    }
}

fn put_file(out: &mut Vec<u8>, file: &FileRef) {
    out.extend_from_slice(&file.blob.0.to_be_bytes());
    out.extend_from_slice(&file.key);
    out.extend_from_slice(&file.sha256);
    out.extend_from_slice(&file.size.to_be_bytes());
    out.push(packing_byte(file.packing));
}

fn put_display(out: &mut Vec<u8>, d: &DisplayCopy) -> Option<()> {
    out.extend_from_slice(&d.blob.0.to_be_bytes());
    out.extend_from_slice(&d.key);
    out.extend_from_slice(&d.sha256);
    out.extend_from_slice(&d.size.to_be_bytes());
    out.extend_from_slice(&d.width.to_be_bytes());
    out.extend_from_slice(&d.height.to_be_bytes());
    out.push(u8::try_from(d.mime.len()).ok()?);
    out.extend_from_slice(d.mime.as_bytes());
    out.push(packing_byte(d.packing));
    Some(())
}

fn packing_byte(packing: Packing) -> u8 {
    match packing {
        Packing::None => 0,
        Packing::Lepton => 1,
    }
}

/// The packing of a flag byte, or `None` when the byte is not a packing or
/// the file is not a JPEG that Lepton packs.
fn packing_of(byte: u8, mime: &str) -> Option<Packing> {
    match byte {
        0 => Some(Packing::None),
        1 if mime == "image/jpeg" => Some(Packing::Lepton),
        _ => None,
    }
}

/// True when a file of this media type may be held so: Lepton packs only a
/// JPEG.
fn packing_fits(packing: Packing, mime: &str) -> bool {
    packing == Packing::None || mime == "image/jpeg"
}

/// Puts what a follow brings on the attachment it follows (ATT-10): each
/// part only if the attachment has none yet (the first follow wins), and a
/// packed file only where packing fits the attachment's type. The caller
/// checks that the follow and the attachment have the same author. True if
/// the attachment changed. `fold` and the page (wasm `followInto`) both use
/// this rule.
pub fn follow_into(
    attachment: &mut Attachment,
    display: Option<&DisplayCopy>,
    file: Option<&FileRef>,
) -> bool {
    let mut changed = false;
    if let (None, Some(d)) = (&attachment.display, display) {
        attachment.display = Some(Box::new(d.clone()));
        changed = true;
    }
    if let (None, Some(f)) = (&attachment.file, file) {
        if packing_fits(f.packing, &attachment.mime) {
            attachment.file = Some(f.clone());
            changed = true;
        }
    }
    changed
}

/// True for a media type that `decode` keeps.
fn mime_ok(mime: &str) -> bool {
    !mime.is_empty()
        && mime.len() <= MAX_MIME_BYTES
        && mime.bytes().all(|b| b.is_ascii_graphic())
        && mime.bytes().filter(|b| *b == b'/').count() == 1
}

/// True for a file name that `decode` keeps. Direction characters (such as
/// U+202E) can make `photo\u{202E}gpj.exe` look like `photoexe.jpg`.
fn name_ok(name: &str) -> bool {
    name.len() <= MAX_NAME_BYTES
        && name != "."
        && name != ".."
        && !name.chars().any(|c| {
            c.is_control()
                || matches!(c, '/' | '\\')
                || matches!(c, '\u{200E}' | '\u{200F}' | '\u{061C}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
        })
}

/// One message event (lexicon): the one item inside an encrypted message.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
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
    /// A file, with words or none.
    Attachment(Attachment),
    /// What follows an earlier attachment of the same person: its display
    /// copy, its file, or both, uploaded after the message went (photo loop
    /// rounds 6 and 8). Each part fills only a part that the attachment does
    /// not have yet.
    Follow {
        /// The client message id of the attachment.
        target: ClientMessageId,
        /// The display copy, or `None`.
        display: Option<Box<DisplayCopy>>,
        /// Where the file is, or `None`. Not both `None`.
        file: Option<FileRef>,
    },
    /// One more piece of the display copy of an earlier attachment of the
    /// same person (video loop V7).
    Piece {
        /// The client message id of the attachment.
        target: ClientMessageId,
        /// The piece.
        piece: Piece,
    },
}

/// Only a new message can draw attention. Called on the receiving device
/// after opening the event. Replies are texts. A missing event stays quiet.
pub fn starts_message(event: Option<&MessageEvent>) -> bool {
    match event {
        Some(MessageEvent::Text { .. } | MessageEvent::Attachment(_)) => true,
        Some(
            MessageEvent::Edit { .. }
            | MessageEvent::Reaction { .. }
            | MessageEvent::Follow { .. }
            | MessageEvent::Piece { .. },
        )
        | None => false,
    }
}

const VERSION: u8 = 1;
const TEXT: u8 = 1;
const EDIT: u8 = 2;
const REACT: u8 = 3;
const ATTACH: u8 = 4;
const FOLLOW: u8 = 5;
const PIECE: u8 = 6;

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
        MessageEvent::Attachment(a) => {
            out.push(ATTACH);
            match &a.file {
                None => out.push(0),
                Some(file) => {
                    out.push(1);
                    put_file(&mut out, file);
                }
            }
            out.extend_from_slice(&a.width.to_be_bytes());
            out.extend_from_slice(&a.height.to_be_bytes());
            out.extend_from_slice(&a.duration_ms.to_be_bytes());
            out.push(u8::try_from(a.mime.len()).ok()?);
            out.extend_from_slice(a.mime.as_bytes());
            out.push(u8::try_from(a.name.len()).ok()?);
            out.extend_from_slice(a.name.as_bytes());
            out.extend_from_slice(&u16::try_from(a.preview.len()).ok()?.to_be_bytes());
            out.extend_from_slice(&a.preview);
            out.extend_from_slice(&u32::try_from(a.inline.len()).ok()?.to_be_bytes());
            out.extend_from_slice(&a.inline);
            match &a.display {
                None => out.push(0),
                Some(d) => {
                    out.push(1);
                    put_display(&mut out, d)?;
                }
            }
            out.extend_from_slice(a.caption.as_bytes());
        }
        MessageEvent::Follow {
            target,
            display,
            file,
        } => {
            out.push(FOLLOW);
            out.extend_from_slice(&target.0.to_be_bytes());
            match display {
                None => out.push(0),
                Some(d) => {
                    out.push(1);
                    put_display(&mut out, d)?;
                }
            }
            match file {
                None => out.push(0),
                Some(f) => {
                    out.push(1);
                    put_file(&mut out, f);
                }
            }
        }
        MessageEvent::Piece { target, piece } => {
            out.push(PIECE);
            out.extend_from_slice(&target.0.to_be_bytes());
            out.push(piece.index);
            out.push(u8::from(piece.last));
            put_file(&mut out, &piece.file);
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
/// bytes; mentions are at most `MAX_MENTIONS`, each person once. An
/// attachment keeps the rules of its fields (`Attachment`); its caption can
/// be empty.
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
        ATTACH => {
            let file = reader.optional(Reader::file)?;
            let width = u32::from_be_bytes(reader.array()?);
            let height = u32::from_be_bytes(reader.array()?);
            let duration_ms = u32::from_be_bytes(reader.array()?);
            let mime_len = usize::from(reader.byte()?);
            let mime = reader.string(mime_len)?;
            let name_len = usize::from(reader.byte()?);
            let name = reader.string(name_len)?;
            let preview_len = usize::from(u16::from_be_bytes(reader.array()?));
            if !mime_ok(&mime) || !name_ok(&name) || preview_len > MAX_PREVIEW_BYTES {
                return None;
            }
            let preview = reader.take(preview_len)?.to_vec();
            let inline_len = usize::try_from(u32::from_be_bytes(reader.array()?)).ok()?;
            if inline_len > MAX_INLINE_BYTES {
                return None;
            }
            let inline = reader.take(inline_len)?.to_vec();
            if !inline.is_empty() && !inline.starts_with(&[0xff, 0xd8, 0xff]) {
                return None;
            }
            let display = reader.optional(Reader::display)?;
            if file
                .as_ref()
                .zip(display.as_ref())
                .is_some_and(|(f, d)| f.blob == d.blob)
            {
                return None;
            }
            // Lepton packs only a JPEG; a file that follows needs a copy to
            // show meanwhile.
            match &file {
                Some(f) if !packing_fits(f.packing, &mime) => return None,
                None if display.is_none() && inline.is_empty() => return None,
                _ => {}
            }
            let caption = String::from_utf8(std::mem::take(&mut reader.0).to_vec()).ok()?;
            Some(MessageEvent::Attachment(Attachment {
                file,
                mime,
                name,
                width,
                height,
                duration_ms,
                preview,
                inline,
                display,
                caption,
            }))
        }
        FOLLOW => {
            let target = ClientMessageId(reader.id()?);
            let display = reader.optional(Reader::display)?;
            let file = reader.optional(Reader::file)?;
            let blobs_differ = file
                .as_ref()
                .zip(display.as_ref())
                .is_none_or(|(f, d)| f.blob != d.blob);
            (reader.0.is_empty() && (display.is_some() || file.is_some()) && blobs_differ)
                .then_some(MessageEvent::Follow {
                    target,
                    display,
                    file,
                })
        }
        PIECE => {
            let target = ClientMessageId(reader.id()?);
            let index = reader.byte()?;
            let last = match reader.byte()? {
                0 => false,
                1 => true,
                _ => return None,
            };
            let file = reader.file()?;
            (reader.0.is_empty()
                && (1..=MAX_PIECES).contains(&index)
                && file.packing == Packing::None)
                .then_some(MessageEvent::Piece {
                    target,
                    piece: Piece { index, last, file },
                })
        }
        _ => None,
    }
}

struct Reader<'a>(&'a [u8]);

impl Reader<'_> {
    /// A `FileRef` (`put_file`). Its packing is checked against the media
    /// type by the caller, where there is one.
    fn file(&mut self) -> Option<FileRef> {
        Some(FileRef {
            blob: BlobId(self.id()?),
            key: self.array()?,
            sha256: self.array()?,
            size: u64::from_be_bytes(self.array()?),
            packing: match self.byte()? {
                0 => Packing::None,
                1 => Packing::Lepton,
                _ => return None,
            },
        })
    }

    /// A flag byte, then the part when the flag is 1: `Some(None)` for 0,
    /// `None` for a flag that is not 0 or 1 or a part that breaks a rule.
    fn optional<T>(&mut self, part: fn(&mut Self) -> Option<T>) -> Option<Option<T>> {
        match self.byte()? {
            0 => Some(None),
            1 => part(self).map(Some),
            _ => None,
        }
    }

    /// A display copy (`put_display`), with a packing that fits its type.
    fn display(&mut self) -> Option<Box<DisplayCopy>> {
        let blob = BlobId(self.id()?);
        let key = self.array()?;
        let sha256 = self.array()?;
        let size = u64::from_be_bytes(self.array()?);
        let width = u32::from_be_bytes(self.array()?);
        let height = u32::from_be_bytes(self.array()?);
        let mime_len = usize::from(self.byte()?);
        let mime = self.string(mime_len)?;
        let packing = packing_of(self.byte()?, &mime)?;
        mime_ok(&mime).then_some(Box::new(DisplayCopy {
            blob,
            key,
            sha256,
            size,
            mime,
            width,
            height,
            packing,
        }))
    }

    fn take(&mut self, len: usize) -> Option<&[u8]> {
        let (taken, rest) = self.0.split_at_checked(len)?;
        self.0 = rest;
        Some(taken)
    }

    fn array<const N: usize>(&mut self) -> Option<[u8; N]> {
        self.take(N)?.try_into().ok()
    }

    fn string(&mut self, len: usize) -> Option<String> {
        String::from_utf8(self.take(len)?.to_vec()).ok()
    }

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
    /// A stub: this person hid the text.
    Hidden,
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
    /// The file, for an attachment; `text` is then its caption.
    pub attachment: Option<Attachment>,
    /// The pieces after the display copy of the attachment, in index order
    /// (video loop V7), or empty.
    pub pieces: Vec<Piece>,
}

/// The texts that a person sees, in log order.
///
/// `rows` is the log in position order. A row whose position is not after
/// the row before it, or whose id came before, changes nothing: the server
/// gives each position and each client message id once.
///
/// `hidden` holds the client message ids that this person hid, on this
/// device.
pub fn fold(
    rows: &[Row],
    is_member: impl Fn(PersonId) -> bool,
    hidden: &BTreeSet<ClientMessageId>,
) -> Vec<Shown> {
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
                    None => Reply::Gone,
                    Some(_) if hidden.contains(&target) => Reply::Hidden,
                    Some(_) => Reply::To(target),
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
                    attachment: None,
                    pieces: Vec::new(),
                });
            }
            Some(MessageEvent::Attachment(attachment)) => {
                texts.insert(row.id, shown.len());
                shown.push(Shown {
                    position: row.position,
                    id: row.id,
                    author: row.author,
                    text: attachment.caption.clone(),
                    edited: false,
                    reply: None,
                    mentions: Vec::new(),
                    reactions: BTreeMap::new(),
                    attachment: Some(attachment.clone()),
                    pieces: Vec::new(),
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
            Some(MessageEvent::Follow {
                target,
                display,
                file,
            }) => {
                // Only the author's own attachment takes what follows, and
                // each part only once: the first that comes.
                let waiting = text_of(target)
                    .and_then(|i| shown.get_mut(i))
                    .filter(|item| item.author == row.author)
                    .and_then(|item| item.attachment.as_mut());
                if let Some(a) = waiting {
                    follow_into(a, display.as_deref(), file.as_ref());
                }
            }
            Some(MessageEvent::Piece { target, piece }) => {
                // Only the author's own attachment takes a piece, and each
                // index only once: the first that comes.
                let waiting = text_of(target)
                    .and_then(|i| shown.get_mut(i))
                    .filter(|item| item.author == row.author && item.attachment.is_some());
                if let Some(item) = waiting {
                    piece_into(&mut item.pieces, piece);
                }
            }
        }
    }
    shown.retain(|item| !hidden.contains(&item.id));
    shown
}

#[cfg(test)]
mod cases;
#[cfg(test)]
mod model;

#[cfg(kani)]
mod attention;
