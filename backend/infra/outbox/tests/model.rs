//! Model check of the outbox: one sender, a model server, and a connection
//! that can drop. `explore` walks every order of events inside the bounds
//! (breadth first), so the first failure it returns is the shortest one.
//!
//! Faults in the model:
//!   - disconnect: replies in flight are lost. Requests in flight become
//!     "ghosts": the server can still store them later, or never.
//!   - timeout: the sender gives up the wait and sends again, while the
//!     first request is still on its way.
//!   - reject: the server refuses one chosen message every time.
//!
//! The model server stores a message once per client message id (the unique
//! index in Postgres) and replies only after it stored the message.
//!
//! Part 1 checks the real outbox for every order of events inside the
//! bounds. Part 2 plants one bug at a time. Each planted bug MUST make a
//! property fail. If one passes, the model check is too weak to trust.
//!
//! The properties are the functions `broken_property` and
//! `broken_after_heal`. A person owns those statements.

use famichat_outbox::{step, Effect, Event, State, Status};
use std::collections::HashSet;

type Step = fn(&State, Event) -> (State, Vec<Effect>);

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct Request {
    cid: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
enum Reply {
    Ack(String),
    Reject(String),
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Hash)]
struct World {
    outbox: State,
    submitted: usize,
    /// Requests on the live connection, oldest first.
    inflight: Vec<Request>,
    /// Replies on the live connection, oldest first.
    replies: Vec<Reply>,
    /// One queue of requests per dead connection.
    ghosts: Vec<Vec<Request>>,
    /// The server's conversation log.
    log: Vec<String>,
    /// How many log rows the sender's server list shows.
    shown: usize,
    disconnects: usize,
    timeouts: usize,
}

#[derive(Clone, Copy)]
struct Options {
    step: Step,
    server_dedupes: bool,
    messages: usize,
    max_disconnects: usize,
    max_timeouts: usize,
    reject_index: Option<usize>,
}

