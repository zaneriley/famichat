---------------------------- MODULE Progress -----------------------------
(* ADRs 014, 016. Fixed log, one person with two devices. Row 2 is a
   photo. Arrival of the photo gives a preview. Save establishes recovery
   of the original. A crash loses volatile rows only. Only the loss cases clear
   durable data. No cap, membership changes, unsend or hostile clients.
   The seen set is an observer for the model, never sent to a server. *)
EXTENDS Naturals
CONSTANT Fault
Devices == {"phone","laptop"}
Rows == 1..3
VARIABLES cache, saved, delivered, seen, read, gone
v == <<cache, saved, delivered, seen, read, gone>>
Max(a,b) == IF a > b THEN a ELSE b
Init ==
  /\ cache = [d \in Devices |-> {}] /\ saved = cache
  /\ delivered = [d \in Devices |-> 0]
  /\ seen = {} /\ read = 0 /\ gone = 0

Arrive(d,i) ==
  /\ i > gone /\ i \notin cache[d]
  /\ cache' = [cache EXCEPT ![d] = @ \cup {i}]
  /\ read' = IF Fault = "ackReads" THEN Max(read,i) ELSE read
  /\ UNCHANGED <<saved, delivered, seen, gone>>

Save(d,i) ==
  /\ i \in cache[d] \ saved[d]
  /\ saved' = [saved EXCEPT ![d] = @ \cup {i}]
  /\ UNCHANGED <<cache, delivered, seen, read, gone>>

Crash(d) ==
  /\ cache[d] # saved[d]
  /\ cache' = [cache EXCEPT ![d] = saved[d]]
  /\ UNCHANGED <<saved, delivered, seen, read, gone>>

Confirm(d,i) ==
  /\ i > delivered[d]
  /\ CASE Fault = "gap" -> i \in saved[d]
       [] Fault = "preview" -> 1..i \subseteq (saved[d] \cup (cache[d] \cap {2}))
       [] Fault = "readConfirms" -> i <= read \/ 1..i \subseteq saved[d]
       [] OTHER -> 1..i \subseteq saved[d]
  /\ delivered' = IF Fault = "shared"
                  THEN [e \in Devices |-> Max(delivered[e],i)]
                  ELSE [delivered EXCEPT ![d] = i]
  /\ UNCHANGED <<cache, saved, seen, read, gone>>

(* Presentation can qualify a message even while full bytes are pending.
   This is a test assumption. Actual visibility rules are a separate choice. *)
Present(d,i) ==
  /\ i \in cache[d] /\ i > read
  /\ seen' = seen \cup {i}
  /\ read' = IF i = read + 1 \/ Fault = "jump" THEN i ELSE read
  /\ UNCHANGED <<cache, saved, delivered, gone>>

MarkThrough(i) ==
  /\ i > read /\ read' = i /\ seen' = seen \cup (1..i)
  /\ UNCHANGED <<cache, saved, delivered, gone>>

Reclaim ==
  /\ gone < 3
  /\ IF Fault = "oneDevice" THEN \E d \in Devices : delivered[d] > gone
                            ELSE \A d \in Devices : delivered[d] > gone
  /\ gone' = gone + 1
  /\ UNCHANGED <<cache, saved, delivered, seen, read>>

Fetch == \E d \in Devices, i \in Rows : Arrive(d,i)
Store == \E d \in Devices, i \in Rows : Save(d,i)
Report == /\ Fault # "stuck" /\ \E d \in Devices, i \in Rows : Confirm(d,i)
Steady == Fetch \/ Store \/ Report \/ Reclaim
          \/ (\E d \in Devices, i \in Rows : Present(d,i))
          \/ (\E i \in Rows : MarkThrough(i))
(* Lost browser data is different from a process restart. One case
   permits only the phone to clear its site data, another permits both.
   The server retains the historical delivery confirmation. *)
Lose(d) ==
  /\ Fault = "loseBoth" \/ (Fault = "losePhone" /\ d = "phone")
  /\ gone >= 2 /\ 2 \in saved[d]
  /\ saved' = [saved EXCEPT ![d] = {}]
  /\ cache' = [cache EXCEPT ![d] = {}]
  /\ UNCHANGED <<delivered, seen, read, gone>>
PhotoSurvives == gone >= 2 => \E d \in Devices : 2 \in saved[d]
Next == Steady \/ (\E d \in Devices : Crash(d) \/ Lose(d))
Spec == Init /\ [][Next]_v
Fair == Spec /\ <>[][Steady]_v /\ WF_v(Fetch) /\ WF_v(Store)
             /\ WF_v(Report) /\ WF_v(Reclaim)

ReadHasEvidence == 1..read \subseteq seen
DeliveryIsRecoverable == \A d \in Devices : 1..delivered[d] \subseteq saved[d]
EveryCopySafe == \A d \in Devices : 1..gone \subseteq saved[d]
Completes == <>(gone = 3)
=============================================================================
