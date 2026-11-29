----------------------------- MODULE ReliableSend -----------------------------
(* Design-level model of famichat send / ack / retry / offline queue / resync.
   One conversation. Clients both send and receive.

   Maps to code:
     outbox   - the browser outbox, backend/assets/js/outbox.js
     id <<c,i>> - client message id (messages.client_message_id, unique per
                  conversation and sender)
     ServerRecv - MessageChannel.handle_in("new_msg") -> MessageService.send_message_once
     log      - messages rows of one conversation ordered by message_seq
     ack      - {:reply, {:ok, %{message_id, message_seq, client_message_id}}}
     push     - PubSub broadcast -> handle_out("new_msg") to connected clients
     Sync     - HomeLive.sync_incremental_messages: rows with message_seq
                after the cursor, on a rejoin and on a gap
     view     - what the browser shows (HomeLive stream, by message_seq)

   The model checks the DESIGN. It does not read the code. The code is
   checked by the outbox model test, the server tests and the browser
   history check (see ../README.md).

   Network: a SET of in-flight messages. Delivery does not remove a message,
   so every message can be delivered many times and in any order. Loss is
   Lose (any one message) and Disconnect (any subset of that client's
   messages). This is a stronger adversary than one websocket.

   The five switches turn the fixed design into buggy designs.             *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Clients, MaxMsgs, MaxLoss, MaxDrops, MaxCrash,
          UseIdemKey,       \* server dedupes on client message id
          HeadOnly,         \* client sends only the oldest outbox entry
          InsertBeforeAck,  \* server commits the row before it acks
          Retry,            \* client resends until acked
          ViewBySeq         \* client applies pushes by seq (FALSE: by arrival)

VARIABLES nsub, outbox, tried, up, net, log, pending, view, loss, drops, crashes
vars == <<nsub, outbox, tried, up, net, log, pending, view, loss, drops, crashes>>

Ids       == Clients \X (1..MaxMsgs)
Range(s)  == {s[k] : k \in 1..Len(s)}
SendMsg(id)       == [t |-> "send", c |-> id[1], id |-> id]
AckMsg(id)        == [t |-> "ack",  c |-> id[1], id |-> id]
PushMsg(c, s, id) == [t |-> "push", c |-> c, seq |-> s, id |-> id]
IsPrefix(s, t)    == Len(s) <= Len(t) /\ \A k \in 1..Len(s) : s[k] = t[k]
Remove(s, x)      == SelectSeq(s, LAMBDA y : y # x)

Init ==
  /\ nsub = [c \in Clients |-> 0]
  /\ outbox = [c \in Clients |-> <<>>]
  /\ tried = {}
  /\ up = [c \in Clients |-> TRUE]
  /\ net = {}
  /\ log = <<>>
  /\ pending = {}
  /\ view = [c \in Clients |-> <<>>]
  /\ loss = 0 /\ drops = 0 /\ crashes = 0

(* ---------------- client ---------------- *)
\* The user presses send. Works offline: the text goes to the outbox first.
Submit(c) ==
  /\ nsub[c] < MaxMsgs
  /\ nsub' = [nsub EXCEPT ![c] = @ + 1]
  /\ outbox' = [outbox EXCEPT ![c] = Append(@, <<c, nsub[c] + 1>>)]
  /\ UNCHANGED <<tried, up, net, log, pending, view, loss, drops, crashes>>

\* Send or resend. Same id every time.
Send(c) ==
  /\ up[c] /\ outbox[c] # <<>>
  /\ \E k \in (IF HeadOnly THEN {1} ELSE 1..Len(outbox[c])) :
       LET id == outbox[c][k] IN
         /\ Retry \/ id \notin tried
         /\ net' = net \cup {SendMsg(id)}
         /\ tried' = IF Retry THEN tried ELSE tried \cup {id}
  /\ UNCHANGED <<nsub, outbox, up, log, pending, view, loss, drops, crashes>>

RecvAck(c) ==
  /\ up[c]
  /\ \E m \in net :
       /\ m.t = "ack" /\ m.c = c
       /\ outbox' = [outbox EXCEPT ![c] = Remove(@, m.id)]
  /\ UNCHANGED <<nsub, tried, up, net, log, pending, view, loss, drops, crashes>>

RecvPush(c) ==
  /\ up[c]
  /\ \E m \in net :
       /\ m.t = "push" /\ m.c = c
       /\ IF ViewBySeq
            THEN /\ m.seq = Len(view[c]) + 1      \* next in order; else ignore
                 /\ view' = [view EXCEPT ![c] = Append(@, m.id)]
            ELSE /\ m.id \notin Range(view[c])    \* today: seenMessageIds, arrival order
                 /\ view' = [view EXCEPT ![c] = Append(@, m.id)]
  /\ UNCHANGED <<nsub, outbox, tried, up, net, log, pending, loss, drops, crashes>>

\* Ask for everything after my cursor. Done after rejoin and on a gap.
\* Abstraction: request and server read are one step; replies still travel.
Sync(c) ==
  /\ up[c] /\ Len(view[c]) < Len(log)
  /\ net' = net \cup {PushMsg(c, s, log[s]) : s \in (Len(view[c]) + 1)..Len(log)}
  /\ UNCHANGED <<nsub, outbox, tried, up, log, pending, view, loss, drops, crashes>>

(* ---------------- server ---------------- *)
Insert(id) ==   \* append + broadcast to clients that are connected now
  /\ log' = Append(log, id)
  /\ net' = net \cup {AckMsg(id)}
                \cup {PushMsg(c, Len(log) + 1, id) : c \in {d \in Clients : up[d]}}

ServerRecv(id) ==
  /\ SendMsg(id) \in net
  /\ IF InsertBeforeAck
       THEN /\ IF UseIdemKey /\ id \in Range(log)
                 THEN /\ net' = net \cup {AckMsg(id)}   \* seen: ack again, no insert
                      /\ log' = log
                 ELSE Insert(id)
            /\ pending' = pending
       ELSE /\ ~(UseIdemKey /\ id \in Range(log) \cup pending)
            /\ net' = net \cup {AckMsg(id)}             \* BUG: ack first
            /\ pending' = pending \cup {id}
            /\ log' = log
  /\ UNCHANGED <<nsub, outbox, tried, up, view, loss, drops, crashes>>

ServerCommit(id) ==         \* only used when InsertBeforeAck = FALSE
  /\ id \in pending
  /\ pending' = pending \ {id}
  /\ Insert(id)
  /\ UNCHANGED <<nsub, outbox, tried, up, view, loss, drops, crashes>>

ServerCrash ==              \* loses uncommitted work
  /\ crashes < MaxCrash /\ pending # {}
  /\ crashes' = crashes + 1 /\ pending' = {}
  /\ UNCHANGED <<nsub, outbox, tried, up, net, log, view, loss, drops>>

(* ---------------- faults ---------------- *)
Lose ==
  /\ loss < MaxLoss
  /\ \E m \in net : net' = net \ {m}
  /\ loss' = loss + 1
  /\ UNCHANGED <<nsub, outbox, tried, up, log, pending, view, drops, crashes>>

Disconnect(c) ==
  /\ up[c] /\ drops < MaxDrops
  /\ \E lost \in SUBSET {m \in net : m.c = c} : net' = net \ lost
  /\ up' = [up EXCEPT ![c] = FALSE]
  /\ drops' = drops + 1
  /\ UNCHANGED <<nsub, outbox, tried, log, pending, view, loss, crashes>>

Reconnect(c) ==
  /\ ~up[c]
  /\ up' = [up EXCEPT ![c] = TRUE]
  /\ UNCHANGED <<nsub, outbox, tried, net, log, pending, view, loss, drops, crashes>>

Next ==
  \/ \E c \in Clients : Submit(c) \/ Send(c) \/ RecvAck(c) \/ RecvPush(c)
                        \/ Sync(c) \/ Disconnect(c) \/ Reconnect(c)
  \/ \E id \in Ids : ServerRecv(id) \/ ServerCommit(id)
  \/ ServerCrash \/ Lose

\* "The link is eventually up": faults are bounded; every non-fault step is fair.
Fairness ==
  /\ \A c \in Clients : /\ WF_vars(Send(c)) /\ WF_vars(RecvAck(c))
                        /\ WF_vars(RecvPush(c)) /\ WF_vars(Sync(c))
                        /\ WF_vars(Reconnect(c))
  /\ \A id \in Ids : WF_vars(ServerRecv(id)) /\ WF_vars(ServerCommit(id))

Spec == Init /\ [][Next]_vars /\ Fairness

(* ---------------- properties ---------------- *)
Submitted == {<<c, i>> : c \in Clients, i \in 1..MaxMsgs} \cap
             {id \in Ids : id[2] <= nsub[id[1]]}

\* No drop (safety form): a submitted message is always held somewhere durable.
NoLoss == \A id \in Submitted :
            id \in Range(outbox[id[1]]) \/ id \in Range(log) \/ id \in pending

\* No duplicate in the log.
NoDupLog == \A i, j \in 1..Len(log) : i # j => log[i] # log[j]

\* Log order per sender equals submit order.
SenderOrder == \A i, j \in 1..Len(log) :
                 (i < j /\ log[i][1] = log[j][1]) => log[i][2] <= log[j][2]

\* Every view is a prefix of the log (so: right order, no gap, no stranger).
ViewPrefix == \A c \in Clients : IsPrefix(view[c], log)

\* No message shows twice.
NoDupView == \A c \in Clients : \A i, j \in 1..Len(view[c]) :
               i # j => view[c][i] # view[c][j]

\* Liveness: every submitted message reaches the log ...
EventuallyLogged == \A id \in Ids : (id[2] <= nsub[id[1]]) ~> (id \in Range(log))
\* ... the outbox drains (ack arrives) ...
OutboxDrains == \A c \in Clients : []<>(outbox[c] = <<>>)
\* ... and every view catches up with the log.
ViewsConverge == \A c \in Clients : []<>(view[c] = log)

\* Keeps buggy variants finite (a server without a key can insert forever).
Bound == Len(log) <= Cardinality(Ids) + 1
===============================================================================
