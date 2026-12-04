------------------------------ MODULE Removal ------------------------------
(***************************************************************************)
(* MEM-07: a removed person can no longer listen. After the removal       *)
(* commits, no row with a later seq reaches them on a live channel.       *)
(*                                                                         *)
(* One person P and one conversation. Others send rows; an admin removes  *)
(* and adds P again. Each change is one committed step: the database      *)
(* gives seqs under the conversation lock, so commit order is seq order.  *)
(* After a row commits, its broadcast goes to P's channel process, and    *)
(* broadcasts arrive in any order. Before it pushes a row, the channel     *)
(* asks the database (committed state, at that moment). A removal also    *)
(* sends a notice that closes P's channel.                                 *)
(*                                                                         *)
(* The three constants turn the design rules on. A bug config turns one   *)
(* off, and the check must then fail:                                      *)
(*   CheckMember  the push asks whether P is a member now;                 *)
(*   CheckJoin    ... and whether P's join is at or before the row's seq;  *)
(*   Notice       a removal closes P's channel even with no new row.       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxRows, CheckMember, CheckJoin, Notice

VARIABLES
  log,     \* log[s] is TRUE when P may read row s (MEM-06): P is a member
           \* whose join is at or before s.
  member,  \* P has a member row (committed).
  joined,  \* the seq of P's latest join
  open,    \* P's channel process is joined
  inbox,   \* broadcasts on the way to P's channel process: a set of seqs
  notice,  \* a removal notice on the way to P's channel process
  pushed   \* the seqs pushed to P

vars == <<log, member, joined, open, inbox, notice, pushed>>

Init ==
  /\ log = <<TRUE>>        \* seq 1: P joined
  /\ member = TRUE
  /\ joined = 1
  /\ open = FALSE
  /\ inbox = {}
  /\ notice = FALSE
  /\ pushed = {}

Next1 == Len(log) + 1

\* Commit a row. A message row is broadcast; its broadcast reaches P's
\* channel only while it is open (a later channel process subscribes
\* fresh). A system row is not broadcast: clients read it from the log.
Commit(visible, broadcast) ==
  /\ log' = Append(log, visible)
  /\ inbox' = IF open /\ broadcast THEN inbox \cup {Next1} ELSE inbox

Send ==
  /\ Len(log) < MaxRows
  /\ Commit(member, TRUE)
  /\ UNCHANGED <<member, joined, open, notice, pushed>>

Remove ==
  /\ Len(log) < MaxRows
  /\ member
  /\ member' = FALSE
  /\ Commit(FALSE, FALSE)             \* the "removed" row
  /\ notice' = IF Notice THEN open ELSE notice
  /\ UNCHANGED <<joined, open, pushed>>

Add ==
  /\ Len(log) < MaxRows
  /\ ~member
  /\ member' = TRUE
  /\ joined' = Next1
  /\ Commit(TRUE, FALSE)              \* the "added" row
  /\ UNCHANGED <<open, notice, pushed>>

\* Joining the channel asks the database (Membership.fetch).
Join ==
  /\ ~open
  /\ member
  /\ open' = TRUE
  /\ UNCHANGED <<log, member, joined, inbox, notice, pushed>>

Close ==
  /\ open' = FALSE
  /\ inbox' = {}
  /\ notice' = FALSE

\* handle_out: one broadcast, in any order.
Deliver(s) ==
  /\ open
  /\ s \in inbox
  /\ LET ok == (CheckMember => member) /\ (CheckJoin => joined <= s)
     IN IF ok
        THEN /\ pushed' = pushed \cup {s}
             /\ inbox' = inbox \ {s}
             /\ UNCHANGED <<open, notice>>
        ELSE /\ Close
             /\ UNCHANGED pushed
  /\ UNCHANGED <<log, member, joined>>

NoticeArrives ==
  /\ notice
  /\ Close
  /\ UNCHANGED <<log, member, joined, pushed>>

Next ==
  \/ Send \/ Remove \/ Add \/ Join \/ NoticeArrives
  \/ \E s \in inbox : Deliver(s)

Spec == Init /\ [][Next]_vars

\* Delivery is fair; people's actions are not.
Fair == Spec /\ WF_vars(NoticeArrives) /\ \A s \in 1..MaxRows : WF_vars(Deliver(s))

TypeOK ==
  /\ log \in Seq(BOOLEAN)
  /\ member \in BOOLEAN /\ open \in BOOLEAN /\ notice \in BOOLEAN
  /\ joined \in 1..MaxRows
  /\ inbox \subseteq 1..MaxRows /\ pushed \subseteq 1..MaxRows

\* MEM-07 (and MEM-06 on the live path): every row pushed to P is a row P
\* may read.
NoLeak == \A s \in pushed : log[s]

\* A removed person's channel closes, also when no row comes after.
RemovedIsClosed == [](~member /\ open => <>(~open \/ member))
=============================================================================
