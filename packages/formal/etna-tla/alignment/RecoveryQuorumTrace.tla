----------------------- MODULE RecoveryQuorumTrace -----------------------
EXTENDS RosterPower, RecoveryRules, TLC, TraceData

\* One G0 proposal at 45 in round zero. All block votes refer to its
\* exact BlockID. A key that stops still counts in the denominator.
VARIABLES profile, poll, route, inbox, stopped, votes, sharedVotes,
          precommits, sharedCommits, applied, aVotes, aCommits, aNil, saved, fresh, rows
vars == <<profile,poll,route,inbox,stopped,votes,sharedVotes,
          precommits,sharedCommits,applied,aVotes,aCommits,aNil,saved,fresh,rows>>
Members == {"A","B","C"}
Live == Members \ stopped
Input == <<profile,poll.A,poll.B,poll.C,route>>
Stable == poll.A = 4
End == IF Stable THEN 8 ELSE 12
NoHome == [disk |-> 0, ready |-> {}, el45 |-> {}, el43 |-> {}, pending |-> {}]
Quorum(senders) ==
    IF profile = 1 THEN BlockQuorum(1,1,1,senders)
    ELSE BlockQuorum(1,2,3,senders)

\* A has already prevoted when G1 becomes final. Each peer can discover
\* G1 before the proposal arrives (0), after its prevote (1), after
\* the precommit opportunity (2), or after delivery (3). No R on 4.
Routes ==
    {0} \cup (IF \E v \in Members : poll[v] \in {1,2} THEN {1} ELSE {})
        \cup (IF ~Stable /\ \A v \in Members : poll[v] >= 2
              THEN 5..9 \cup (IF poll.A = 3 THEN {2,3,4} ELSE {2})
              ELSE {})
Init ==
    /\ profile \in 1..2
    /\ poll \in [A : 1..3, B : 0..3, C : 0..3] \cup {[A |-> 4,B |-> 4,C |-> 4]}
    /\ route \in Routes
    /\ Exporting \/ Input \in {SubSeq(log[1],1,5) : log \in Logs}
    /\ inbox = [tip |-> 42, start |-> 0, generation |-> 0, nonce |-> 0]
    /\ stopped = {} /\ votes = {} /\ precommits = {}
    /\ sharedVotes = {} /\ sharedCommits = {} /\ applied = {} /\ rows = <<>>
    /\ aVotes = {} /\ aCommits = {} /\ aNil = FALSE
    /\ saved = [v \in Members |-> {}]
    /\ fresh = NoHome

\* Each poll runs to completion before the next delivery. The signing
\* window between app and launcher exits belongs to AdmissionTrace.
Poll(cut) ==
    /\ inbox' = IF cut = 0 /\ ~Stable THEN AdvanceGeneration(inbox,inbox.tip) ELSE inbox
    /\ stopped' = IF inbox'.generation > 0 THEN stopped \cup {v \in Live : poll[v] = cut}
                   ELSE stopped
    /\ UNCHANGED <<votes,sharedVotes,precommits,sharedCommits,applied,aVotes,aCommits,aNil>>

Prevote(who) ==
    /\ votes' = votes \cup (Live \cap who)
    /\ aVotes' = votes' \cap {"A"}
    /\ UNCHANGED <<inbox,stopped,sharedVotes,precommits,sharedCommits,applied,aCommits,aNil>>

\* The collector is passive. Route 1 drops messages from stopped senders.
\* Routes 2..4 delay one or both votes on the B to A link only. Every
\* signer has processed its own block vote before the next poll.
Forward(signed) == IF route = 1 THEN signed \cap Live ELSE signed
ToA(senders,missing) == IF missing THEN senders \ {"B"} ELSE senders
Recipients(shared,local) ==
    {v \in Live : Quorum(IF v = "A" THEN local ELSE shared)}

RelayPrevotes ==
    /\ sharedVotes' = Forward(votes)
    /\ aVotes' = IF "A" \in Live THEN ToA(sharedVotes',route \in {2,4}) ELSE aVotes
    /\ precommits' = Recipients(sharedVotes',aVotes')
    /\ aCommits' = precommits' \cap {"A"}
    /\ UNCHANGED <<inbox,stopped,votes,sharedCommits,applied,aNil>>

