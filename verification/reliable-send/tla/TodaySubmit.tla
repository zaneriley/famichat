----------------------------- MODULE TodaySubmit ------------------------------
(* The compose box as it was before the fix of 2026-11-29 (kept as the
   record of the root cause of dropped messages).
   The browser sends two kinds of events on ONE ordered LiveView socket:
     keyup(value)  - debounced 100 ms (phx-keyup + phx-debounce)
     submit        - on Enter (phx-submit); the handler IGNORES its params
   The server kept `cur` (socket.assigns.current_message) and sent THAT.

   Mode = "today"   submit sends the server copy `cur`
   Mode = "flush"   like today, but the browser flushes the pending keyup
                    before the submit event (what one might ASSUME happens)
   Mode = "fixed"   the submit event carries the text itself               *)
EXTENDS Naturals, Sequences

CONSTANTS MaxTexts, Mode
VARIABLES dom,       \* text in the input now (0 = empty; texts are 1, 2, ...)
          typed,     \* how many texts the user has typed so far
          debounce,  \* value of the keyup waiting for its timer (0 = none)
          queue,     \* events in flight to the server, in order
          cur,       \* server copy of the input
          intended,  \* what the user meant to send, in order
          sent       \* what the server handed to the send path, in order
vars == <<dom, typed, debounce, queue, cur, intended, sent>>

Init == dom = 0 /\ typed = 0 /\ debounce = 0 /\ queue = <<>> /\ cur = 0
        /\ intended = <<>> /\ sent = <<>>

Type ==      \* user types a new text (replaces the box content)
  /\ typed < MaxTexts
  /\ typed' = typed + 1 /\ dom' = typed + 1 /\ debounce' = typed + 1
  /\ UNCHANGED <<queue, cur, intended, sent>>

DebounceFires ==
  /\ debounce # 0
  /\ queue' = Append(queue, [e |-> "keyup", v |-> debounce]) /\ debounce' = 0
  /\ UNCHANGED <<dom, typed, cur, intended, sent>>

PressEnter ==   \* only counts as intent when the box is not empty
  /\ dom # 0
  /\ intended' = Append(intended, dom)
  /\ dom' = 0
  /\ IF Mode = "flush" /\ debounce # 0
       THEN /\ queue' = queue \o << [e |-> "keyup", v |-> debounce],
                                     [e |-> "submit", v |-> 0] >>
            /\ debounce' = 0
       ELSE /\ queue' = Append(queue, [e |-> "submit",
                                       v |-> IF Mode = "fixed" THEN dom ELSE 0])
            /\ debounce' = IF Mode = "fixed" THEN 0 ELSE debounce
  /\ UNCHANGED <<typed, cur, sent>>

ServerHandles ==
  /\ queue # <<>>
  /\ queue' = Tail(queue)
  /\ LET ev == Head(queue) IN
       IF ev.e = "keyup"
         THEN cur' = ev.v /\ sent' = sent
         ELSE LET body == IF Mode = "fixed" THEN ev.v ELSE cur IN
                /\ sent' = IF body = 0 THEN sent ELSE Append(sent, body)
                /\ cur' = 0
  /\ UNCHANGED <<dom, typed, debounce, intended>>

Next == Type \/ DebounceFires \/ PressEnter \/ ServerHandles
Spec == Init /\ [][Next]_vars /\ WF_vars(DebounceFires) /\ WF_vars(ServerHandles)

Quiet == queue = <<>> /\ debounce = 0
\* When nothing is in flight, exactly the intended texts were sent, in order.
SentWhatWasMeant == Quiet => sent = intended
===============================================================================
