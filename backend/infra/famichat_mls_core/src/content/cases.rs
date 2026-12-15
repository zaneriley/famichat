//! Cases with a known answer for each rule of `fold` and the codec, and the
//! search over every small log: `fold` and the model agree, and a later row
//! never moves or drops a text that a person already saw.

#![allow(
    clippy::arithmetic_side_effects,
    clippy::indexing_slicing,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::panic,
    reason = "tests"
)]

use super::*;

const ANN: PersonId = PersonId(1);
const BEN: PersonId = PersonId(2);
/// A person who is not a member.
const EVE: PersonId = PersonId(9);

fn member(person: PersonId) -> bool {
    person != EVE
}

fn id(n: u128) -> ClientMessageId {
    ClientMessageId(n)
}

fn row(position: u64, n: u128, author: PersonId, event: Option<MessageEvent>) -> Row {
    let mut at = LogPosition::new(0);
    for _ in 0..position {
        at = at.next().unwrap();
    }
    Row {
        position: at,
        id: id(n),
        author,
        event,
    }
}

fn text(words: &str) -> Option<MessageEvent> {
    Some(MessageEvent::Text {
        text: words.into(),
        reply_to: None,
        mentions: vec![],
    })
}

fn reply(words: &str, to: u128, mentions: &[PersonId]) -> Option<MessageEvent> {
    Some(MessageEvent::Text {
        text: words.into(),
        reply_to: Some(id(to)),
        mentions: mentions.to_vec(),
    })
}

fn edit(target: u128, words: &str) -> Option<MessageEvent> {
    Some(MessageEvent::Edit {
        target: id(target),
        text: words.into(),
    })
}

fn react(target: u128, emoji: &str, on: bool) -> Option<MessageEvent> {
    Some(MessageEvent::Reaction {
        target: id(target),
        emoji: emoji.into(),
        on,
    })
}

fn file(caption: &str) -> Attachment {
    Attachment {
        file: Some(FileRef {
            blob: BlobId(77),
            key: [3; 32],
            sha256: [4; 32],
            size: 1234,
            packing: Packing::Lepton,
        }),
        mime: "image/jpeg".into(),
        name: "beach.jpg".into(),
        width: 2560,
        height: 1920,
        duration_ms: 0,
        preview: vec![9; 40],
        inline: Vec::new(),
        display: Some(Box::new(DisplayCopy {
            blob: BlobId(78),
            key: [5; 32],
            sha256: [6; 32],
            size: 99,
            mime: "image/jpeg".into(),
            width: 1600,
            height: 1200,
            packing: Packing::Lepton,
        })),
        caption: caption.into(),
    }
}

/// `file(caption)` whose file is not packed, so its type may be any type.
fn unpacked(caption: &str) -> Attachment {
    let mut a = file(caption);
    if let Some(f) = a.file.as_mut() {
        f.packing = Packing::None;
    }
    a
}

/// The first message of a photo (photo loop round 8): blur and inline copy;
/// the display copy and the file follow.
fn first(caption: &str) -> Attachment {
    Attachment {
        file: None,
        display: None,
        inline: vec![0xff, 0xd8, 0xff, 0xe0, 1, 2],
        ..file(caption)
    }
}

fn follow(target: u128, display: bool, file_too: bool) -> Option<MessageEvent> {
    let whole = file("");
    Some(MessageEvent::Follow {
        target: id(target),
        display: if display { whole.display } else { None },
        file: if file_too { whole.file } else { None },
    })
}

/// Piece `index` of the display copy of message `target`, in blob `blob`.
fn piece(target: u128, index: u8, last: bool, blob: u128) -> Option<MessageEvent> {
    Some(MessageEvent::Piece {
        target: id(target),
        piece: Piece {
            index,
            last,
            file: FileRef {
                blob: BlobId(blob),
                key: [7; 32],
                sha256: [8; 32],
                size: 4321,
                packing: Packing::None,
            },
        },
    })
}

fn attach(caption: &str) -> Option<MessageEvent> {
    Some(MessageEvent::Attachment(file(caption)))
}

