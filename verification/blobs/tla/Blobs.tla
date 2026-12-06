------------------------------- MODULE Blobs --------------------------------
(***************************************************************************)
(* ATT-01, ATT-02, ATT-04, RET-03: the life of a blob on the server.       *)
(*                                                                         *)
(* A blob is the encrypted bytes of one attachment. A device makes it,     *)
(* uploads its segments, then sends a log entry that names it: the server  *)
(* ties the blob to that entry. From then on the blob lives exactly as     *)
(* long as the entry. Unsend, close and the 30-day cap erase the entry;    *)
(* the database erases its blob in the same transaction. A blob that no    *)
(* entry names is swept after 24 hours. One reader R, who can be removed   *)
(* and added again, downloads blobs.                                       *)
(*                                                                         *)
(* Each constant below turns one design rule on. A bug config turns one   *)
(* off, and the check must then fail:                                      *)
(*   TieOwn       a tie needs a complete, untied blob of the sending       *)
(*                device;                                                  *)
(*   EraseBlob    erasing an entry erases its blob (database trigger);     *)
(*   SweepLoose   the sweep takes only blobs that no entry names;          *)
(*   ReadTied     a download needs a tie to a live entry;                  *)
(*   ReadJoin     ... and a reader who is a member, joined at or before    *)
(*                the entry (MEM-06);                                      *)
(*   Limit        a new blob is refused when the family is at its limit.   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Blob, Device, MaxSeq, Loose, MaxBlobs,
          TieOwn, EraseBlob, SweepLoose, ReadTied, ReadJoin, Limit

VARIABLES
  state,   \* state[b]: "none", "up" (segments coming), "done", "tied", "gone"
  owner,   \* owner[b]: the device that made b
  entry,   \* entry[b]: the seq of the entry that names b, 0 for none
  age,     \* age[b]: hours since b was made, up to Loose
  log,     \* log[s]: [live |-> entry s still has its bytes, sender |-> device]
  member,  \* R is a member now
  joined,  \* the seq at which R last joined
  badRead  \* R downloaded a blob that R may not read (ghost)

vars == <<state, owner, entry, age, log, member, joined, badRead>>

Kept == {b \in Blob : state[b] \notin {"none", "gone"}}

Init ==
  /\ state = [b \in Blob |-> "none"]
  /\ owner = [b \in Blob |-> CHOOSE d \in Device : TRUE]
  /\ entry = [b \in Blob |-> 0]
  /\ age = [b \in Blob |-> 0]
  /\ log = <<>>
  /\ member = TRUE
  /\ joined = 1
  /\ badRead = FALSE

Create(b, d) ==
  /\ state[b] = "none"
  /\ Limit => Cardinality(Kept) < MaxBlobs
  /\ state' = [state EXCEPT ![b] = "up"]
  /\ owner' = [owner EXCEPT ![b] = d]
  /\ UNCHANGED <<entry, age, log, member, joined, badRead>>

Finish(b) ==
  /\ state[b] = "up"
  /\ state' = [state EXCEPT ![b] = "done"]
  /\ UNCHANGED <<owner, entry, age, log, member, joined, badRead>>

\* What a send may tie: with TieOwn, complete untied blobs of the sender;
\* without it, any blob that is still kept.
Tieable(d) ==
  IF TieOwn THEN {b \in Blob : state[b] = "done" /\ owner[b] = d}
  ELSE Kept

\* Device d appends one entry that names the blobs in t (maybe none).
Send(d, t) ==
  /\ Len(log) < MaxSeq
  /\ t \subseteq Tieable(d)
  \* One attachment: its file and its display copy.
  /\ Cardinality(t) <= 2
  /\ LET s == Len(log) + 1 IN
     /\ log' = Append(log, [live |-> TRUE, sender |-> d])
     /\ state' = [b \in Blob |-> IF b \in t THEN "tied" ELSE state[b]]
     /\ entry' = [b \in Blob |-> IF b \in t THEN s ELSE entry[b]]
  /\ UNCHANGED <<owner, age, member, joined, badRead>>

\* Unsend, the cap, or a close (which erases each entry the same way).
Erase(s) ==
  /\ log[s].live
  /\ log' = [log EXCEPT ![s].live = FALSE]
  /\ state' = [b \in Blob |->
                 IF EraseBlob /\ state[b] = "tied" /\ entry[b] = s
                 THEN "gone" ELSE state[b]]
  /\ UNCHANGED <<owner, entry, age, member, joined, badRead>>

Tick ==
  /\ \E b \in Kept : age[b] < Loose
  /\ age' = [b \in Blob |-> IF b \in Kept /\ age[b] < Loose THEN age[b] + 1 ELSE age[b]]
  /\ UNCHANGED <<state, owner, entry, log, member, joined, badRead>>

Sweep(b) ==
  /\ b \in Kept
  /\ age[b] = Loose
  /\ SweepLoose => state[b] \in {"up", "done"}
  /\ state' = [state EXCEPT ![b] = "gone"]
  /\ UNCHANGED <<owner, entry, age, log, member, joined, badRead>>

Remove ==
  /\ member
  /\ member' = FALSE
  /\ UNCHANGED <<state, owner, entry, age, log, joined, badRead>>

Add ==
  /\ ~member
  /\ member' = TRUE
  /\ joined' = Len(log) + 1
  /\ UNCHANGED <<state, owner, entry, age, log, badRead>>

\* The rule as it should be: R may read b when b is tied to a live entry
\* that R may read.
MayRead(b) ==
  /\ state[b] = "tied"
  /\ log[entry[b]].live
  /\ member
  /\ joined <= entry[b]

\* The rule as the server checks it, with the design rules on or off.
Served(b) ==
  /\ b \in Kept
  /\ ReadTied => (state[b] = "tied" /\ log[entry[b]].live)
  /\ member
  /\ ReadJoin => (state[b] = "tied" => joined <= entry[b])

Read(b) ==
  /\ Served(b)
  /\ badRead' = (badRead \/ ~MayRead(b))
  /\ UNCHANGED <<state, owner, entry, age, log, member, joined>>

Next ==
  \/ \E b \in Blob, d \in Device : Create(b, d)
  \/ \E b \in Blob : Finish(b) \/ Sweep(b) \/ Read(b)
  \/ \E d \in Device, t \in SUBSET Blob : Send(d, t)
  \/ \E s \in 1..Len(log) : Erase(s)
  \/ Tick \/ Remove \/ Add

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ state \in [Blob -> {"none", "up", "done", "tied", "gone"}]
  /\ owner \in [Blob -> Device]
  /\ entry \in [Blob -> 0..MaxSeq]
  /\ age \in [Blob -> 0..Loose]
  /\ member \in BOOLEAN /\ badRead \in BOOLEAN
  /\ joined \in 1..(MaxSeq + 1)

\* RET-03: no blob outlives its log entry.
NoBlobOutlivesEntry ==
  \A b \in Blob : state[b] = "tied" => log[entry[b]].live

\* A blob that a live entry names is never erased (the sweep leaves it).
TiedBlobLivesWithEntry ==
  \A b \in Blob : (entry[b] # 0 /\ log[entry[b]].live) => state[b] = "tied"

\* A blob is named only by an entry of the device that made it.
OwnBlob ==
  \A b \in Blob : entry[b] # 0 => log[entry[b]].sender = owner[b]

\* ATT-02: no download that the reader may not make.
NoBadRead == ~badRead

\* ATT-04: the family limit holds.
LimitHolds == Cardinality(Kept) <= MaxBlobs
=============================================================================
