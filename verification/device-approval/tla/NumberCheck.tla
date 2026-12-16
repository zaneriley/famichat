---------------------------- MODULE NumberCheck ----------------------------
(* DEV-07 design experiment. One app visible at a time, two attempts.
   The person intends to link N to T. Each app knows only its own key.
   The service can present different peers to each, delay a response,
   or supply a valid response from X, whose signature proves only X.

   Model a correctly bound comparison as equality of ordered transcripts.
   Assume honest local screens, fresh commitments, ideal signatures, no
   collisions and accurate comparisons except in the named control. This
   says nothing about the number of digits or how well people remember them. *)
EXTENDS Naturals
CONSTANT Mode
N == "new"
T == "trusted"
X == "otherSigner"
Y == "otherRequest"
None == <<>>
Pair(i, child, parent) == <<i, child, parent>>
Intended(i) == Pair(i, N, T)

VARIABLES attempt, phase, joining, trusted, issued, accepted
vars == <<attempt, phase, joining, trusted, issued, accepted>>

Init ==
  /\ phase = "idle" /\ attempt = 0
  /\ joining = None /\ trusted = None
  /\ issued = {} /\ accepted = None

\* Both answers can correspond to valid account sign-in. Only the
\* hypothetical pinned variant already knows the intended signer.
Start(parent) ==
  /\ phase \in {"idle", "closed"} /\ attempt < 2
  /\ Mode # "pinned" \/ parent = T
  /\ attempt' = attempt + 1
  /\ joining' = Pair(attempt', N, parent)
  /\ phase' = "new" /\ trusted' = None
  /\ UNCHANGED <<issued, accepted>>

\* A competing request can be the only one shown. Freeze the transcript
\* at review. Switching away can also defer a decision without signing.
Review(child) ==
  /\ phase = "new"
  /\ trusted' = Pair(attempt, child, T)
  /\ phase' = "trusted"
  /\ UNCHANGED <<attempt, joining, issued, accepted>>

Approve ==
  /\ phase = "trusted"
  /\ trusted = joining \/ Mode = "wrongMatch"
  /\ issued' = issued \cup {trusted}
  /\ phase' = "signed"
  /\ UNCHANGED <<attempt, joining, trusted, accepted>>

Return ==
  /\ phase \in {"trusted", "signed"}
  /\ phase' = "returned"
  /\ UNCHANGED <<attempt, joining, trusted, issued, accepted>>

\* Cancel, reject or expire as observed locally. A retry may have the
\* same keys. Retained signatures are still available to the relay.
Close ==
  /\ phase \in {"new", "trusted", "signed", "returned", "confirmed"}
  /\ phase' = "closed"
  /\ UNCHANGED <<attempt, joining, trusted, issued, accepted>>

\* Equality is the model's assumption about a successful human
\* comparison. The two apps do not have access to one another's screen.
Confirm ==
  /\ phase = "returned" /\ Mode \notin {"pinned", "oneTap"}
  /\ joining = trusted
  /\ phase' = "confirmed"
  /\ UNCHANGED <<attempt, joining, trusted, issued, accepted>>

\* Skip the joining-side decision only in the pinned design or its
\* negative control. In neither case can receipt itself imply consent.
Skip ==
  /\ phase = "returned" /\ Mode \in {"pinned", "oneTap"}
  /\ phase' = "confirmed"
  /\ UNCHANGED <<attempt, joining, trusted, issued, accepted>>

\* The new app cannot see whether T signed. It can check a signature
\* against the frozen peer and attempt. A response may already be
\* waiting when the person returns to this app.
Accept(reply) ==
  /\ phase = "confirmed" \/ (phase = "closed" /\ Mode = "late")
  /\ reply = joining
     \/ (Mode = "oldReply" /\ reply = Pair(1, N, T))
     \/ (Mode = "changedSigner" /\ reply = Pair(attempt, N, X))
  /\ accepted' = <<reply, phase>>
  /\ phase' = "accepted"
  /\ UNCHANGED <<attempt, joining, trusted, issued>>

Receive ==
  \/ \E reply \in issued \cup {Pair(attempt, N, X)} : Accept(reply)
  \/ (Mode = "unsigned" /\ Accept(joining))

Next ==
  \/ \E parent \in {T, X} : Start(parent)
  \/ \E child \in {N, Y} : Review(child)
  \/ Approve \/ Return \/ Confirm \/ Skip \/ Close \/ Receive
  \/ UNCHANGED vars

Spec == Init /\ [][Next]_vars
OnlyIntendedRequest == \A p \in issued : p[2] = N
OnlyIntendedSigner == accepted # None => accepted[1][3] = T
CurrentAttempt == accepted # None => accepted[1][1] = attempt
StillOpen == accepted # None => accepted[2] = "confirmed"
Authorized == accepted # None => accepted[1] \in issued

\* Rule out a design that simply blocks every link. Check each step
\* from either fresh start through an honest, delivered return.
CanLink ==
  /\ (phase \in {"idle", "closed"} /\ attempt < 2 => ENABLED Start(T))
  /\ (phase = "new" /\ joining = Intended(attempt) => ENABLED Review(N))
  /\ (phase = "trusted" /\ joining = trusted => ENABLED Approve)
  /\ (phase = "signed" => ENABLED Return)
  /\ (phase = "returned" /\ joining = trusted /\ joining \in issued
      => IF Mode = "pinned" THEN ENABLED Skip ELSE ENABLED Confirm)
  /\ (phase = "confirmed" /\ joining \in issued => ENABLED Receive)
=============================================================================
