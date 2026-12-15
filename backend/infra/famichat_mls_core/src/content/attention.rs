//! Cover every variant of an already opened event. The bound fixes the
//! strings and buffers. The target, reply, reaction direction and piece
//! numbers vary. Codec validity is checked separately by the content tests.
use super::*;

#[kani::proof]
fn only_text_and_attachment_start_messages() {
    let target = ClientMessageId(kani::any());
    let file = FileRef {
        blob: BlobId(1),
        key: [0; 32],
        sha256: [0; 32],
        size: 1,
        packing: Packing::None,
    };
    let kind: u8 = kani::any();
    let event = match kind {
        TEXT => Some(MessageEvent::Text {
            text: String::new(),
            reply_to: kani::any::<bool>().then_some(target),
            mentions: Vec::new(),
        }),
        ATTACH => Some(MessageEvent::Attachment(Attachment {
            file: Some(file),
            mime: String::new(),
            name: String::new(),
            width: 0,
            height: 0,
            duration_ms: 0,
            preview: Vec::new(),
            inline: Vec::new(),
            display: None,
            caption: String::new(),
        })),
        EDIT => Some(MessageEvent::Edit {
            target,
            text: String::new(),
        }),
        REACT => Some(MessageEvent::Reaction {
            target,
            emoji: String::new(),
            on: kani::any(),
        }),
        FOLLOW => Some(MessageEvent::Follow {
            target,
            file: Some(file),
            display: None,
        }),
        PIECE => Some(MessageEvent::Piece {
            target,
            piece: Piece {
                index: kani::any(),
                last: kani::any(),
                file,
            },
        }),
        _ => None,
    };
    assert_eq!(
        starts_message(event.as_ref()),
        matches!(kind, TEXT | ATTACH)
    );
}