\* Keep the standard order for partial deliveries. Routes 5 to 9
\* change only the order of the precommits, leaving the collector alone.
PrecommitOrder ==
    IF route < 5 THEN <<"A","B","C">>
    ELSE << <<"A","C","B">>, <<"B","A","C">>, <<"B","C","A">>,
            <<"C","A","B">>, <<"C","B","A">> >>[route-4]

\* A receiver already has its own precommit, if any. No single signer
\* suffices. Keep the first prefix with enough power to commit.
FirstCommit(v, incoming) ==
    LET own == {v} \cap precommits
        one == own \cup (incoming \cap {PrecommitOrder[1]})
        two == one \cup (incoming \cap {PrecommitOrder[2]})
    IN IF Quorum(one) THEN one
       ELSE IF Quorum(two) THEN two
       ELSE IF Quorum(own \cup incoming) THEN own \cup incoming ELSE {}

\* Stock addVote enters precommit before commit. If a block quorum of
\* precommits arrives first, A can sign nil and apply the block in the
\* same handler. That nil is never a block signature.
RelayPrecommits ==
    /\ sharedCommits' = Forward(precommits)
    /\ aCommits' = IF "A" \in Live THEN ToA(sharedCommits',route \in {3,4}) ELSE aCommits
    /\ applied' = Recipients(sharedCommits',aCommits')
    /\ aNil' = ("A" \in applied' /\ ~Quorum(aVotes))
    /\ saved' = [v \in Members |->
           IF v \in Live THEN FirstCommit(v,IF v = "A" THEN aCommits' ELSE sharedCommits')
           ELSE {}]
    /\ UNCHANGED <<inbox,stopped,votes,sharedVotes,precommits,aVotes>>

\* Three empty app stores reuse the old EL databases. The freshly
\* installed stores share a single height. Compare each one's EL tip
\* before and after FinalizeBlock, separately from durable Commit.
NewGeneration(step) ==
    /\ stopped = Members /\ inbox.generation = 1
    /\ UNCHANGED <<inbox,stopped,votes,sharedVotes,precommits,sharedCommits,
                   applied,aVotes,aCommits,aNil>>
    /\ CASE step = 9 -> fresh' = [NoHome EXCEPT !.disk = inbox.start, !.el45 = applied]
         [] step = 10 -> fresh' = [fresh EXCEPT !.ready = Members]
         [] step = 11 -> /\ fresh.ready = Members
                         /\ fresh' = [fresh EXCEPT !.el45 = {}, !.el43 = Members, !.pending = Members]
         [] step = 12 -> /\ fresh.pending = Members
                         /\ fresh' = [fresh EXCEPT !.disk = @ + 1, !.pending = {}]

Bit(p) == IF p THEN 1 ELSE 0
Mask(keys) == Bit("A" \in keys) + 2 * Bit("B" \in keys) + 4 * Bit("C" \in keys)
Observation ==
    <<Mask(stopped),Mask(votes),Mask(sharedVotes),Bit(Quorum(sharedVotes)),
      Mask(precommits),Mask(sharedCommits),Bit(Quorum(sharedCommits)),Mask(applied),
      Mask(aVotes),Mask(aCommits),Bit(aNil),Mask(saved.A),Mask(saved.B),Mask(saved.C),
      fresh.disk,Mask(fresh.ready),
      Mask(fresh.el45),Mask(fresh.el43),Mask(fresh.pending)>>
Next ==
    /\ Len(rows) < End /\ UNCHANGED <<profile,poll,route>>
    /\ LET step == Len(rows) + 1
       IN /\ IF step > 8 THEN NewGeneration(step)
             ELSE /\ UNCHANGED fresh
                  /\ CASE step = 1 -> Prevote({"A"})
                       [] step = 3 -> Prevote({"B","C"})
                       [] step = 5 -> RelayPrevotes
                       [] step = 7 -> RelayPrecommits
                       [] OTHER -> Poll(step \div 2 - 1)
          /\ step # 7 => UNCHANGED saved
          /\ rows' = Append(rows,Input \o <<step>> \o Observation')
    /\ Exporting \/ \E log \in Logs :
           Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))