fn people(list: &[PersonId]) -> BTreeSet<PersonId> {
    list.iter().copied().collect()
}

fn checked(rows: &[Row]) -> Vec<Shown> {
    checked_hiding(rows, &BTreeSet::new())
}

fn checked_hiding(rows: &[Row], hidden: &BTreeSet<ClientMessageId>) -> Vec<Shown> {
    let shown = fold(rows, member, hidden);
    assert_eq!(
        shown,
        model::fold(rows, member, hidden),
        "fold and model differ"
    );
    shown
}

// Only the author's edits count, and the last one wins.
// req: MSG-07
#[test]
fn the_last_edit_of_the_author_wins() {
    let shown = checked(&[
        row(1, 10, ANN, text("helo")),
        row(2, 11, BEN, edit(10, "ben was here")),
        row(3, 12, ANN, edit(10, "hello")),
        row(4, 13, ANN, edit(10, "hello!")),
    ]);
    assert_eq!(shown.len(), 1);
    assert_eq!(shown[0].text, "hello!");
    assert!(shown[0].edited);
}

// An erased text takes no edit, and an erased edit
// counts for nothing.
// req: MSG-07, MSG-09
#[test]
fn an_edit_of_an_erased_text_does_nothing() {
    let shown = checked(&[
        row(1, 10, ANN, None),
        row(2, 11, ANN, edit(10, "too late")),
        row(3, 12, ANN, text("kept")),
        row(4, 13, ANN, None),
    ]);
    assert_eq!(shown.len(), 1);
    assert_eq!((shown[0].text.as_str(), shown[0].edited), ("kept", false));
}

// A reply names an earlier text; a reply to a text that is gone is
// a stub; an edit is not a text to reply to.
// req: MSG-06
#[test]
fn a_reply_shows_its_text_or_a_stub() {
    let shown = checked(&[
        row(1, 10, ANN, text("lunch?")),
        row(2, 11, ANN, None),
        row(3, 12, BEN, edit(10, "x")),
        row(4, 13, BEN, reply("yes", 10, &[])),
        row(5, 14, BEN, reply("what?", 11, &[])),
        row(6, 15, BEN, reply("eh", 12, &[])),
        row(7, 16, BEN, reply("later", 99, &[])),
    ]);
    let replies: Vec<_> = shown.iter().map(|s| s.reply).collect();
    assert_eq!(
        replies,
        vec![
            None,
            Some(Reply::To(id(10))),
            Some(Reply::Gone),
            Some(Reply::Gone),
            Some(Reply::Gone)
        ]
    );
}

// One per person per emoji per text; the last event wins.
// req: MSG-10
#[test]
fn the_last_reaction_event_of_each_person_wins() {
    let shown = checked(&[
        row(1, 10, ANN, text("cake")),
        row(2, 11, ANN, react(10, "+", true)),
        row(3, 12, BEN, react(10, "+", true)),
        row(4, 13, BEN, react(10, "+", true)),
        row(5, 14, ANN, react(10, "+", false)),
        row(6, 15, ANN, react(10, "*", true)),
        row(7, 16, BEN, react(10, "*", false)),
        row(8, 17, BEN, react(99, "+", true)),
    ]);
    let expected: BTreeMap<String, BTreeSet<PersonId>> =
        [("+".into(), people(&[BEN])), ("*".into(), people(&[ANN]))].into();
    assert_eq!(shown[0].reactions, expected);
}

// Only members are mentioned, in the order written.
// req: MSG-11
#[test]
fn a_mention_keeps_only_members() {
    let shown = checked(&[
        row(1, 10, ANN, text("hi")),
        row(2, 11, BEN, reply("@all", 10, &[EVE, ANN, BEN])),
    ]);
    assert_eq!(shown[1].mentions, vec![ANN, BEN]);
}

