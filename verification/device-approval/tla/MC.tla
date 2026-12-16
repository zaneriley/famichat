---------------------------------- MODULE MC ----------------------------------
(* The Victim holds a1 (trusted) and a2 (new). b1 is another person's      *)
(* device that watches. e1 is the attacker's device.                       *)
EXTENDS DeviceApproval
CONSTANTS a1, a2, b1, e1
MCReal == {a1, a2, b1}
MCEvil == {e1}
MCHeld == {a1, a2}
MCStart == {a1}
MCClients == {a1, b1}

\* Negative control. Both a2 and e1 can authenticate a request with the
\* same passkey. The relay may show just one, even when both are pending.
\* The person taps Approve believing the sole request is a2. The real a1
\* signs the displayed key, so checking a1's fingerprint cannot help here.
PasskeyOnly ==
  \E shown \in {a2, e1} : ApproveFrom(a1, shown, {a2, e1})

PasskeySpec == Init /\ [][Next \/ PasskeyOnly]_vars
===============================================================================