\* Independent of the arithmetic threshold and the order of voter indices.
\* In 1:2:3, A+C is exactly two thirds. Only B+C or A+B+C suffice.
EnoughKeys(keys) == IF profile = 1 THEN keys = Members ELSE {"B","C"} \subseteq keys
Remaining(cut) == {v \in Members : poll[v] > cut}
Sent(keys,cut) == IF route = 1 THEN keys \cap Remaining(cut) ELSE keys
QuorumOrder ==
    LET n == Len(rows)
        generation == Bit(~Stable /\ n >= 2)
        before == Sent(Remaining(0),1)
        signed == IF ~EnoughKeys(before) THEN {}
                  ELSE IF route \in {2,4} THEN {"B","C"} ELSE Remaining(1)
        after == Sent(signed,2)
        receivers == IF route \in {3,4} THEN Remaining(2) \ {"A"} ELSE Remaining(2)
        \* Which receivers can have both B and C before hearing from A?
        early == CASE route = 6 -> {"C"} [] route = 8 -> {"B"}
                   [] route \in {7,9} -> {"B","C"} [] OTHER -> {}
    IN /\ inbox = [tip |-> 42, start |-> 42 * generation, generation |-> generation, nonce |-> generation]
       /\ stopped = {v \in Members : 2 * (poll[v]+1) <= n}
       /\ votes = CASE n = 0 -> {} [] n < 3 -> {"A"} [] OTHER -> Remaining(0)
       /\ sharedVotes = IF n < 5 THEN {} ELSE before
       /\ precommits = IF n < 5 THEN {} ELSE signed
       /\ sharedCommits = IF n < 7 THEN {} ELSE after
       /\ applied = IF n >= 7 /\ EnoughKeys(after) THEN receivers ELSE {}
       /\ aVotes = CASE n = 0 -> {} [] n < 5 \/ poll.A = 1 -> {"A"}
                     [] route \in {2,4} -> {"A","C"} [] OTHER -> before
       /\ aCommits = CASE n < 7 \/ poll.A < 3 -> precommits \cap {"A"}
                       [] route = 3 -> {"A","C"} [] route = 4 -> {"C"} [] OTHER -> after
       /\ aNil = (n >= 7 /\ profile = 2 /\ route = 2 /\ poll.A = 3)
       /\ \A v \in Members :
             /\ saved[v] = IF v \notin applied THEN {}
                             ELSE IF profile = 2 /\ v \in early
                                  THEN {"B","C"} ELSE after
             /\ EnoughKeys(saved[v]) <=> v \in applied
             /\ saved[v] \subseteq sharedCommits
       /\ n <= 8 => fresh = NoHome
       /\ n > 8 => /\ ~Stable /\ stopped = Members
                   /\ fresh.disk = IF n = 12 THEN 43 ELSE 42
                   /\ fresh.ready = IF n >= 10 THEN Members ELSE {}
                   /\ fresh.el45 = IF n < 11 THEN applied ELSE {}
                   /\ fresh.el43 = IF n >= 11 THEN Members ELSE {}
                   /\ fresh.pending = IF n = 11 THEN Members ELSE {}
       /\ Quorum(sharedVotes) = EnoughKeys(sharedVotes)
       /\ Quorum(sharedCommits) = EnoughKeys(sharedCommits)
       /\ precommits \subseteq votes /\ (aNil => "A" \notin precommits)
       /\ n > 0 => rows[n] = Input \o <<n>> \o Observation

QuorumSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
QuorumProgress ==
    /\ [][/\ stopped \subseteq stopped'
          /\ (votes' \ votes) \cap stopped = {}
          /\ (precommits' \ precommits) \cap stopped = {}
          /\ (applied' \ applied) \cap stopped = {}
          /\ ("A" \in stopped => UNCHANGED <<aVotes,aCommits,aNil>>)]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (Len(rows) = End /\ (Stable \/ fresh.disk = 43)))
QuorumReport ==
    IF Len(rows) = End /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
