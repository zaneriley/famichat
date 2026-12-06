------------------------------- MODULE Blobs --------------------------------
(***************************************************************************)
(* ATT-01, ATT-02, ATT-04, RET-03: the life of a blob on the server.       *)
(*                                                                         *)
(* A blob is the encrypted bytes of one attachment. A device makes it,     *)
(* sends a log entry that names it (the server ties the blob to that       *)
(* entry), and uploads its segments, before or after the tie (video loop   *)
(* V3: the receiver downloads while the sender uploads). From then on the  *)
(* blob lives exactly as long as the entry. Unsend, close and the 30-day   *)
(* cap erase the entry; the database erases its blob in the same           *)
(* transaction. A blob that no entry names, or that is still not complete, *)
(* is swept after 24 hours. One reader R, who can be removed and added     *)
(* again, downloads blobs.                                                 *)
(*                                                                         *)
(* Each constant below turns one design rule on. A bug config turns one   *)
(* off, and the check must then fail:                                      *)
(*   TieOwn       a tie needs an untied blob of the sending device,        *)
(*                complete or not;                                         *)
(*   EraseBlob    erasing an entry erases its blob (database trigger);     *)
(*   SweepLoose   the sweep takes only blobs that no entry names, or that  *)
(*                are tied but were never completed;                       *)
(*   ReadTied     a download needs a tie to a live entry;                  *)
(*   ReadJoin     ... and a reader who is a member, joined at or before    *)
(*                the entry (MEM-06);                                      *)
(*   Limit        a new blob is refused when the family is at its limit;   *)
(*   Follows      (not a rule: the scope) devices send follows. A config  *)
(*                with follows needs a smaller bound to finish in CI;    *)
(*   TieTarget    the blobs of a follow (the display copy or the file that *)
(*                comes after a photo message, ATT-10) tie to the message  *)
(*                that the follow names, not to the follow's own entry;    *)
(*   FollowCheck  ... and only when that message is still live. A follow  *)
(*                of an unsent message is kept (so the sender's outbox    *)
(*                does not stop) but ties nothing: the sweep takes its    *)
(*                blobs.                                                   *)
(*                                                                         *)
(* A message is the entry that a person sees. A follow is a hidden entry  *)
(* that names its message (log[s].follows); a plain entry names 0. Each   *)
(* blob belongs to one message (part[b], a ghost): unsend of the message  *)
(* must take every blob of it, its follows' blobs too.                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Blob, Device, MaxSeq, Loose, MaxBlobs,
          TieOwn, EraseBlob, SweepLoose, ReadTied, ReadJoin, Limit,
          Follows, TieTarget, FollowCheck

VARIABLES
  state,   \* state[b]: "none", "up" (made, not tied), "tied", "gone"
  filled,  \* filled[b]: every segment of b is there
  owner,   \* owner[b]: the device that made b
  entry,   \* entry[b]: the seq of the entry that names b, 0 for none
  age,     \* age[b]: hours since b was made, up to Loose
  log,     \* log[s]: [live |-> entry s still has its bytes, sender |-> device,
           \*          follows |-> the message s follows, 0 for a message]
  part,    \* part[b]: the message b belongs to, 0 for none (ghost)
  member,  \* R is a member now
  joined,  \* the seq at which R last joined
  badRead  \* R downloaded a blob that R may not read (ghost)

vars == <<state, filled, owner, entry, age, log, part, member, joined, badRead>>

Kept == {b \in Blob : state[b] \notin {"none", "gone"}}

Init ==
  /\ state = [b \in Blob |-> "none"]
  /\ filled = [b \in Blob |-> FALSE]
  /\ owner = [b \in Blob |-> CHOOSE d \in Device : TRUE]
  /\ entry = [b \in Blob |-> 0]
  /\ age = [b \in Blob |-> 0]
  /\ log = <<>>
  /\ part = [b \in Blob |-> 0]
  /\ member = TRUE
  /\ joined = 1
  /\ badRead = FALSE

Create(b, d) ==
  /\ state[b] = "none"
  /\ Limit => Cardinality(Kept) < MaxBlobs
  /\ state' = [state EXCEPT ![b] = "up"]
  /\ owner' = [owner EXCEPT ![b] = d]
  /\ UNCHANGED <<filled, entry, age, log, part, member, joined, badRead>>

\* Its device writes the last missing segment, tied or not.
Finish(b) ==
  /\ state[b] \in {"up", "tied"}
  /\ ~filled[b]
  /\ filled' = [filled EXCEPT ![b] = TRUE]
  /\ UNCHANGED <<state, owner, entry, age, log, part, member, joined, badRead>>

\* What a send may tie: with TieOwn, untied blobs of the sender, complete
\* or not; without it, any blob that is still kept.
Tieable(d) ==
  IF TieOwn THEN {b \in Blob : state[b] = "up" /\ owner[b] = d}
  ELSE Kept

\* The blobs tied to the entry s, and so to its message.
TiedTo(s) == {b \in Blob : state[b] = "tied" /\ entry[b] = s}

\* A follow may name m: a message (not a follow) of device d. The server
\* refuses any other; an honest client names only its own messages.
MayFollow(d, m) ==
  /\ log[m].follows = 0
  /\ log[m].sender = d

\* Device d appends one entry that names the blobs in t (maybe none). With
\* f = 0 it is a message; else it is a follow of the message f.
Send(d, t, f) ==
  /\ Len(log) < MaxSeq
  /\ t \subseteq Tieable(d)
  /\ f # 0 => (t # {} /\ MayFollow(d, f))
  /\ LET s == Len(log) + 1
         m == IF f = 0 THEN s ELSE f
         at == IF TieTarget THEN m ELSE s
         \* With FollowCheck, a follow of an unsent message ties nothing.
         tie == IF FollowCheck /\ f # 0 /\ ~log[f].live THEN {} ELSE t
     IN
     \* One attachment, across its message and follows: the database counts
     \* the blobs of an entry and allows 18 (its file, its display copy and
     \* 16 more pieces of a movie's copy, video loop V7). The model has few
     \* blobs, so 2 stands for that limit here.
     /\ Cardinality(tie \cup TiedTo(at)) <= 2
     /\ log' = Append(log, [live |-> TRUE, sender |-> d, follows |-> f])
     /\ state' = [b \in Blob |-> IF b \in tie THEN "tied" ELSE state[b]]
     /\ entry' = [b \in Blob |-> IF b \in tie THEN at ELSE entry[b]]
     /\ part' = [b \in Blob |-> IF b \in tie THEN m ELSE part[b]]
  /\ UNCHANGED <<filled, owner, age, member, joined, badRead>>

\* Unsend, the cap, or a close (which erases each entry the same way).
Erase(s) ==
  /\ log[s].live
  /\ log' = [log EXCEPT ![s].live = FALSE]
  /\ state' = [b \in Blob |->
                 IF EraseBlob /\ state[b] = "tied" /\ entry[b] = s
                 THEN "gone" ELSE state[b]]
  /\ UNCHANGED <<filled, owner, entry, age, part, member, joined, badRead>>

Tick ==
  /\ \E b \in Kept : age[b] < Loose
  /\ age' = [b \in Blob |-> IF b \in Kept /\ age[b] < Loose THEN age[b] + 1 ELSE age[b]]
  /\ UNCHANGED <<state, filled, owner, entry, log, part, member, joined, badRead>>

Sweep(b) ==
  /\ b \in Kept
  /\ age[b] = Loose
  /\ SweepLoose => (state[b] = "up" \/ ~filled[b])
  /\ state' = [state EXCEPT ![b] = "gone"]
  /\ UNCHANGED <<filled, owner, entry, age, log, part, member, joined, badRead>>

Remove ==
  /\ member
  /\ member' = FALSE
  /\ UNCHANGED <<state, filled, owner, entry, age, log, part, joined, badRead>>

Add ==
  /\ ~member
  /\ member' = TRUE
  /\ joined' = Len(log) + 1
  /\ UNCHANGED <<state, filled, owner, entry, age, log, part, badRead>>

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
  /\ UNCHANGED <<state, filled, owner, entry, age, log, part, member, joined>>

Next ==
  \/ \E b \in Blob, d \in Device : Create(b, d)
  \/ \E b \in Blob : Finish(b) \/ Sweep(b) \/ Read(b)
  \/ \E d \in Device, t \in SUBSET Blob,
       f \in IF Follows THEN 0..Len(log) ELSE {0} : Send(d, t, f)
  \/ \E s \in 1..Len(log) : Erase(s)
  \/ Tick \/ Remove \/ Add

Spec == Init /\ [][Next]_vars

TypeOK ==
  /\ state \in [Blob -> {"none", "up", "tied", "gone"}]
  /\ filled \in [Blob -> BOOLEAN]
  /\ owner \in [Blob -> Device]
  /\ entry \in [Blob -> 0..MaxSeq]
  /\ age \in [Blob -> 0..Loose]
  /\ member \in BOOLEAN /\ badRead \in BOOLEAN
  /\ joined \in 1..(MaxSeq + 1)

\* RET-03: no blob outlives its log entry.
NoBlobOutlivesEntry ==
  \A b \in Blob : state[b] = "tied" => log[entry[b]].live

\* ATT-10: no blob outlives the message it belongs to: unsend of a photo
\* takes the display copy and the file that followed it.
NoBlobOutlivesMessage ==
  \A b \in Blob : state[b] = "tied" => log[part[b]].live

\* A complete blob that a live entry names is never erased (the sweep
\* leaves it). One its device never completed may be swept.
TiedBlobLivesWithEntry ==
  \A b \in Blob :
    (entry[b] # 0 /\ log[entry[b]].live /\ filled[b]) => state[b] = "tied"

\* A blob is named only by an entry of the device that made it.
OwnBlob ==
  \A b \in Blob : entry[b] # 0 => log[entry[b]].sender = owner[b]

\* ATT-02: no download that the reader may not make.
NoBadRead == ~badRead

\* ATT-04: the family limit holds.
LimitHolds == Cardinality(Kept) <= MaxBlobs
=============================================================================