impl Options {
    fn new(messages: usize, max_disconnects: usize, max_timeouts: usize) -> Self {
        Options {
            step,
            server_dedupes: true,
            messages,
            max_disconnects,
            max_timeouts,
            reject_index: None,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    LateStored,
    LateLost,
    Other,
}

struct Next {
    label: String,
    kind: Kind,
    world: World,
}

/// The message number of a client message id. A planted bug can add a
/// suffix to the id; the number in front stays.
fn index_of(cid: &str) -> usize {
    let digits: String = cid.chars().take_while(char::is_ascii_digit).collect();
    digits
        .parse()
        .expect("a cid in the model starts with a number")
}

fn dispatch(mut world: World, event: Event, options: &Options) -> World {
    let (state, effects) = (options.step)(&world.outbox, event);
    world.outbox = state;
    for effect in effects {
        let Effect::Send { cid, .. } = effect else {
            panic!("upload in text model")
        };
        world.inflight.push(Request { cid });
    }
    world
}

fn store(mut world: World, request: &Request, options: &Options) -> World {
    let known = world.log.contains(&request.cid);
    if !(known && options.server_dedupes) {
        world.log.push(request.cid.clone());
    }
    world
}

/// Every step that can happen next.
fn next_steps(world: &World, options: &Options) -> Vec<Next> {
    let mut steps = Vec::new();
    let mut add = |label: String, kind: Kind, world: World| steps.push(Next { label, kind, world });
    let rejected = |cid: &str| Some(index_of(cid)) == options.reject_index;

    if world.submitted < options.messages {
        let cid = world.submitted.to_string();
        let mut typed = world.clone();
        typed.submitted += 1;
        let event = Event::Submit {
            cid: cid.clone(),
            payload: famichat_outbox::Payload::Text {
                body: format!("text {cid}"),
            },
            at: None,
        };
        add(
            format!("submit {cid}"),
            Kind::Other,
            dispatch(typed, event, options),
        );
    }

    if !world.outbox.online {
        add(
            "connect".into(),
            Kind::Other,
            dispatch(world.clone(), Event::Online, options),
        );
    } else {
        if world.disconnects < options.max_disconnects {
            let mut dropped = world.clone();
            if !dropped.inflight.is_empty() {
                let queue = std::mem::take(&mut dropped.inflight);
                dropped.ghosts.push(queue);
            }
            dropped.replies.clear();
            dropped.disconnects += 1;
            add(
                "disconnect".into(),
                Kind::Other,
                dispatch(dropped, Event::Offline, options),
            );
        }

        if let Some(request) = world.inflight.first() {
            let mut base = world.clone();
            base.inflight.remove(0);
            if rejected(&request.cid) {
                base.replies.push(Reply::Reject(request.cid.clone()));
                add(format!("server rejects {}", request.cid), Kind::Other, base);
            } else {
                let mut stored = store(base, request, options);
                stored.replies.push(Reply::Ack(request.cid.clone()));
                add(
                    format!("server stores {}", request.cid),
                    Kind::Other,
                    stored,
                );
            }
        }

        if let Some(reply) = world.replies.first() {
            let mut base = world.clone();
            base.replies.remove(0);
            let (label, event) = match reply {
                Reply::Ack(cid) => (format!("reply ack {cid}"), Event::Ack { cid: cid.clone() }),
                Reply::Reject(cid) => (
                    format!("reply reject {cid}"),
                    Event::Reject {
                        cid: cid.clone(),
                        reason: Some("refused".into()),
                    },
                ),
            };
            add(label, Kind::Other, dispatch(base, event, options));
        }

        let sending = world
            .outbox
            .entries
            .iter()
            .find(|entry| entry.status == Status::Sending);
        if let Some(entry) = sending {
            if world.timeouts < options.max_timeouts {
                let mut waited = world.clone();
                waited.timeouts += 1;
                let event = Event::Timeout {
                    cid: entry.cid.clone(),
                };
                add(
                    format!("timeout {}", entry.cid),
                    Kind::Other,
                    dispatch(waited, event, options),
                );
            }
        }

        if world.shown < world.log.len() {
            let cid = world.log[world.shown].clone();
            let mut seen = world.clone();
            seen.shown += 1;
            add(
                format!("list shows {cid}"),
                Kind::Other,
                dispatch(seen, Event::Shown { cid }, options),
            );
        }
    }

    for (at, queue) in world.ghosts.iter().enumerate() {
        let request = &queue[0];
        let mut base = world.clone();
        base.ghosts[at].remove(0);
        base.ghosts.retain(|other| !other.is_empty());
        if !rejected(&request.cid) {
            add(
                format!("late request {} is stored", request.cid),
                Kind::LateStored,
                store(base.clone(), request, options),
            );
        }
        add(
            format!("late request {} is lost", request.cid),
            Kind::LateLost,
            base,
        );
    }

    steps
}

/// The properties that must hold in every state. Returns a name or None.
fn broken_property(world: &World) -> Option<&'static str> {
    let logged: Vec<usize> = world.log.iter().map(|cid| index_of(cid)).collect();

    // NO DUPLICATE: the log holds each submitted message at most once.
    let distinct: HashSet<usize> = logged.iter().copied().collect();
    if distinct.len() != logged.len() {
        return Some("NO_DUPLICATE");
    }

    // ORDER: the log holds one sender's messages in the order of submit.
    if logged.windows(2).any(|pair| pair[1] < pair[0]) {
        return Some("ORDER");
    }

    // NO DROP: each submitted message is on the screen in every state, in
    // the server list or in the outbox. ONCE: and not in both.
    let in_list: HashSet<usize> = logged[..world.shown].iter().copied().collect();
    let in_outbox: Vec<usize> = world
        .outbox
        .entries
        .iter()
        .map(|entry| index_of(&entry.cid))
        .collect();
    for message in 0..world.submitted {
        let copies = usize::from(in_list.contains(&message))
            + in_outbox.iter().filter(|&&other| other == message).count();
        if copies == 0 {
            return Some("NO_DROP");
        }
        if copies > 1 {
            return Some("SHOWN_ONCE");
        }
    }

    // NOTHING SENT WHILE OFFLINE.
    if !world.outbox.online && !world.inflight.is_empty() {
        return Some("SEND_OFFLINE");
    }

    None
}

/// EVENTUALLY: when the faults stop, every message that the server does not
/// refuse gets into the log and into the server list, and the outbox holds
/// only refused messages. Checked from every state that `explore` reaches.
fn broken_after_heal(world: &World, options: &Options) -> Option<&'static str> {
    let calm = Options {
        max_disconnects: 0,
        max_timeouts: 0,
        messages: world.submitted,
        ..*options
    };
    let mut current = world.clone();

    for _round in 0..200 {
        if let Some(broken) = broken_property(&current) {
            return Some(broken);
        }
        // Late requests arrive first: the worst case for order and duplicates.
        let mut steps = next_steps(&current, &calm);
        let pick = steps
            .iter()
            .position(|next| next.kind == Kind::LateStored)
            .or_else(|| steps.iter().position(|next| next.kind != Kind::LateLost));
        match pick {
            Some(at) => current = steps.swap_remove(at).world,
            None => break,
        }
    }

