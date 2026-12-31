---------------------- MODULE RecoveryCatchupTrace ----------------------
EXTENDS Naturals, Sequences, FiniteSets, TLC, TraceData

\* A cannot open at 8 with only EL state through 3. The other three
\* validators continue until the donor connects at 5, 6, 8 or 9.
\* After A rejoins, take B offline and confirm the new quorum via a successor.
VARIABLES release, phase, landing, files, anchor, held, tags, waited, info,
          target, trusted, comet, online, starts, votes, rows, matchHeight
vars == <<release,phase,landing,files,anchor,held,tags,waited,info,
          target,trusted,comet,online,starts,votes,rows,matchHeight>>
Peers == 1..4
A == 1
B == 2
\* A's Comet launches since Stop. TRUE denotes a validator launch with
\* the retained signer and its own matching stores, FALSE a follower.
Keyed == starts # <<>> /\ starts[Len(starts)]
Voters == IF Keyed THEN online ELSE online \ {A}
Tip == 8 + Len(votes)
Step == Len(rows)
Last(s) == CHOOSE h \in s : \A k \in s : k <= h
Bit(b) == IF b THEN 1 ELSE 0
Mask(s,h) == Bit(h \in s) + 2 * Bit(h+1 \in s) + 4 * Bit(h+2 \in s)
             + 8 * Bit(h+3 \in s) + 16 * Bit(h+4 \in s)

Init ==
    /\ release \in {5,6,8,9}
    /\ Exporting \/ release \in {log[1][1] : log \in Logs}
    /\ phase = "base" /\ landing = 4 /\ files = 4..8 /\ anchor = 4
    /\ held = 1..8 /\ tags = <<8,8,4>> /\ waited = 0 /\ info = 0
    /\ target = 4 /\ trusted = 4 /\ comet = 8 /\ online = Peers
    /\ starts = <<TRUE>> /\ votes = <<>> /\ rows = <<>> /\ matchHeight = 0

Stop ==
    /\ online' = online \ {A} /\ comet' = 0 /\ starts' = <<>>
    /\ target' = 0 /\ trusted' = 0 /\ held' = 1..3 /\ tags' = <<3,3,1>>
    /\ phase' = "cold" /\ UNCHANGED <<landing,files,anchor,waited,info,votes,rows>>
Retry(next) ==
    /\ files \cap held = {} /\ waited' = Last(files)
    /\ phase' = next /\ UNCHANGED <<landing,files,anchor,held,tags,info,target,trusted,comet,online,starts,votes,rows>>

\* A landing frees one height. Keep the actual voters for each decision.
Land ==
    /\ Tip = landing + 4 /\ landing < release + 2 /\ landing' = landing + 1
    /\ UNCHANGED trusted /\ UNCHANGED <<target,starts>>
    /\ phase' = "decide" /\ UNCHANGED <<files,anchor,held,tags,waited,info,comet,online,votes,rows>>
Decide ==
    /\ Tip + 1 <= landing + 4 /\ 3 * Cardinality(Voters) > 2 * Cardinality(Peers)
    /\ votes' = Append(votes,Voters)
    /\ phase' = IF A \in online THEN "apply" ELSE "waiting"
    /\ UNCHANGED <<landing,files,anchor,held,tags,waited,info,target,trusted,comet,online,starts,rows>>

\* Supply the requested prefix only. Sync advances the execution head,
\* while safe and finalized can remain behind both Info and trust.
Sync ==
    /\ landing = release /\ waited > tags[1]
    /\ held' = held \cup ((tags[1]+1)..waited)
    /\ tags' = [tags EXCEPT ![1] = waited] /\ waited' = 0
    /\ phase' = "open" /\ UNCHANGED <<landing,files,anchor,info,target,trusted,comet,online,starts,votes,rows>>
Open ==
    /\ files \cap held # {} /\ info' = Last(files \cap held)
    /\ phase' = "refresh" /\ UNCHANGED <<landing,files,anchor,held,tags,waited,target,trusted,comet,online,starts,votes,rows>>
Refresh(next) ==
    /\ target' = landing
    /\ trusted' = IF landing \in files \cap held THEN landing ELSE 0
    /\ phase' = next /\ UNCHANGED <<landing,files,anchor,held,tags,waited,info,comet,online,starts,votes,rows>>
\* Trust is sampled before Join. For later landings the worker can refresh
\* before the decision, before Apply or after Apply, up to the live sample.
Poll ==
    /\ landing > release /\ trusted < landing /\ Refresh(phase)
Join ==
    /\ comet' = info /\ info' = 0 /\ online' = online \cup {A}
    /\ starts' = <<trusted = target>>
    /\ phase' = "apply" /\ UNCHANGED <<landing,files,anchor,held,tags,waited,target,trusted,votes,rows>>
\* An unkeyed node follows the network. Once the block commits, the worker
\* can match its checkpoint. A later launcher poll restarts with the key.
Match ==
    /\ trusted = 0 /\ target \in files \cap held /\ Refresh(phase)
Promote ==
    /\ ~Keyed /\ trusted = target /\ starts' = Append(starts,TRUE)
    /\ UNCHANGED <<phase,landing,files,anchor,held,tags,waited,info,target,trusted,comet,online,votes,rows>>
Apply ==
    LET h == comet + 1
    IN /\ h <= Tip /\ comet' = h /\ anchor' = h-4
       /\ files' = (files \ {anchor}) \cup {h} /\ held' = held \cup {h}
       \* The pinned EL preserves safe on a zero-safe request, even
       \* when the new finalized height passes the old safe height.
       /\ tags' = <<h,IF trusted = 0 THEN tags[2] ELSE h,anchor'>>
       /\ phase' = IF h = Tip THEN "live" ELSE "apply"
       /\ UNCHANGED <<landing,waited,info,trusted,online,target,starts,votes,rows>>