// Hiding a text is for this person only: it is not shown, a reply to it
// shows a stub, and its edits and reactions still count when it is shown
// again.
// req: MSG-08
#[test]
fn a_hidden_text_is_not_shown_and_a_reply_to_it_is_a_stub() {
    let rows = [
        row(1, 10, ANN, text("secret")),
        row(2, 11, ANN, edit(10, "edited")),
        row(3, 12, BEN, react(10, "+", true)),
        row(4, 13, BEN, reply("re", 10, &[])),
    ];
    let hidden: BTreeSet<ClientMessageId> = [id(10)].into();
    let shown = checked_hiding(&rows, &hidden);
    assert_eq!(shown.len(), 1);
    assert_eq!(shown[0].id, id(13));
    assert_eq!(shown[0].reply, Some(Reply::Hidden));

    let again = checked(&rows);
    assert_eq!((again[0].text.as_str(), again[0].edited), ("edited", true));
    assert_eq!(again[0].reactions["+"], people(&[BEN]));
    assert_eq!(again[1].reply, Some(Reply::To(id(10))));
}

// The server gives each position and each id once. A row that breaks that
// changes nothing.
#[test]
fn a_repeated_position_or_id_changes_nothing() {
    let shown = checked(&[
        row(2, 10, ANN, text("first")),
        row(2, 11, ANN, text("same position")),
        row(1, 12, ANN, text("earlier position")),
        row(3, 10, BEN, text("same id")),
        row(4, 13, ANN, edit(10, "edited")),
    ]);
    assert_eq!(shown.len(), 1);
    assert_eq!(shown[0].text, "edited");
}

#[test]
fn each_event_has_one_encoding() {
    let events = [
        text("hi").unwrap(),
        reply("ok", 7, &[ANN, BEN]).unwrap(),
        edit(7, "new").unwrap(),
        react(7, "+", true).unwrap(),
        react(7, "+", false).unwrap(),
        attach("").unwrap(),
        attach("at the beach").unwrap(),
        MessageEvent::Attachment(Attachment {
            name: String::new(),
            preview: vec![],
            display: None,
            mime: "x/y".into(),
            ..unpacked("é")
        }),
        MessageEvent::Attachment(Attachment {
            name: "n".repeat(MAX_NAME_BYTES),
            preview: vec![1; MAX_PREVIEW_BYTES],
            mime: format!("a/{}", "b".repeat(MAX_MIME_BYTES - 2)),
            ..unpacked("")
        }),
        // The message goes before its file; the file follows.
        MessageEvent::Attachment(Attachment {
            file: None,
            ..file("soon")
        }),
        MessageEvent::Attachment(first("")),
        MessageEvent::Attachment(Attachment {
            inline: [&[0xff, 0xd8, 0xff][..], &[7; MAX_INLINE_BYTES - 3]].concat(),
            ..first("")
        }),
        follow(7, true, false).unwrap(),
        follow(7, false, true).unwrap(),
        follow(7, true, true).unwrap(),
        piece(7, 1, false, 90).unwrap(),
        piece(7, MAX_PIECES, true, 91).unwrap(),
    ];
    for event in events {
        let bytes = encode(&event).unwrap();
        assert_eq!(decode(&bytes), Some(event));
    }
}

#[test]
fn an_event_that_breaks_a_rule_has_no_bytes() {
    let long = "x".repeat(MAX_EMOJI_BYTES + 1);
    let many: Vec<PersonId> = (0..=MAX_MENTIONS as u128).map(PersonId).collect();
    for event in [
        text("").unwrap(),
        edit(7, "").unwrap(),
        react(7, "", true).unwrap(),
        react(7, &long, true).unwrap(),
        reply("x", 7, &[ANN, ANN]).unwrap(),
        reply("x", 7, &many).unwrap(),
    ] {
        assert_eq!(encode(&event), None, "{event:?}");
    }
    // Bytes with a flag that is not 0 or 1, or a version or kind that does
    // not exist, are not an event.
    let mut flag = encode(&react(7, "+", true).unwrap()).unwrap();
    flag[18] = 2;
    for bytes in [flag, vec![2, 1, 0, 0, b'x'], vec![1, 4, b'x'], vec![0xff]] {
        assert_eq!(decode(&bytes), None, "{bytes:?}");
    }
}

