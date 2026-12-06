//! A second statement of the fold rules, for the tests. `fold` walks the log
//! once and changes each text as events come. This model asks, for each
//! text, which events after it count. The two must agree on every log
//! (`cases::every_log_*`).

#![allow(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    reason = "a model for tests"
)]

use super::{ClientMessageId, MessageEvent, PersonId, Reply, Row, Shown};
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
                // A file that follows: the first `Original` after it by the
                // author that names its display copy.
                if a.file.is_none() {
                    a.file = rows[at + 1..]
                        .iter()
                        .filter(|r| r.author == row.author)
                        .find_map(|r| match &r.event {
                            Some(MessageEvent::Original { display, file })
                                if a.display.as_ref().is_some_and(|d| d.blob == *display) =>
                            {
                                Some(file.clone())
                            }
                            _ => None,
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
            attachment,
        });
    }
    out
}