Swap ==
    /\ comet = Tip /\ online' = online \ {B}
    /\ phase' = "land" /\ UNCHANGED <<landing,files,anchor,held,tags,waited,info,target,trusted,comet,starts,votes,rows>>

Sample(next) ==
    LET d == Last(files)
        previous == IF Len(votes) < 2 THEN <<0,0>> ELSE <<Tip-1,Mask(votes[Len(votes)-1],1)>>
        route == IF phase = "live" /\ landing = release THEN Len(starts) ELSE 0
        row == <<release,Step,Tip,landing,d,anchor>> \o tags
               \o <<Mask(held,d-4),waited,info,target,trusted,comet,route>> \o previous
    IN /\ rows' = Append(rows,row)
       /\ Exporting \/ \E log \in Logs :
             Len(rows') <= Len(log) /\ rows' = SubSeq(log,1,Len(rows'))
       /\ phase' = next /\ UNCHANGED <<landing,files,anchor,held,tags,waited,info,target,trusted,comet,online,starts,votes>>
Next ==
    /\ phase # "done" /\ UNCHANGED release
    /\ CASE phase = "base" -> Sample("stop")
         [] phase = "stop" -> Stop
         [] phase = "cold" -> Sample("first")
         [] phase = "first" -> Retry("second")
         [] phase = "second" -> Retry("land")
         [] phase = "land" -> Land
         [] phase = "decide" -> Decide \/ Poll
         [] phase = "waiting" -> Sample(IF landing < release THEN "land" ELSE "sync")
         [] phase = "sync" -> Sync
         [] phase = "open" -> Open
         [] phase = "refresh" -> Refresh("info")
         [] phase = "info" -> Sample("join")
         [] phase = "join" -> Join
         [] phase = "apply" -> Apply \/ Poll \/ Match \/ Promote
         [] phase = "live" -> Match \/ Promote \/ Poll \/ (trusted = landing /\ Keyed /\
                Sample(IF landing = release THEN "swap" ELSE IF landing < release + 2 THEN "land" ELSE "done"))
         [] phase = "swap" -> Swap

    \* Record the follower's first match independently of the EL updates.
    /\ IF phase \in {"apply","live"} /\ trusted = 0 /\ trusted' > 0
       THEN matchHeight' = comet ELSE UNCHANGED matchHeight

\* The follower's first live safe height depends on whether its first
\* match came after the last replayed block. Match alone sends no FCU.
Observation(k) ==
    LET opened == release-2
        live == k = 0 \/ k > opened
        c == CASE k < 2 -> 4 [] k < opened -> k+3 [] k = opened -> release [] OTHER -> k+1
        d == IF live THEN c+4 ELSE 8
        route == IF k = opened+1 THEN (IF release > 8 THEN 2 ELSE 1) ELSE 0
        safe == IF route = 2 /\ matchHeight = 13 THEN 3 ELSE d
        el == IF live THEN <<d,safe,d-4,31>>
              ELSE IF k = opened THEN <<8,3,1,31>> ELSE <<3,3,1,0>>
        wait == IF k \in 2..(opened-1) THEN 8 ELSE 0
        reply == IF k = opened THEN 8 ELSE 0
        known == IF live \/ k = opened THEN c ELSE 0
        trust == IF known > d THEN 0 ELSE known
        confirmed == IF c < 6 THEN <<0,0>> ELSE <<c+3,IF c <= release+1 THEN 14 ELSE 13>>
    IN <<release,k,c+4,c,d,d-4>> \o el \o <<wait,reply,known,trust,IF live THEN d ELSE 0,route>> \o confirmed
CatchupOrder ==
    /\ landing = Tip-4 + Bit(phase = "decide")
    /\ files = anchor..(anchor+4) /\ held = 1..tags[1] /\ tags[3] <= tags[1]
    /\ tags[2] \in 1..tags[1]
    /\ matchHeight # 0 => release = 9 /\ matchHeight \in 9..comet
    /\ comet > 8 =>
          tags[2] = IF release = 9 /\ (matchHeight = 0 \/ comet = matchHeight) THEN 3 ELSE comet
    /\ phase = "second" => waited = 8
    /\ phase = "land" => online = IF landing < release THEN {2,3,4} ELSE {1,3,4}
    /\ phase = "apply" => comet = Last(files)
    /\ Keyed => trusted > 0
    /\ phase = "swap" => Keyed
    /\ landing = release /\ phase \in {"info","join","apply","live"} =>
          /\ target = release /\ trusted \in {0,release}
          /\ release <= 8 => trusted = release
          /\ trusted > 0 => Last(files) >= release
          /\ phase \in {"apply","live"} =>
                /\ starts[1] = (release <= 8)
                /\ A \in Voters <=> Keyed
                /\ release = 9 => (trusted = release) = (matchHeight > 0)
    /\ landing > release => trusted = target /\ trusted \in {landing-1,landing}
    /\ \A j \in DOMAIN votes : votes[j] = IF j+8 <= release+4 THEN {2,3,4} ELSE {1,3,4}
    /\ Step > 0 => rows[Step] = Observation(Step-1)
CatchupSpec == Init /\ [][Next]_vars /\ WF_vars(Next)
CatchupProgress ==
    /\ [][Tip' >= Tip /\ landing' >= landing]_vars
    /\ ((Exporting /\ rows = <<>>) ~> (phase = "done" /\ Step = release+2 /\ Tip = release+6))
CatchupReport ==
    IF phase = "done" /\ (Exporting \/ rows \in Logs)
    THEN PrintT("ETNA " \o ToString(rows)) ELSE TRUE
==========================================================================
