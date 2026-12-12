//! Both submit orders, then all reachable states for this fixed event set.
//! No new submissions or restores after the two initial entries.
//! Check outgoing actions and recovery data at every step (ATT-03, MSG-02).

use famichat_outbox::{abi::step_json, step, stored_entries, Effect, Event, State, Status};
use serde_json::{json, Value};
use std::collections::{HashSet, VecDeque};

#[test]
fn explore_one_file_and_one_text() {
    let file_id = || "file".to_string();
    let text_id = || "text".to_string();
    let events = [
        Event::Online,
        Event::Offline,
        Event::CancelFile { cid: file_id() },
        Event::FileFailed {
            cid: file_id(),
            reason: None,
        },
        Event::Uploaded { cid: file_id() },
        Event::Retry { cid: file_id() },
        Event::Shown { cid: file_id() },
        Event::Ack { cid: file_id() },
        Event::Timeout { cid: file_id() },
        Event::Reject {
            cid: file_id(),
            reason: None,
        },
        Event::Retry { cid: text_id() },
        Event::Shown { cid: text_id() },
        Event::Ack { cid: text_id() },
        Event::Timeout { cid: text_id() },
        Event::Reject {
            cid: text_id(),
            reason: None,
        },
        Event::Discard { cid: text_id() },
    ];
    let mut pending = VecDeque::new();
    let mut seen = HashSet::new();
    let mut edges = 0;
    let mut cancelled = 0;
    let file = Event::Submit {
        cid: file_id(),
        payload: famichat_outbox::Payload::File {
            file: famichat_outbox::FileRef {},
        },
        at: None,
    };
    let text = Event::Submit {
        cid: text_id(),
        payload: famichat_outbox::Payload::Text {
            body: "private-doc.pdf".into(),
        },
        at: None,
    };
    for (first, last) in [(file.clone(), text.clone()), (text, file)] {
        let (s, _) = step(&State::default(), first);
        pending.push_back(step(&s, last).0);
    }
    while let Some(state) = pending.pop_front() {
        if !seen.insert(state.clone()) {
            continue;
        }
        for event in &events {
            let (next, effects) = step(&state, event.clone());
            edges += 1;
            assert!(
                next.entries
                    .iter()
                    .filter(|e| e.status == Status::Sending)
                    .count()
                    <= 1
            );
            assert!(next.online || effects.is_empty());
            assert!(stored_entries(&next).iter().all(|e| e.cid == "text"));
            let file_status =
                |s: &State| s.entries.iter().find(|e| e.cid == "file").map(|e| e.status);
            // Text receipts and timeouts cannot finish the whole file.
            if matches!(event, Event::Ack{cid} | Event::Shown{cid} |
                Event::Reject{cid,..} | Event::Timeout{cid} if cid=="file")
            {
                assert_eq!(state, next);
                assert!(effects.is_empty());
            }
            if file_status(&state).is_none() {
                assert!(file_status(&next).is_none());
            }
            if matches!(event, Event::CancelFile { .. })
                && matches!(file_status(&state), Some(Status::Queued | Status::Failed))
            {
                assert!(file_status(&next).is_none());
                cancelled += 1;
            }
            for effect in effects {
                match effect {
                    Effect::Send { cid, body } => {
                        assert_eq!(cid, "text");
                        assert_eq!(body, "private-doc.pdf");
                    }
                    Effect::Upload { cid } => {
                        assert_eq!(cid, "file");
                        assert_eq!(file_status(&next), Some(Status::Sending));
                    }
                }
            }
            if next.online && next.entries.iter().any(|e| e.status == Status::Queued) {
                assert!(next.entries.iter().any(|e| e.status == Status::Sending));
            }
            pending.push_back(next);
        }
    }
    assert!(cancelled > 0);
    println!(
        "{} states, {} transitions, {} eligible cancellations",
        seen.len(),
        edges,
        cancelled
    );
}

#[test]
fn restore_rejects_ambiguous_input() {
    for item in [
        json!({"cid":"1","body":"name","file":{}}),
        json!({"cid":"1","file":{"body":"x"}}),
    ] {
        let request = json!({"state":State::default(),"event":{"type":"restore","entries":[item]}});
        let reply: Value =
            serde_json::from_slice(&step_json(request.to_string().as_bytes())).unwrap();
        assert!(reply.get("error").is_some(), "{reply}");
    }
}