    let logged: HashSet<usize> = current.log.iter().map(|cid| index_of(cid)).collect();
    for message in 0..current.submitted {
        if Some(message) != options.reject_index && !logged.contains(&message) {
            return Some("EVENTUALLY_STORED");
        }
    }
    if current.shown != current.log.len() {
        return Some("EVENTUALLY_SHOWN");
    }
    if current
        .outbox
        .entries
        .iter()
        .any(|entry| entry.status != Status::Failed)
    {
        return Some("OUTBOX_DRAINS");
    }
    if let Some(refused) = options.reject_index {
        let visible = current
            .outbox
            .entries
            .iter()
            .any(|entry| index_of(&entry.cid) == refused);
        if refused < current.submitted && !visible {
            return Some("REFUSED_STAYS_VISIBLE");
        }
    }
    None
}

struct Violation {
    property: &'static str,
    trace: Vec<String>,
}

struct Explored {
    states: usize,
    violation: Option<Violation>,
}

/// Walk every reachable state.
fn explore(options: &Options) -> Explored {
    let start = World::default();
    let mut seen: HashSet<World> = HashSet::from([start.clone()]);
    let mut frontier: Vec<(World, Vec<String>)> = vec![(start, Vec::new())];

    while !frontier.is_empty() {
        let mut next_frontier = Vec::new();
        for (world, trace) in frontier {
            if let Some(property) =
                broken_property(&world).or_else(|| broken_after_heal(&world, options))
            {
                return Explored {
                    states: seen.len(),
                    violation: Some(Violation { property, trace }),
                };
            }
            for next in next_steps(&world, options) {
                if seen.insert(next.world.clone()) {
                    let mut path = trace.clone();
                    path.push(next.label);
                    next_frontier.push((next.world, path));
                }
            }
        }
        frontier = next_frontier;
    }

    Explored {
        states: seen.len(),
        violation: None,
    }
}

// -- Part 1: the real outbox ------------------------------------------------

fn assert_no_violation(name: &str, options: Options, expected_states: usize) {
    let result = explore(&options);
    match &result.violation {
        None => println!(
            "outbox model: {name}: {} states, no violation",
            result.states
        ),
        Some(violation) => panic!(
            "outbox model: {name}: {} after {} steps: {}",
            violation.property,
            violation.trace.len(),
            violation.trace.join(" -> ")
        ),
    }
    // The count is the same as the count of the JavaScript model that ran
    // against the first (JavaScript) outbox. A change of the count means a
    // change of behaviour, so look before you update the number.
    assert_eq!(result.states, expected_states, "{name}: number of states");
}

#[test]
fn three_messages_two_disconnects_two_timeouts() {
    assert_no_violation(
        "3 messages, 2 disconnects, 2 timeouts",
        Options::new(3, 2, 2),
        10_373,
    );
}

#[test]
fn four_messages_three_disconnects_two_timeouts() {
    assert_no_violation(
        "4 messages, 3 disconnects, 2 timeouts",
        Options::new(4, 3, 2),
        87_162,
    );
}

#[test]
fn five_messages_two_disconnects_one_timeout() {
    assert_no_violation(
        "5 messages, 2 disconnects, 1 timeout",
        Options::new(5, 2, 1),
        17_306,
    );
}

#[test]
fn four_messages_and_the_server_refuses_the_second() {
    let options = Options {
        reject_index: Some(1),
        ..Options::new(4, 2, 1)
    };
    assert_no_violation(
        "4 messages, 2 disconnects, 1 timeout, the server refuses the second",
        options,
        5_542,
    );
}

/// A larger bound than the JavaScript model could run in a pull request.
#[test]
#[ignore = "large: run with --ignored (about 3 minutes in release mode)"]
fn six_messages_three_disconnects_three_timeouts() {
    let result = explore(&Options::new(6, 3, 3));
    println!(
        "outbox model: 6 messages, 3 disconnects, 3 timeouts: {} states",
        result.states
    );
    assert!(result.violation.is_none());
}

// -- Part 2: planted bugs -----------------------------------------------------
// Each planted bug wraps the real `step` and breaks one rule.

fn assert_found(name: &str, options: Options, expected: &[&str]) {
    let result = explore(&options);
    match result.violation {
        None => panic!("planted bug NOT FOUND: {name}"),
        Some(violation) => {
            println!(
                "planted bug: {name}: {} after {} steps: {}",
                violation.property,
                violation.trace.len(),
                violation.trace.join(" -> ")
            );
            assert!(
                expected.contains(&violation.property),
                "{name}: found {} but expected one of {expected:?}",
                violation.property
            );
        }
    }
}

fn small() -> Options {
    Options::new(2, 1, 1)
}

