------------------------------ MODULE Attention ------------------------------
(* ADR 016. One message, person and subscribed device, starting at the
   original append. The channel and worker can race. A client that opens
   this chat updates its in-app indicator independently of OS banners.
   eligible abstracts initial recipient policy and message classification.
   A dispatch is an attempt, including an uncertain provider response.
   The last policy check and claim form one atomic decision. We cannot
   recall a handoff, promise OS delivery or survive a lost claim here. *)
EXTENDS Naturals

CONSTANTS SingleOwner, Recheck, ClaimOnce, RunWorker
VARIABLES eligible, pending, online, applied, muted, member, attempts, stale
vars == <<eligible, pending, online, applied, muted, member, attempts, stale>>

Init ==
  /\ eligible \in BOOLEAN
  /\ pending = eligible
  /\ online = FALSE /\ applied = FALSE /\ muted = FALSE
  /\ member = "original" /\ attempts = 0 /\ stale = FALSE

Allowed == ~muted /\ member = "original" /\ ~online

Connect ==
  /\ ~online /\ online' = TRUE
  /\ UNCHANGED <<eligible, pending, applied, muted, member, attempts, stale>>

Receive ==
  /\ online /\ ~applied /\ member = "original"
  /\ applied' = TRUE
  /\ attempts' = IF eligible /\ ~SingleOwner /\ ~muted THEN attempts + 1 ELSE attempts
  /\ UNCHANGED <<eligible, pending, online, muted, member, stale>>

Mute ==
  /\ ~muted /\ muted' = TRUE
  /\ UNCHANGED <<eligible, pending, online, applied, member, attempts, stale>>

ChangeMembership ==
  /\ member # "rejoined"
  /\ member' = IF member = "original" THEN "removed" ELSE "rejoined"
  /\ UNCHANGED <<eligible, pending, online, applied, muted, attempts, stale>>

(* A second worker or a replay of the same append sees the same claim.
   A rejoined member's current interval no longer includes this entry. *)
Dispatch ==
  /\ RunWorker /\ pending
  /\ LET send == ~Recheck \/ Allowed IN
       /\ pending' = (~ClaimOnce /\ send)
       /\ attempts' = IF send THEN attempts + 1 ELSE attempts
       /\ stale' = (stale \/ (send /\ ~Allowed))
  /\ UNCHANGED <<eligible, online, applied, muted, member>>

Next == Connect \/ Receive \/ Mute \/ ChangeMembership \/ Dispatch
Spec == Init /\ [][Next]_vars
Fair == Spec /\ WF_vars(Dispatch)
AtMostOne == attempts <= 1
NoStaleDispatch == ~stale
NoUnwantedAlert == ~eligible => attempts = 0
(* With a running worker, an eligible device that stays offline and
   authorized and unmuted must get a dispatch opportunity. *)
Progress == (eligible /\ pending /\ Allowed) ~> (attempts = 1 \/ ~Allowed)
=============================================================================
