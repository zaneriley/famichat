----------------------------- MODULE ReceiveSave -----------------------------
(* Refine ReliableSend.RecvPush for one receiver of a fixed Phoenix log.
   The wire can redeliver any row. Rust View::reads_row consumes only the
   next position, so duplicate rows are stuttering steps here. Visible
   positions yield Show, the rest only advance the cursor (e.g. commits).

   In the split case core_client.step saves the new core before on.show
   in encrypted_chat writes the text. A restart loses any in-memory Show.
   The atomic case is a reference contract: commit both changes together
   or neither. This model does not check the browser implementation. *)
EXTENDS Naturals
CONSTANTS Rows, Atomic
VARIABLES visible, cursor, texts, pending, restarts
vars == <<visible, cursor, texts, pending, restarts>>

Init ==
  /\ visible \in SUBSET (1..Rows)
  /\ cursor = 0
  /\ texts = {}
  /\ pending = 0
  /\ restarts = 0

Read ==
  /\ pending = 0 /\ cursor < Rows
  /\ LET row == cursor + 1 IN
       /\ pending' = IF row \in visible THEN row ELSE 0
       /\ cursor' = IF Atomic /\ row \in visible THEN cursor ELSE row
  /\ UNCHANGED <<visible, texts, restarts>>

SaveText ==
  /\ pending # 0
  /\ texts' = texts \cup {pending}
  /\ cursor' = pending
  /\ pending' = 0
  /\ UNCHANGED <<visible, restarts>>

Restart ==
  /\ restarts < 2
  /\ restarts' = restarts + 1
  /\ pending' = 0
  /\ UNCHANGED <<visible, cursor, texts>>

Spec == Init /\ [][Read \/ SaveText \/ Restart]_vars
             /\ WF_vars(Read) /\ WF_vars(SaveText)

\* At rest a restart must never leave a hole behind the saved cursor.
NoSkippedText == pending = 0 => texts = (visible \cap (1..cursor))
\* A receiver cannot satisfy safety just by never moving its cursor.
CaughtUp == <>(cursor = Rows /\ texts = visible)
=============================================================================