// req: ATT-09
#[test]
fn only_a_jpeg_is_packed_and_the_packing_flag_is_0_or_1() {
    let png = MessageEvent::Attachment(Attachment {
        mime: "image/png".into(),
        ..file("")
    });
    assert_eq!(encode(&png), None, "a packed PNG has no bytes");
    let mut webp_copy = file("");
    if let Some(d) = webp_copy.display.as_mut() {
        d.mime = "image/webp".into();
    }
    assert_eq!(
        encode(&MessageEvent::Attachment(webp_copy)),
        None,
        "a packed WebP display copy has no bytes"
    );
    // The file's flag follows version, kind, the file flag, blob (16), key
    // (32), hash (32) and size (8). The display copy's flag is the byte
    // before the caption (empty here): the last byte.
    let bytes = encode(&attach("").unwrap()).unwrap();
    for at in [2 + 1 + 16 + 32 + 32 + 8, bytes.len() - 1] {
        assert_eq!(bytes[at], 1, "Lepton at {at}");
        let mut changed = bytes.clone();
        changed[at] = 2;
        assert_eq!(decode(&changed), None, "flag 2 is not a packing");
        changed[at] = 0;
        assert!(decode(&changed).is_some(), "flag 0 is no packing");
    }
}

// req: ATT-03
#[test]
fn an_attachment_that_breaks_a_rule_has_no_bytes() {
    let bad = |change: fn(&mut Attachment)| {
        let mut a = file("x");
        change(&mut a);
        MessageEvent::Attachment(a)
    };
    for event in [
        bad(|a| a.mime = String::new()),
        bad(|a| a.mime = "imagejpeg".into()),
        bad(|a| a.mime = "image/jp/eg".into()),
        bad(|a| a.mime = "image/jpeg ".into()),
        bad(|a| a.mime = format!("a/{}", "b".repeat(MAX_MIME_BYTES - 1))),
        bad(|a| a.name = "photo\u{202E}gpj.exe".into()),
        bad(|a| a.name = "a\u{2066}b".into()),
        bad(|a| a.name = "a\u{200F}b".into()),
        bad(|a| a.name = "../etc".into()),
        bad(|a| a.name = "a\\b".into()),
        bad(|a| a.name = "..".into()),
        bad(|a| a.name = ".".into()),
        bad(|a| a.name = "line\nbreak".into()),
        bad(|a| a.name = "n".repeat(MAX_NAME_BYTES + 1)),
        bad(|a| a.preview = vec![0; MAX_PREVIEW_BYTES + 1]),
        // The display copy is its own blob, with a type like the file's.
        bad(|a| a.display.as_mut().unwrap().blob = a.file.as_ref().unwrap().blob),
        // A message whose file follows shows its display copy meanwhile.
        bad(|a| {
            a.file = None;
            a.display = None;
        }),
        bad(|a| a.display.as_mut().unwrap().mime = "webp".into()),
    ] {
        assert_eq!(encode(&event), None, "{event:?}");
    }
}

/// Every one-byte change of each form of an attachment and of a follow, to
/// every value, and every cut: no panic, and bytes that decode have one
/// meaning. This walks each length byte, each optional part's flag, each
/// field and the edge of the caption.
// req: ATT-03, ATT-10, ATT-11
#[test]
fn every_change_of_one_byte_of_an_attachment_has_at_most_one_meaning() {
    let forms = [
        ("whole", attach("hi")),
        ("unpacked", Some(MessageEvent::Attachment(unpacked("hi")))),
        ("inline first", Some(MessageEvent::Attachment(first("hi")))),
        ("follow: display", follow(1, true, false)),
        ("follow: file", follow(1, false, true)),
        ("follow: both", follow(1, true, true)),
    ];
    for (name, event) in forms {
        let bytes = encode(&event.unwrap()).unwrap();
        let mut decoded = 0u32;
        for at in 0..bytes.len() {
            for value in 0..=255u8 {
                let mut changed = bytes.clone();
                changed[at] = value;
                decoded += u32::from(decode(&changed).is_some());
                one_meaning(&changed);
            }
            one_meaning(&bytes[..at]);
        }
        // Most changes of a key, a hash or a caption byte still decode.
        assert!(decoded > 5_000, "{name}: {decoded}");
    }
}