/// Rule 2 broken on the server: no unique index on the client message id.
#[test]
fn planted_server_stores_a_repeated_client_message_id() {
    let options = Options {
        server_dedupes: false,
        ..small()
    };
    assert_found(
        "server stores a repeated client message id",
        options,
        &["NO_DUPLICATE"],
    );
}

/// Rule 2 broken on the client: a retry gets a new id.
#[test]
fn planted_a_retry_uses_a_new_client_message_id() {
    fn broken(state: &State, event: Event) -> (State, Vec<Effect>) {
        let requeues = matches!(
            event,
            Event::Timeout { .. } | Event::Offline | Event::Online
        );
        let (mut next, mut effects) = step(state, event);
        if !requeues {
            return (next, effects);
        }
        let was_sending: Vec<&str> = state
            .entries
            .iter()
            .filter(|entry| entry.status == Status::Sending)
            .map(|entry| entry.cid.as_str())
            .collect();
        let rename = |cid: &mut String| {
            if was_sending.contains(&cid.as_str()) {
                cid.push_str("-again");
            }
        };
        next.entries
            .iter_mut()
            .for_each(|entry| rename(&mut entry.cid));
        for effect in &mut effects {
            let Effect::Send { cid, .. } = effect else {
                panic!("upload in text model")
            };
            rename(cid);
        }
        (next, effects)
    }
    let options = Options {
        step: broken,
        ..small()
    };
    assert_found(
        "a retry uses a new client message id",
        options,
        &["NO_DUPLICATE", "SHOWN_ONCE"],
    );
}

/// Rule 3 broken: all queued messages are sent at once.
#[test]
fn planted_more_than_one_message_is_in_flight() {
    fn broken(state: &State, event: Event) -> (State, Vec<Effect>) {
        let (mut next, mut effects) = step(state, event);
        if !next.online {
            return (next, effects);
        }
        for entry in &mut next.entries {
            if entry.status == Status::Queued {
                entry.status = Status::Sending;
                effects.push(Effect::Send {
                    cid: entry.cid.clone(),
                    body: match &entry.payload {
                        famichat_outbox::Payload::Text { body } => body.clone(),
                        _ => panic!("file in text model"),
                    },
                });
            }
        }
        (next, effects)
    }
    let options = Options {
        step: broken,
        ..small()
    };
    assert_found("more than one message is in flight", options, &["ORDER"]);
}

/// Rule 4 broken: the entry is dropped when it is sent.
#[test]
fn planted_an_entry_is_dropped_when_it_is_sent() {
    fn broken(state: &State, event: Event) -> (State, Vec<Effect>) {
        let (mut next, effects) = step(state, event);
        next.entries.retain(|entry| entry.status != Status::Sending);
        (next, effects)
    }
    let options = Options {
        step: broken,
        ..small()
    };
    assert_found("an entry is dropped when it is sent", options, &["NO_DROP"]);
}

/// Rule 4 broken: the entry is dropped at the reply, before the list shows it.
#[test]
fn planted_an_entry_is_dropped_at_the_reply() {
    fn broken(state: &State, event: Event) -> (State, Vec<Effect>) {
        let (mut next, effects) = step(state, event);
        next.entries.retain(|entry| entry.status != Status::Acked);
        (next, effects)
    }
    let options = Options {
        step: broken,
        ..small()
    };
    assert_found("an entry is dropped at the reply", options, &["NO_DROP"]);
}

/// No retry: a message in flight at a disconnect is not sent again.
#[test]
fn planted_a_message_in_flight_at_a_disconnect_is_not_sent_again() {
    fn broken(state: &State, event: Event) -> (State, Vec<Effect>) {
        match event {
            Event::Online | Event::Offline => {
                let mut next = state.clone();
                next.online = event == Event::Online;
                (next, Vec::new())
            }
            other => step(state, other),
        }
    }
    let options = Options {
        step: broken,
        ..small()
    };
    assert_found(
        "a message in flight at a disconnect is not sent again",
        options,
        &["EVENTUALLY_STORED", "OUTBOX_DRAINS"],
    );
}

/// A refused message disappears without a word.
#[test]
fn planted_a_refused_message_is_removed() {
    fn broken(state: &State, event: Event) -> (State, Vec<Effect>) {
        let (mut next, effects) = step(state, event);
        next.entries.retain(|entry| entry.status != Status::Failed);
        (next, effects)
    }
    let options = Options {
        step: broken,
        reject_index: Some(0),
        ..small()
    };
    assert_found(
        "a refused message is removed",
        options,
        &["NO_DROP", "REFUSED_STAYS_VISIBLE"],
    );
}
