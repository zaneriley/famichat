--------------------------- MODULE DeviceApproval ---------------------------
(***************************************************************************)
(* DEV-07: a new device reads family messages only after one of the       *)
(* person's own trusted devices approves it (Z, 2026-12-05). An optional  *)
(* admin recovery path is in the model, for a person who lost every       *)
(* device.                                                                 *)
(*                                                                         *)
(* One person, the Victim, is under attack. The other honest devices are  *)
(* clients that watch the Victim's devices too. Threat actors, all at    *)
(* the same time:                                                          *)
(*   - the server operator: writes the Victim's roster as it likes, and   *)
(*     delivers each notice to whom it likes, when it likes, or never;    *)
(*   - the family admin, or a stolen admin account: starts a recovery of *)
(*     the Victim with any device;                                         *)
(*   - an attacker device: signs an approval of anything.                 *)
(* The Victim approves only a device they hold: the approval takes the    *)
(* new device's key from a QR code on that device, never from the server. *)
(* An approval is a signature: only its device can make it.               *)
(*                                                                         *)
(* Each honest device c in Clients has its own view trusted[c]: the       *)
(* devices it trusts for the Victim. A client adds a device to the MLS    *)
(* group only if it trusts it, so the view is the Victim's leaves as that *)
(* client sees them.                                                       *)
(*                                                                         *)
(* The constants turn the design rules on. A bug config turns one off,   *)
(* and the check must then fail:                                           *)
(*   RosterOnly     BUG: a client trusts each roster device (as today).    *)
(*   ApproverByView the approver must be in the client's own view, not   *)
(*                  only in the roster.                                    *)
(*   Recovery       the admin recovery path exists.                        *)
(*   NeedNotice     a client takes a recovery only after it saw its       *)
(*                  notice itself.                                         *)
(*   Veto           a live device of the Victim can stop a recovery for   *)
(*                  a device that is not theirs.                           *)
(*   OwnRefuses     a device of the Victim never takes a recovery of the  *)
(*                  Victim.                                                *)
(*   Wait           ticks between the notice and the recovery.            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Real, Clients, Evil, Held, Start,
          RosterOnly, ApproverByView, Recovery, NeedNotice, Veto, OwnRefuses,
          Wait, MaxTime

ASSUME Held \subseteq Real /\ Start \subseteq Held /\ Clients \subseteq Real

Dev == Real \cup Evil

VARIABLES
  now,       \* honest clock
  live,      \* real devices that are not lost
  roster,    \* the devices the server says the Victim has
  approvals, \* signed approvals <<approver, new device>>
  trusted,   \* trusted[c]: the devices client c trusts for the Victim
  records,   \* recovery notices [dev, at]
  seen,      \* <<client, record, at once>>: the client saw the notice;
             \* "at once" is TRUE when it came at the time it was posted
  vetoed,    \* records the Victim stopped
  taken      \* <<client, record>>: the client took the recovery

vars == <<now, live, roster, approvals, trusted, records, seen, vetoed, taken>>

Record == [dev : Dev, at : 0..MaxTime]

TypeOK ==
  /\ now \in 0..MaxTime
  /\ live \subseteq Real
  /\ roster \subseteq Dev
  /\ approvals \subseteq Dev \X Dev
  /\ trusted \in [Clients -> SUBSET Dev]
  /\ records \subseteq Record
  /\ seen \subseteq Real \X Record \X BOOLEAN
  /\ vetoed \subseteq records
  /\ taken \subseteq Real \X Record

Init ==
  /\ now = 0
  /\ live = Real
  /\ roster = Start
  /\ approvals = {}
  /\ trusted = [c \in Clients |-> Start]
  /\ records = {}
  /\ seen = {}
  /\ vetoed = {}
  /\ taken = {}

Saw(c, r) == \E b \in BOOLEAN : <<c, r, b>> \in seen

\* The server adds a device to the roster. (Removing one only takes trust
\* away: a denial of service, not a hidden device. It is not modelled.)
AddToRoster(d) ==
  /\ d \notin roster
  /\ roster' = roster \cup {d}
  /\ UNCHANGED <<now, live, approvals, trusted, records, seen, vetoed, taken>>

\* A trusted signer explicitly approves a target identified by the ceremony.
ApproveFrom(a, d, candidates) ==
  /\ a \in live \cap Held \cap Clients
  /\ a \in trusted[a]
  /\ d \in candidates \ {a}
  /\ approvals' = approvals \cup {<<a, d>>}
  /\ UNCHANGED <<now, live, roster, trusted, records, seen, vetoed, taken>>

\* Private scan of a device in the person's possession.
Approve(a, d) == ApproveFrom(a, d, Held)

\* An attacker device signs an approval. (Of itself: that is all the
\* attack needs, and it keeps the model small.)
EvilApprove(e, d) ==
  /\ approvals' = approvals \cup {<<e, d>>}
  /\ UNCHANGED <<now, live, roster, trusted, records, seen, vetoed, taken>>

Approved(c, d) ==
  \E a \in Dev :
    /\ <<a, d>> \in approvals
    /\ IF ApproverByView THEN a \in trusted[c] ELSE a \in roster

\* A client trusts a new device of the Victim.
Accept(c, d) ==
  /\ c \in live
  /\ d \in roster \ trusted[c]
  /\ RosterOnly \/ Approved(c, d)
  /\ trusted' = [trusted EXCEPT ![c] = @ \cup {d}]
  /\ UNCHANGED <<now, live, roster, approvals, records, seen, vetoed, taken>>

\* A device of the Victim is lost.
Lose(d) ==
  /\ d \in live
  /\ live' = live \ {d}
  /\ UNCHANGED <<now, roster, approvals, trusted, records, seen, vetoed, taken>>

\* The admin, maybe hostile, starts a recovery of the Victim with device d.
StartRecovery(d) ==
  /\ Recovery
  /\ d \notin Start
  /\ records = {}   \* one recovery is enough to show each attack
  /\ records' = records \cup {[dev |-> d, at |-> now]}
  /\ UNCHANGED <<now, live, roster, approvals, trusted, seen, vetoed, taken>>

\* The server gives a notice to a client.
Deliver(r, c) ==
  /\ ~Saw(c, r)
  /\ seen' = seen \cup {<<c, r, now = r.at>>}
  /\ UNCHANGED <<now, live, roster, approvals, trusted, records, vetoed, taken>>

\* A live device of the Victim stops a recovery that is not theirs. The
\* veto is signed by that device and travels with the notice: the server
\* can drop both, not one.
VetoBy(v, r) ==
  /\ Veto
  /\ v \in live \cap Held
  /\ Saw(v, r)
  /\ r.dev \notin Held
  /\ vetoed' = vetoed \cup {r}
  /\ UNCHANGED <<now, live, roster, approvals, trusted, records, seen, taken>>

\* A device of the Victim never takes a recovery of the Victim: it is the
\* proof that the Victim still has a device, so it vetoes instead.
AcceptRecovery(c, r) ==
  /\ c \in live
  /\ OwnRefuses => c \notin Held
  /\ r \in records \ vetoed
  /\ r.dev \notin trusted[c]
  /\ now >= r.at + Wait
  /\ NeedNotice => Saw(c, r)
  /\ trusted' = [trusted EXCEPT ![c] = @ \cup {r.dev}]
  /\ taken' = taken \cup {<<c, r>>}
  /\ UNCHANGED <<now, live, roster, approvals, records, seen, vetoed>>

\* Time goes on. A Victim who saw a notice for a device that is not theirs
\* acts on it before the next tick. This is an assumption about people; it
\* is here so that the check shows what the waiting period gives.
Tick ==
  /\ now < MaxTime
  /\ Veto => \A r \in records, v \in live \cap Held :
               (Saw(v, r) /\ r.dev \notin Held) => r \in vetoed
  /\ now' = now + 1
  /\ UNCHANGED <<live, roster, approvals, trusted, records, seen, vetoed, taken>>

Next ==
  \/ Tick
  \/ \E d \in Dev : AddToRoster(d) \/ StartRecovery(d)
  \/ \E a \in Real, d \in Real : Approve(a, d)
  \/ \E e \in Evil, d \in Evil : EvilApprove(e, d)
  \/ \E c \in Clients, d \in Dev : Accept(c, d)
  \/ \E d \in Held : Lose(d)
  \/ \E r \in records, c \in Real : Deliver(r, c) \/ VetoBy(c, r)
  \/ \E r \in records, c \in Clients : AcceptRecovery(c, r)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties.                                                             *)

\* P1 No hidden device: a client trusts a device that is not the Victim's
\* only after it took a recovery whose notice it saw. (A device that came
\* in by recovery can approve more devices; the notice is what shows the
\* family that the Victim's devices changed hands.)
NoHiddenDevice ==
  \A c \in Clients :
    trusted[c] \ Held # {} =>
      \E t \in taken : t[1] = c /\ Saw(c, t[2])

\* P2 The Victim can stop it: no client takes a recovery for a device that
\* is not the Victim's when the notice reached a live device of the Victim
\* at the moment it was posted.
VictimCanStop ==
  \A t \in taken :
    t[2].dev \notin Held =>
      ~\E v \in live \cap Held : <<v, t[2], TRUE>> \in seen

\* P3 The Victim's own devices trust only the Victim's devices: no
\* recovery and no approval makes them trust a device they did not hold.
OwnViewClean ==
  \A c \in Clients \cap Held : trusted[c] \subseteq Held
=============================================================================
