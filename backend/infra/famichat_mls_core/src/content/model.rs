//! A second statement of the fold rules, for the tests. `fold` walks the log
//! once and changes each text as events come. This model asks, for each
//! text, which events after it count. The two must agree on every log
//! (`cases::every_log_*`).

#![allow(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    reason = "a model for tests"
)]

use super::{
    ClientMessageId, MessageEvent, Packing, PersonId, Piece, Reply, Row, Shown, MAX_PIECES,
};
use std::collections::{BTreeMap, BTreeSet};

/// The rows that count: each position after the one before, each id once.
fn counted(rows: &[Row]) -> Vec<&Row> {
    let mut kept: Vec<&Row> = Vec::new();
    for row in rows {
        let after = kept.last().is_none_or(|last| row.position > last.position);
        if after && kept.iter().all(|k| k.id != row.id) {
            kept.push(row);
        }
    }
    kept
}

/// The pieces of an attachment: for each index, the first piece after it
/// by its author that names it.
fn pieces(is_attachment: bool, row: &Row, after: &[&Row]) -> Vec<Piece> {
    if !is_attachment {
        return Vec::new();
    }
    (1..=MAX_PIECES)
        .filter_map(|index| {
            after
                .iter()
                .filter(|r| r.author == row.author)
                .find_map(|r| match &r.event {
                    Some(MessageEvent::Piece { target, piece })
                        if *target == row.id && piece.index == index =>
                    {
                        Some(piece.clone())
                    }
                    _ => None,
                })
        })
        .collect()
}

pub fn fold(
    rows: &[Row],
    is_member: impl Fn(PersonId) -> bool,
    hidden: &BTreeSet<ClientMessageId>,
) -> Vec<Shown> {
    let rows = counted(rows);
    let mut out = Vec::new();
    for (at, row) in rows.iter().enumerate() {
        if hidden.contains(&row.id) {
            continue;
        }
        let (text, reply_to, mentions, attachment) = match &row.event {
            Some(MessageEvent::Text {
                text,
                reply_to,
                mentions,
            }) => (text, *reply_to, mentions.clone(), None),
            Some(MessageEvent::Attachment(a)) => {
                let mut a = a.clone();
                // What follows: for each missing part, the first `Follow`
                // after it by the author that names it and brings that part
                // (a packed file only for a JPEG).
                let follows: Vec<_> = rows[at + 1..]
                    .iter()
                    .filter(|r| r.author == row.author)
                    .filter_map(|r| match &r.event {
                        Some(MessageEvent::Follow {
                            target,
                            display,
                            file,
                        }) if *target == row.id => Some((display, file)),
                        _ => None,
                    })
                    .collect();
                if a.display.is_none() {
                    a.display = follows.iter().find_map(|(d, _)| (*d).clone());
                }
                if a.file.is_none() {
                    a.file = follows.iter().find_map(|(_, f)| {
                        f.as_ref()
                            .filter(|f| f.packing == Packing::None || a.mime == "image/jpeg")
                            .cloned()
                    });
                }
                (&a.caption.clone(), None, Vec::new(), Some(a))
            }
            _ => continue,
        };
        let before = &rows[..at];
        let after = &rows[at + 1..];
        let is_text = |r: &&&Row, id| {
            r.id == id
                && matches!(
                    r.event,
                    Some(MessageEvent::Text { .. } | MessageEvent::Attachment(_))
                )
        };

        let edits: Vec<&String> = after
            .iter()
            .filter(|r| r.author == row.author)
            .filter_map(|r| match &r.event {
                Some(MessageEvent::Edit { target, text }) if *target == row.id => Some(text),
                _ => None,
            })
            .collect();

        let mut last_event: BTreeMap<(String, PersonId), bool> = BTreeMap::new();
        for r in after {
            if let Some(MessageEvent::Reaction { target, emoji, on }) = &r.event {
                if *target == row.id {
                    last_event.insert((emoji.clone(), r.author), *on);
                }
            }
        }
        let mut reactions: BTreeMap<String, BTreeSet<PersonId>> = BTreeMap::new();
        for ((emoji, person), on) in last_event {
            if on {
                reactions.entry(emoji).or_default().insert(person);
            }
        }

        out.push(Shown {
            position: row.position,
            id: row.id,
            author: row.author,
            text: edits.last().map_or(text, |t| *t).clone(),
            edited: !edits.is_empty(),
            reply: reply_to.map(|id| {
                if !before.iter().any(|r| is_text(&r, id)) {
                    Reply::Gone
                } else if hidden.contains(&id) {
                    Reply::Hidden
                } else {
                    Reply::To(id)
                }
            }),
            mentions: mentions.iter().copied().filter(|p| is_member(*p)).collect(),
            reactions,
            pieces: pieces(attachment.is_some(), row, after),
            attachment,
        });
    }
    out
}
