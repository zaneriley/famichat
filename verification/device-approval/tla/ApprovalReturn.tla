--------------------------- MODULE ApprovalReturn ---------------------------
(* DEV-07 proposal. A fresh browser needs to authenticate the parent BEFORE
   the trusted set assumed by DeviceApproval.Init exists. Model only that
   first pin. Two requests can overlap. A third retries the first with the
   same account and device keys but a fresh private request.

   A private scan conveys the intended request and a fresh secret only to
   the existing browser. An authenticated reply covers the entire signed
   approval and attempt. Cryptography, the physical channel, trusted
   clients and correct gesture targeting are assumptions. No server clock,
   ordering, delivery guarantee or server assertion of identity is used. *)
EXTENDS Naturals

CONSTANT Fault
Attempts == {1, 2, 3}
Device(i) == IF i = 3 THEN 1 ELSE i
VARIABLES open, reviewed, approved, declined, online, accepted
vars == <<open, reviewed, approved, declined, online, accepted>>

Init ==
    /\ open = {1, 2}
    /\ reviewed = {} /\ approved = {} /\ declined = {}
    /\ online = TRUE
    /\ accepted = {}

\* A scan enables review. The existing browser may decide after the new
\* browser has already closed the attempt. The relay can retain every reply.
Scan(i) ==
    /\ i \in open \ reviewed
    /\ reviewed' = reviewed \cup {i}
    /\ UNCHANGED <<open, approved, declined, online, accepted>>

Decide(i, yes) ==
    /\ i \in reviewed \ (approved \cup declined)
    /\ approved' = IF yes THEN approved \cup {i} ELSE approved
    /\ declined' = IF yes THEN declined ELSE declined \cup {i}
    /\ UNCHANGED <<open, reviewed, online, accepted>>

\* Expire or cancel locally, optionally retry using a new attempt.
Close(i) ==
    /\ i \in open
    /\ open' = (open \ {i}) \cup (IF i = 1 THEN {3} ELSE {})
    /\ UNCHANGED <<reviewed, approved, declined, online, accepted>>

SuspendOrResume ==
    /\ online' = ~online
    /\ UNCHANGED <<open, reviewed, approved, declined, accepted>>

(* Each candidate has a valid signature for its OWN signer, account and
   destination. A relay can offer its own signer, replay any issued reply,
   deliver another account's approval, or simply stay silent. Only a
   privately authorized response can authenticate this attempt. The proof
   is the attempt whose private secret authenticates the complete reply,
   or zero when no secret matches. It is never a field chosen by the relay. *)
Candidates ==
    { [attempt |-> i, signer |-> "parent", account |-> "mine", proof |-> i] :
       i \in (IF Fault = "scanSigns" THEN reviewed ELSE approved) }
    \cup { [attempt |-> i, signer |-> "relay", account |-> "mine",
            proof |-> IF Fault = "exposed" THEN i ELSE 0] : i \in Attempts }
    \cup { [attempt |-> i, signer |-> "parent", account |-> "other", proof |-> 0] : i \in Attempts }

Receive(i, r) ==
    /\ online
    /\ i \in open \/ Fault = "ignoreClose"
    /\ r.account = "mine" /\ Device(r.attempt) = Device(i)
    /\ \/ r.proof = i
       \/ Fault = "signatureOnly"
       \/ Fault = "reuse" /\ r.proof = 1 /\ i = 3
    /\ accepted' = accepted \cup {<<i, r, i \in open>>}
    /\ open' = open \ {i}
    /\ UNCHANGED <<reviewed, approved, declined, online>>

Next ==
    \/ SuspendOrResume
    \/ \E i \in Attempts :
        \/ Scan(i) \/ Close(i)
        \/ \E yes \in BOOLEAN : Decide(i, yes)
        \/ \E r \in Candidates : Receive(i, r)

Spec == Init /\ [][Next]_vars

Authorized ==
    \A a \in accepted :
        /\ a[1] \in approved \ declined
        /\ a[2].signer = "parent" /\ a[2].account = "mine"
        /\ a[2].attempt = a[1]

StillPending == \A a \in accepted : a[3]

\* Exclude a vacuous implementation that can never finish. Progress always
\* depends on a valid reply actually arriving while the attempt is live.
CanFinish ==
    \A i \in open \cap approved :
        online => \E r \in Candidates : ENABLED Receive(i, r)
=============================================================================
