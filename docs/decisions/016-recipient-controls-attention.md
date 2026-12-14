# ADR 016 — The recipient controls attention

**Accepted · 14 December 2026**

People should be able to find what they missed, choose what interrupts
them and read privately. A sender needs to know whether a message was
accepted. Only an explicit response can convey agreement.

This decision sets the product rules. See the [requirements register](../requirements.yml)
for implementation status. The [alpha limits](../NOW.md#what-the-system-protects)
still apply.

## What each signal means

| Signal | Evidence | Consequence |
| --- | --- | --- |
| Sent | The server committed the message. | Confirm the send once. Reconcile an uncertain retry by the same message ID. |
| Delivered | A device can recover the data through a continuous position in the log. | Advance delivery for that device only. A file preview cannot authorize deletion of the last downloadable copy. |
| Unread | This person has a new visible incoming message beyond their catch-up position. | Count it once. Exclude their own messages, removed messages, edits, reactions and extra file parts. |
| Caught up | The person progressed through the conversation or explicitly marked it read. | Sync their private position across devices. Keep the reading location on each device independent. |
| Read receipt | Both people opted in when the qualifying read occurred and still permit sharing. | Share only the permitted indication. Never backfill activity from before consent. |

A socket acknowledgment, a background tab, a notification tap or sending
a message cannot establish that someone read earlier messages. Keep gaps
until the person catches up or explicitly marks them read. Receipt sharing,
typing and presence default to off. The device confirmations required by
[ADR 014](014-server-holds-as-little-as-possible.md) remain independent.

## Who can interrupt

- Each person chooses alerts per conversation. Start direct and family
  conversations with all messages and neighborhood conversations on quiet.
  Each device can restrict interruptions and lock-screen detail further.
  Senders and administrators cannot override these choices.
- Ask for permission when someone enables alerts on that device. Default
  to a generic FamiChat notification. Keep message content out of push.
- For a new message or reply, give at most one eligible alert per device.
  Group related arrivals. Keep edits, reactions, replays, file parts and
  messages from the same person silent. Muting preserves a quiet in-app
  marker without external alerts or a burst when the mute ends.
- Preserve the reader's place in history. Update the existing jump control
  and its accessible name. Catching up elsewhere clears the indicator
  without scrolling this device.

## When authority changes

Recheck the signed-in person, device, chat and target before opening an
alert. Never fall through to the currently open chat. If a message has
gone, show safe context only where access still holds.

Keep work during temporary disconnection. If the audience expands, ask
the sender to review recipients before releasing pending work. A failed
identity check pauses sends and retries. Confirmed loss of access stops
those actions and closes affected surfaces. Cancel transitions and late
updates that could expose withdrawn content. Prior device copies remain
a separate retention concern.

## Verification order

First separate delivery from personal progress. Then classify visible
arrivals and handle access changes. Test a multipart photo, a second
device reading history, a muted chat, a crash during download and an
old notification opened after someone else signs in. Repeat with motion
disabled and on independent devices.

## Open decision

Investigate whether a sender can indicate that an encrypted event is
eligible for an alert. This would reveal an additional distinction to
the service. No new metadata field, push transport or targeted mention
policy is approved by this decision.