// req: ATT-03
#[test]
fn an_attachment_is_a_text_whose_words_are_its_caption() {
    let shown = checked(&[
        row(1, 1, ANN, attach("")),
        row(2, 2, BEN, reply("nice", 1, &[])),
        row(3, 3, ANN, edit(1, "at the beach")),
        row(4, 4, BEN, react(1, "+", true)),
    ]);
    assert_eq!(shown.len(), 2);
    assert_eq!(shown[0].text, "at the beach");
    assert!(shown[0].edited);
    assert_eq!(shown[0].attachment, Some(file("")));
    assert_eq!(shown[0].reactions["+"], people(&[BEN]));
    assert_eq!(shown[1].reply, Some(Reply::To(id(1))));
    assert_eq!(shown[1].attachment, None);
}

// req: ATT-10
#[test]
fn what_follows_fills_only_its_authors_attachment_once() {
    let waiting = || Some(MessageEvent::Attachment(first("")));
    // Another person's follow, or one for another message, does nothing.
    let shown = checked(&[
        row(1, 1, ANN, waiting()),
        row(2, 2, BEN, follow(1, true, true)),
        row(3, 3, ANN, follow(2, true, true)),
    ]);
    assert_eq!(shown.len(), 1, "a follow is not a text");
    assert_eq!(shown[0].attachment, Some(first("")));
    // The display copy, then the file: each fills its part.
    let shown = checked(&[
        row(1, 1, ANN, waiting()),
        row(2, 2, ANN, follow(1, true, false)),
        row(3, 3, ANN, follow(1, false, true)),
    ]);
    let whole = file("");
    let a = shown[0].attachment.as_ref().unwrap();
    assert_eq!((&a.display, &a.file), (&whole.display, &whole.file));
    // The first part that comes wins.
    let other = MessageEvent::Follow {
        target: id(1),
        display: None,
        file: unpacked("").file,
    };
    let shown = checked(&[
        row(1, 1, ANN, waiting()),
        row(2, 2, ANN, follow(1, false, true)),
        row(3, 3, ANN, Some(other)),
    ]);
    assert_eq!(shown[0].attachment.as_ref().unwrap().file, whole.file);
    // A follow before its message does nothing.
    let shown = checked(&[
        row(1, 2, ANN, follow(1, true, true)),
        row(2, 1, ANN, waiting()),
    ]);
    assert_eq!(shown[0].attachment, Some(first("")));
    // A packed file follows only a JPEG.
    let png = MessageEvent::Attachment(Attachment {
        mime: "image/png".into(),
        ..first("")
    });
    let shown = checked(&[
        row(1, 1, ANN, Some(png)),
        row(2, 2, ANN, follow(1, false, true)),
    ]);
    assert_eq!(shown[0].attachment.as_ref().unwrap().file, None);
}

