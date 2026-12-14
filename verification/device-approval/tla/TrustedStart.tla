--------------------------- MODULE TrustedStart -----------------------------
(* DEV-07 experiment. The trusted device opens a fresh attempt before it
   sees any request. Two different keys can answer the same challenge with
   valid passkey proofs. The delivery service chooses which answers arrive.

   intended is the person's choice, known to the model checker. Evidence
   of that choice is a separate INPUT to the trusted device. This model
   tests what follows if that evidence is available and authentic. It
   does not implement an evidence channel or assume a browser has one.

   The signature is the point of no return. Closing after issuance can
   suppress a local completion but cannot retract the signature. *)
EXTENDS Naturals
CONSTANT Fault
Keys == {"left", "right"}
Empty == "none"

VARIABLES intended, attempt, phase, shown, evidence, frozen, issued, online
vars == <<intended, attempt, phase, shown, evidence, frozen, issued, online>>

Init ==
  /\ intended \in Keys
  /\ attempt = 0 /\ phase = "idle"
  /\ shown = Empty /\ evidence = Empty /\ frozen = Empty
  /\ issued = {} /\ online = TRUE

Start ==
  /\ phase \in {"idle", "closed"} /\ attempt < 2
  /\ attempt' = attempt + 1 /\ phase' = "waiting"
  /\ shown' = Empty /\ evidence' = Empty /\ frozen' = Empty
  /\ UNCHANGED <<intended, issued, online>>

\* Responses to this attempt may be suppressed, duplicated, or reordered
\* even after review starts. Either browser may be the only one shown.
Present(k) ==
  /\ phase \in {"waiting", "review"} /\ online
  /\ shown' = k
  /\ UNCHANGED <<intended, attempt, phase, evidence, frozen, issued, online>>

IndependentEvidence ==
  /\ phase = "waiting" /\ evidence = Empty
  /\ evidence' = intended
  /\ UNCHANGED <<intended, attempt, phase, shown, frozen, issued, online>>

Review ==
  /\ phase = "waiting" /\ shown # Empty
  /\ shown = evidence \/ Fault = "startOnly"
  /\ frozen' = shown /\ phase' = "review"
  /\ UNCHANGED <<intended, attempt, shown, evidence, issued, online>>

\* This is the person's explicit local action, separate from initiation.
Approve ==
  /\ \/ phase = "review"
     \/ Fault = "lateClick" /\ phase = "closed" /\ frozen # Empty
  /\ LET target == IF Fault = "latest" THEN shown ELSE frozen
     IN issued' = issued \cup {<<attempt, target, phase>>}
  /\ phase' = "signed"
  /\ UNCHANGED <<intended, attempt, shown, evidence, frozen, online>>

\* Reject, cancel or expire before accepting. A late decision has no effect.
Close ==
  /\ phase \in {"waiting", "review", "signed"}
  /\ phase' = "closed"
  /\ UNCHANGED <<intended, attempt, shown, evidence, frozen, issued, online>>

\* A retry can have the same device key. Represent a verified fresh reply
\* separately from v1's device signature, which has no attempt identifier.
Finish ==
  /\ online /\ phase \in {"waiting", "review", "signed"}
  /\ \E pair \in issued :
       /\ pair[2] = intended
       /\ pair[1] = attempt \/ Fault = "oldSignature"
  /\ phase' = "joined"
  /\ UNCHANGED <<intended, attempt, shown, evidence, frozen, issued, online>>

DisconnectOrResume ==
  /\ online' = ~online
  /\ UNCHANGED <<intended, attempt, phase, shown, evidence, frozen, issued>>

Next ==
  \/ Start \/ IndependentEvidence \/ Review \/ Approve \/ Close
  \/ \E k \in Keys : Present(k)
  \/ Finish \/ DisconnectOrResume

Spec == Init /\ [][Next]_vars
OnlyReviewed == \A pair \in issued : pair[3] = "review"
OnlyIntended == \A pair \in issued : pair[2] = intended
CurrentApproval == phase = "joined" => <<attempt, intended, "review">> \in issued
\* An absent binding must stop the flow. An honest one must let it advance.
CanProceed ==
  /\ (phase = "idle" => ENABLED Start)
  /\ (phase = "waiting" /\ online => ENABLED Present(intended))
  /\ (phase = "waiting" /\ evidence = Empty => ENABLED IndependentEvidence)
  /\ (phase = "waiting" /\ shown = evidence /\ evidence # Empty => ENABLED Review)
  /\ (phase = "review" => ENABLED Approve)
  /\ (phase = "signed" /\ online => ENABLED Finish)

\* Assume eventual delivery only for progress. Safety above allows silence.
FairSpec == Spec /\ WF_vars(Finish)
Resumes == (<>[]online) => (phase = "signed" ~> phase \in {"closed", "joined"})
=============================================================================
