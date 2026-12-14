//! Single rules of the outbox, and the JSON boundary that the browser uses.

use famichat_outbox::abi::{outbox_alloc, outbox_free, outbox_step, step_json};
use famichat_outbox::{step, stored_entries, Effect, Event, State, Status, StoredEntry};
use serde_json::{json, Value};

fn submit(cid: &str, body: &str) -> Event {
    Event::Submit {
        cid: cid.into(),
        payload: famichat_outbox::Payload::Text { body: body.into() },
        at: None,
    }
}

fn run(state: &State, events: Vec<Event>) -> (State, Vec<Effect>) {
    let mut current = state.clone();
    let mut all = Vec::new();
    for event in events {
        let (next, effects) = step(&current, event);
        current = next;
        all.extend(effects);
    }
    (current, all)
}

#[test]
fn takes_the_text_as_an_argument_and_ignores_a_blank_text() {
    let (state, _) = step(&State::default(), submit("a", "   "));
    assert!(state.entries.is_empty());

    let (state, _) = step(&state, submit("a", "hello"));
    assert_eq!(state.entries.len(), 1);
    assert_eq!(
        state.entries[0].payload,
        famichat_outbox::Payload::Text {
            body: "hello".into()
        }
    );
    assert_eq!(state.entries[0].status, Status::Queued);
}

#[test]
fn a_second_submit_with_the_same_id_changes_nothing() {
    let (first, _) = step(&State::default(), submit("a", "hello"));
    let (second, _) = step(&first, submit("a", "other text"));
    assert_eq!(first, second);
}

#[test]
fn keeps_a_restored_entry_in_front_of_a_new_one_and_sends_it_again() {
    let stored = StoredEntry {
        cid: "old".into(),
        payload: famichat_outbox::Payload::Text { body: "old".into() },
        at: None,
        status: Some("sending".into()),
        reason: None,
    };
    let (state, effects) = run(
        &State::default(),
        vec![
            submit("new", "new"),
            Event::Restore {
                entries: vec![stored],
            },
            Event::Online,
        ],
    );
    assert_eq!(
        effects,
        vec![Effect::Send {
            cid: "old".into(),
            body: "old".into()
        }]
    );
    let order: Vec<&str> = state
        .entries
        .iter()
        .map(|entry| entry.cid.as_str())
        .collect();
    assert_eq!(order, ["old", "new"]);
}

#[test]
fn a_failed_entry_waits_for_the_person() {
    let (state, effects) = run(
        &State::default(),
        vec![
            Event::Online,
            submit("a", "one"),
            Event::Reject {
                cid: "a".into(),
                reason: Some("too_long".into()),
            },
            submit("b", "two"),
        ],
    );
    assert_eq!(state.entries[0].status, Status::Failed);
    assert_eq!(state.entries[0].reason.as_deref(), Some("too_long"));
    // The refused message is not sent again by itself; the next one goes.
    assert_eq!(effects.len(), 2);

    let (retried, effects) = step(&state, Event::Retry { cid: "a".into() });
    assert_eq!(retried.entries[0].status, Status::Queued);
    assert!(effects.is_empty(), "b is in flight, so a waits");

    let (discarded, _) = step(&state, Event::Discard { cid: "a".into() });
    assert_eq!(discarded.entries.len(), 1);
    assert_eq!(discarded.entries[0].cid, "b");
}

#[test]
fn discard_does_not_remove_a_message_that_is_not_failed() {
    let (state, _) = run(&State::default(), vec![Event::Online, submit("a", "one")]);
    let (after, _) = step(&state, Event::Discard { cid: "a".into() });
    assert_eq!(state, after);
}

#[test]
fn an_acked_entry_is_not_kept_across_a_reload() {
    let (state, _) = run(
        &State::default(),
        vec![
            Event::Online,
            submit("a", "one"),
            submit("b", "two"),
            Event::Ack { cid: "a".into() },
        ],
    );
    let kept: Vec<String> = stored_entries(&state)
        .into_iter()
        .map(|entry| entry.cid)
        .collect();
    assert_eq!(kept, ["b"]);
}

// -- The JSON boundary --------------------------------------------------------

fn call(input: Value) -> Value {
    serde_json::from_slice(&step_json(input.to_string().as_bytes())).expect("JSON out")
}

#[test]
fn json_step_gives_state_effects_and_stored_entries() {
    let out = call(json!({
        "state": {"entries": [], "online": true},
        "event": {"type": "submit", "cid": "a", "body": "hello", "at": 5}
    }));
    assert_eq!(
        out,
        json!({
            "state": {"entries": [{"cid": "a", "body": "hello", "at": 5, "status": "sending"}], "online": true},
            "effects": [{"type": "send", "cid": "a", "body": "hello"}],
            "stored": [{"cid": "a", "body": "hello", "at": 5, "status": "sending"}]
        })
    );
}

#[test]
fn json_step_ignores_an_event_that_it_does_not_know() {
    let state =
        json!({"entries": [{"cid": "a", "body": "x", "status": "queued"}], "online": false});
    let out = call(json!({"state": state, "event": {"type": "from-the-future", "cid": "a"}}));
    assert_eq!(out["state"], state);
    assert_eq!(out["effects"], json!([]));
}

#[test]
fn json_step_reads_stored_entries_loosely() {
    let out = call(json!({
        "state": {"entries": [], "online": false},
        "event": {"type": "restore", "entries": [
            {"cid": "a", "body": "one", "at": "not a number", "status": 7, "reason": null},
            {"cid": "b", "body": "two", "at": 3, "status": "failed", "reason": "too_long"},
            {"cid": "a", "body": "a second copy", "status": "queued"}
        ]}
    }));
    assert_eq!(
        out["state"]["entries"],
        json!([
            {"cid": "a", "body": "one", "status": "queued"},
            {"cid": "b", "body": "two", "at": 3, "status": "failed", "reason": "too_long"}
        ])
    );
}

#[test]
fn json_step_reports_bad_input_and_does_not_panic() {
    for bad in [
        "",
        "not json",
        "{}",
        r#"{"state":{"entries":[],"online":true}}"#,
        r#"{"state":7,"event":{"type":"online"}}"#,
    ] {
        let out: Value = serde_json::from_slice(&step_json(bad.as_bytes())).expect("JSON out");
        assert!(out["error"].is_string(), "input {bad:?} gave {out}");
    }
}

#[test]
#[allow(unsafe_code, reason = "this test calls the raw pointer ABI")]
fn the_pointer_interface_gives_the_same_bytes_as_step_json() {
    let input = json!({
        "state": {"entries": [], "online": true},
        "event": {"type": "submit", "cid": "a", "body": "héllo ✓"}
    })
    .to_string()
    .into_bytes();
    let expected = step_json(&input);

    // SAFETY: the buffers come from this module and are used once, as the
    // contract of each function says.
    let got = unsafe {
        let ptr = outbox_alloc(input.len());
        core::ptr::copy_nonoverlapping(input.as_ptr(), ptr, input.len());
        let out = outbox_step(ptr, input.len());
        let mut length = [0u8; 4];
        core::ptr::copy_nonoverlapping(out, length.as_mut_ptr(), 4);
        let length = u32::from_le_bytes(length) as usize;
        let bytes = core::slice::from_raw_parts(out.add(4), length).to_vec();
        outbox_free(out, 4 + length);
        bytes
    };
    assert_eq!(got, expected);
}