// req: ATT-12
#[test]
fn the_pieces_of_a_display_copy_come_once_each_in_index_order_from_the_author() {
    let waiting = || Some(MessageEvent::Attachment(first("")));
    let blobs = |shown: &[Shown]| -> Vec<(u8, bool, u128)> {
        shown[0]
            .pieces
            .iter()
            .map(|p| (p.index, p.last, p.file.blob.0))
            .collect()
    };
    // Pieces in any order are kept in index order; the first of an index
    // wins; another person's piece, a piece for another message and a piece
    // before its message do nothing; a piece is not a text.
    let shown = checked(&[
        row(1, 9, ANN, piece(1, 1, false, 80)),
        row(2, 1, ANN, waiting()),
        row(3, 2, ANN, piece(1, 2, true, 91)),
        row(4, 3, BEN, piece(1, 1, false, 81)),
        row(5, 4, ANN, piece(2, 3, false, 82)),
        row(6, 5, ANN, piece(1, 1, false, 90)),
        row(7, 6, ANN, piece(1, 1, true, 92)),
    ]);
    assert_eq!(shown.len(), 1);
    assert_eq!(blobs(&shown), [(1, false, 90), (2, true, 91)]);
    // A text takes no piece.
    let shown = checked(&[
        row(1, 1, ANN, text("a")),
        row(2, 2, ANN, piece(1, 1, true, 90)),
    ]);
    assert!(shown[0].pieces.is_empty());
    // An index of 0 or past the most, a packed piece, a last flag that is
    // not 0 or 1, and bytes after the piece have no meaning.
    let Some(MessageEvent::Piece {
        target,
        piece: good,
    }) = piece(1, 1, false, 90)
    else {
        panic!()
    };
    for index in [0, MAX_PIECES + 1] {
        let bad = Piece {
            index,
            ..good.clone()
        };
        assert_eq!(encode(&MessageEvent::Piece { target, piece: bad }), None);
    }
    let mut packed = good.clone();
    packed.file.packing = Packing::Lepton;
    assert_eq!(
        encode(&MessageEvent::Piece {
            target,
            piece: packed
        }),
        None
    );
    let bytes = encode(&MessageEvent::Piece {
        target,
        piece: good,
    })
    .unwrap();
    let mut flag = bytes.clone();
    flag[19] = 2;
    assert_eq!(decode(&flag), None);
    assert_eq!(decode(&[&bytes[..], &[0]].concat()), None);
    assert_eq!(decode(&bytes[..bytes.len() - 1]), None);
}

// req: ATT-11
#[test]
fn an_inline_copy_is_a_small_jpeg_and_a_follow_brings_something() {
    for event in [
        MessageEvent::Attachment(Attachment {
            inline: [&[0xff, 0xd8, 0xff][..], &[7; MAX_INLINE_BYTES - 2]].concat(),
            ..first("")
        }),
        MessageEvent::Attachment(Attachment {
            inline: b"<svg>".to_vec(),
            ..first("")
        }),
        // Nothing to show while the file follows.
        MessageEvent::Attachment(Attachment {
            inline: Vec::new(),
            ..first("")
        }),
        MessageEvent::Follow {
            target: id(1),
            display: None,
            file: None,
        },
    ] {
        assert_eq!(encode(&event), None, "{event:?}");
    }
}

/// The events that the search uses: each rule has an event that keeps it and
/// one that tests it.
fn small_events() -> Vec<Option<MessageEvent>> {
    vec![
        None,
        text("a"),
        reply("b", 1, &[ANN, EVE]),
        edit(1, "x"),
        edit(1, "y"),
        edit(2, "x"),
        react(1, "+", true),
        react(1, "+", false),
        react(2, "+", true),
        react(1, "*", true),
        attach(""),
        Some(MessageEvent::Attachment(first(""))),
        follow(1, true, false),
        follow(1, false, true),
        follow(1, true, true),
        piece(1, 1, false, 90),
        piece(1, 2, true, 91),
        piece(1, 1, true, 92),
    ]
}

// req: NTF-02
#[test]
fn only_text_and_attachment_start_a_message() {
    for event in small_events() {
        let visible = fold(&[row(1, 2, ANN, event.clone())], member, &BTreeSet::new());
        assert_eq!(
            starts_message(event.as_ref()),
            !visible.is_empty(),
            "{event:?}"
        );
    }
}

fn every_row(positions: &[u64]) -> Vec<Row> {
    let mut out = Vec::new();
    for &position in positions {
        for n in [1, 2] {
            for author in [ANN, BEN] {
                for event in small_events() {
                    out.push(row(position, n, author, event));
                }
            }
        }
    }
    out
}

/// Checks one log, with nothing hidden and with text 1 hidden: `fold`
/// agrees with the model, and each prefix of the log shows the same texts,
/// at the same places, as the start of the whole log.
fn check_log(rows: &[Row]) {
    check_log_hiding(rows, &BTreeSet::new());
    check_log_hiding(rows, &[id(1)].into());
}

