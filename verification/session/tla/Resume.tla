------------------------------- MODULE Resume -------------------------------
EXTENDS Naturals, FiniteSets
CONSTANT Mode
Tabs == {1,2}
VARIABLES phase, live, ended, current, cookie, loss, device, scope, known
v == <<phase, live, ended, current, cookie, loss, device, scope, known>>

\* One recovery cycle, two stale mounts sharing a cookie. "live" includes
\* the fixed trust deadline. "scope" means same account, device, family
\* and conversation. No real credentials, browser data or message contents.
Init ==
  /\ phase = [i \in Tabs |-> "stale"]
  /\ live = TRUE /\ ended = FALSE
  /\ current = 0 /\ cookie = 0 /\ loss = FALSE
  /\ device \in {"missing","pending","ready"} /\ scope = TRUE /\ known = FALSE

Pending == {i \in Tabs : phase[i] \in {"read","reply"}}
At(i,p) == phase' = [phase EXCEPT ![i] = p]

Begin(i) ==
  /\ phase[i] = "stale"
  /\ (Pending = {} \/ Mode = "parallel")
  /\ At(i, IF ~live \/ Mode = "skip" THEN "signIn"
           ELSE IF device = "missing" /\ Mode # "copy" THEN "link"
           ELSE IF cookie = 1 THEN "verify"
           ELSE IF loss THEN "uncertain" ELSE "read")
  /\ UNCHANGED <<live,ended,current,cookie,loss,device,scope,known>>

\* The authorization and the conditional update are a single server step.
\* A duplicate old refresh after rotation ends the session in this policy.
Rotate(i) ==
  /\ phase[i] = "read"
  /\ LET ok == (live \/ Mode = "staleWrite") /\ current = 0
     IN /\ live' = ok
        /\ current' = IF ok THEN 1 ELSE current
        /\ At(i, IF ok THEN "reply" ELSE "signIn")
  /\ UNCHANGED <<ended,cookie,loss,device,scope,known>>

Response(i) ==
  /\ phase[i] = "reply"
  /\ \/ /\ cookie' = 1 /\ loss' = loss /\ At(i,"verify")
     \/ /\ cookie' = cookie /\ loss' = TRUE /\ At(i,"uncertain")
  /\ UNCHANGED <<live,ended,current,device,scope,known>>

\* Fresh server decision on the resumed request. A cookie alone cannot
\* reopen a session. A permit can still be in flight at the time of logout.
Verify(i) ==
  /\ phase[i] = "verify"
  /\ At(i, IF live /\ cookie = current THEN "permit" ELSE "signIn")
  /\ UNCHANGED <<live,ended,current,cookie,loss,device,scope,known>>

Paint(i) ==
  /\ phase[i] = "permit"
  /\ At(i, IF known /\ Mode # "ignoreEnd" THEN "closed"
           ELSE IF ~scope /\ Mode # "ignoreScope" THEN "closed"
           ELSE IF device # "ready" /\ Mode # "ignoreApproval" THEN "link"
           ELSE "chat")
  /\ UNCHANGED <<live,ended,current,cookie,loss,device,scope,known>>

Hide == phase' = [i \in Tabs |-> IF phase[i] = "chat" THEN "closed" ELSE phase[i]]

\* A separate process may end access. The browser learns this later.
End ==
  /\ ~ended /\ ended' = TRUE /\ live' = FALSE
  /\ UNCHANGED <<phase,current,cookie,loss,device,scope,known>>
Notice ==
  /\ ended /\ ~known /\ known' = TRUE /\ Hide
  /\ UNCHANGED <<live,ended,current,cookie,loss,device,scope>>
Switch ==
  /\ scope /\ scope' = FALSE /\ Hide
  /\ UNCHANGED <<live,ended,current,cookie,loss,device,known>>

Progress == \E i \in Tabs : Begin(i) \/ Rotate(i) \/ Response(i) \/ Verify(i) \/ Paint(i)
Finished == \A i \in Tabs : phase[i] \in {"chat","link","signIn","uncertain","closed"}
Next == Progress \/ End \/ Notice \/ Switch \/ (Finished /\ UNCHANGED v)
Spec == Init /\ [][Next]_v /\ WF_v(Progress)

TerminatedStaysEnded == ended => ~live
NoSpuriousLogout == ~ended => live
PreserveOriginal == device = "missing" => current = 0
SingleRenewal == Cardinality(Pending) <= 1
PrivateUntilAuthorized == (\E i \in Tabs : phase[i] = "chat") => device = "ready" /\ scope /\ ~known
NoUnneededLogin == ~ended /\ ~loss => \A i \in Tabs : phase[i] # "signIn"
Settles == <>Finished
BothOpen == \A i \in Tabs : phase[i] = "chat"
RedirectToLink == ([](device # "ready" /\ scope /\ ~ended /\ ~loss)) => <>(\A i \in Tabs : phase[i] = "link")
Resume == ([](device = "ready" /\ scope /\ ~ended /\ ~loss)) => <>BothOpen

\* Deliberately stronger requirements to test the boundaries of the design.
EvenWithLostReply == ([](device = "ready" /\ scope /\ ~ended)) => <>BothOpen
InstantRemoteErase == ended => \A i \in Tabs : phase[i] # "chat"
=============================================================================