fn check_log_hiding(rows: &[Row], hidden: &BTreeSet<ClientMessageId>) {
    let whole = checked_hiding(rows, hidden);
    for cut in 0..rows.len() {
        let part = fold(&rows[..cut], member, hidden);
        assert!(part.len() <= whole.len(), "{rows:?}");
        for (a, b) in part.iter().zip(&whole) {
            assert_eq!(
                (a.position, a.id, a.author),
                (b.position, b.id, b.author),
                "{rows:?}"
            );
        }
    }
}

/// Every log of up to 4 rows in position order, over the small events: 2
/// ids, 2 people, 11 events (44 rows, about 3.8 million logs).
#[test]
fn every_log_of_four_rows_agrees_with_the_model() {
    let choices: Vec<Vec<Row>> = (1..=4).map(|p| every_row(&[p])).collect();
    let mut logs = 0u64;
    let mut log = Vec::new();
    search(&choices, &mut log, &mut logs);
    println!("logs: {logs}");
    assert!(logs > 2_000_000, "{logs}");
}

fn search(choices: &[Vec<Row>], log: &mut Vec<Row>, logs: &mut u64) {
    check_log(log);
    *logs += 1;
    let Some(next) = choices.get(log.len()) else {
        return;
    };
    for row in next {
        log.push(row.clone());
        search(choices, log, logs);
        log.pop();
    }
}

/// Every log of up to 3 rows where any row can have any of 3 positions, so
/// rows come late, twice or out of order.
#[test]
fn every_log_with_rows_out_of_order_agrees_with_the_model() {
    let rows = every_row(&[1, 2, 3]);
    let choices = vec![rows.clone(), rows.clone(), rows];
    let mut logs = 0u64;
    search(&choices, &mut Vec::new(), &mut logs);
    assert!(logs > 1_000_000, "{logs}");
}

fn one_meaning(bytes: &[u8]) {
    if let Some(event) = decode(bytes) {
        assert_eq!(encode(&event).as_deref(), Some(bytes), "{bytes:?}");
    }
}

/// Every byte string of up to 3 bytes (about 16.8 million): every version,
/// kind and flag byte, and each header cut short. No panic, and an event
/// that decodes encodes back to the same bytes.
#[test]
fn every_short_byte_string_has_at_most_one_meaning() {
    one_meaning(&[]);
    for a in 0..=255u8 {
        one_meaning(&[a]);
        for b in 0..=255u8 {
            one_meaning(&[a, b]);
            for c in 0..=255u8 {
                one_meaning(&[a, b, c]);
            }
        }
    }
}

/// Each header of a real event, with every tail of up to 2 bytes. The tail
/// is the words, the flag of a reaction, or a mention count, so this covers
/// bad UTF-8, empty words and counts that do not match.
#[test]
fn every_header_with_every_short_tail_has_at_most_one_meaning() {
    let id = [7u8; 16];
    let mut heads: Vec<Vec<u8>> = Vec::new();
    for kind in [1u8, 2, 3] {
        heads.push([&[1, kind][..], &id].concat());
    }
    for flag in [0u8, 1, 2] {
        heads.push(vec![1, 1, flag]);
        heads.push([&[1, 1, flag][..], &id].concat());
        for count in [0u8, 1, 2, 33] {
            heads.push([&[1, 1, flag][..], &id, &[count]].concat());
            heads.push([&[1, 1, flag][..], &id, &[count], &id].concat());
            heads.push([&[1, 1, flag][..], &id, &[count], &id, &id].concat());
            heads.push([&[1, 1, flag][..], &id, &[count], &id, &[8u8; 16]].concat());
        }
    }
    let mut decoded = 0u32;
    for head in &heads {
        for len in 0..=2 {
            for tail in 0..(1u32 << (8 * len)) {
                let bytes = [&head[..], &tail.to_be_bytes()[4 - len..]].concat();
                decoded += u32::from(decode(&bytes).is_some());
                one_meaning(&bytes);
            }
        }
    }
    assert!(decoded > 10_000, "{decoded}");
}
