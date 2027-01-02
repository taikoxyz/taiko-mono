-------------------- MODULE RecoveryOfflineTrace --------------------
EXTENDS RecoveryRosterTrace

\* The same two L1 writes, optional replacement and H+2 pipeline.
\* C stops at 9 and returns at checkpoint 6 (0), at 7 (1), or at 7
\* with a shorter EL (2). In case 3 it stops at 8 and returns at 7.
VARIABLES timing, mode, peer, prevotes, replayed, history
offlineVars == <<vars,timing,mode,peer,prevotes,replayed,history>>
Plan == <<depth,timing>>
Late == timing # 0
MissNine == timing = 3
C == 3
Live(h,c,keys,route) == [disk |-> h, stored |-> c, selected |-> keys, el |-> h,
                         cursor |-> h, target |-> c, up |-> TRUE, reply |-> 0, route |-> route]
OfflineSeed ==
    /\ Init /\ timing \in 0..3
    /\ mode = "run" /\ peer = Live(8,4,3,0)
    /\ prevotes = {} /\ replayed = 0 /\ history = <<>>
OfflineInit ==
    /\ OfflineSeed
    /\ Exporting \/ Plan \in {SubSeq(s[1],1,2) : s \in Logs}

\* The base model stores one observation per block after the two writes.
\* A stopped validator does not learn a new checkpoint by seeing time pass.
Committed ==
    /\ Observe /\ UNCHANGED <<depth,prevotes,history>>
    /\ peer' = IF peer.up THEN Live(tip,checkpoint,Keys(queued),peer.route) ELSE peer
    /\ mode' = CASE tip = 8 -> IF MissNine /\ phase' = "land" THEN "pause" ELSE "run"
                  [] tip = 9 -> IF peer.up THEN "pause" ELSE "down"
                  [] tip = 10 -> "ten"
                  [] tip = 11 /\ ~peer.up -> "away"
                  [] tip = 11 /\ ~Late -> "eleven"
                  [] tip = 11 -> "caught"
                  [] tip = 12 -> "twelve"

\* A prevote here means a slot was filled, even by a nil vote. A single
\* such vote cannot advance the round. After both members are present,
\* the base model handles the votes for the eventual deciding block.
\* It abstracts over retries and does not infer a decision from prevotes.
Present == IF peer.up THEN active ELSE active \ {C}
Enough == 3*Cardinality(prevotes) > 2*Cardinality(active)
Collect ==
    /\ \E key \in Present \ prevotes : prevotes' = prevotes \cup {key}
    /\ UNCHANGED <<vars,mode,peer,history>>
WaitForC ==
    /\ prevotes = Present /\ ~Enough
    /\ mode' = "away" /\ UNCHANGED <<vars,peer,prevotes,history>>
Advance ==
    /\ Next /\ UNCHANGED <<mode,peer,history>>
    /\ prevotes' = IF tip' > tip THEN {} ELSE prevotes
Run ==
    CASE phase = "sample" -> Committed
      [] phase = "vote" -> Collect \/ WaitForC \/ (Enough /\ Advance)
      [] OTHER -> Advance

Stop ==
    /\ peer' = [peer EXCEPT !.up = FALSE, !.target = 0]
    /\ mode' = IF MissNine THEN "run" ELSE "down"
    /\ UNCHANGED <<vars,prevotes,history>>
\* Only case 2 replaces the EL. Both 2 and 3 report 8, but case 3 has
\* never saved 9 and has to learn its selection after the handshake.
ReplaceEL ==
    /\ peer' = [peer EXCEPT !.el = @-1]
    /\ mode' = "open" /\ UNCHANGED <<vars,prevotes,history>>
Block(h) == rows[h-5+Extra]
Open ==
    /\ LET common == IF peer.el < peer.disk THEN peer.el ELSE peer.disk
       IN /\ peer.stored <= checkpoint /\ checkpoint <= common
          /\ peer' = [peer EXCEPT !.reply = common, !.cursor = common, !.target = checkpoint]
    /\ mode' = "opened" /\ UNCHANGED <<vars,prevotes,history>>
Launch ==
    /\ peer.target = checkpoint
    /\ peer' = [peer EXCEPT !.reply = 0, !.route = 1]
    /\ mode' = "sync" /\ UNCHANGED <<vars,prevotes,history>>

\* Read each missed block from the chain that actually committed it.
\* In particular, at launch the trust target can be 7 while the block
\* at 10 still carries checkpoint 6. First advance the EL, then the app.
Execute ==
    /\ peer.cursor < tip /\ peer.el = peer.cursor
    /\ peer' = [peer EXCEPT !.el = @+1]
    /\ UNCHANGED <<vars,mode,prevotes,history>>
Apply ==
    /\ peer.cursor < peer.el
    /\ LET r == Block(peer.el)
       IN /\ r[10] = peer.el
          /\ peer' = [peer EXCEPT !.cursor = peer.el, !.disk = peer.el,
                                  !.stored = r[9], !.selected = r[14]]
    /\ UNCHANGED <<vars,mode,prevotes,history>>
Rejoin ==
    /\ peer.cursor = tip
    /\ peer' = [peer EXCEPT !.up = TRUE]
    /\ mode' = IF phase = "vote" THEN "run" ELSE "caught"
    /\ UNCHANGED <<vars,prevotes,history>>

\* A wait has two observations of the same round on three live peers.
\* Carry their common masks only at the late, still-blocked sample.
Record(q,after) ==
    LET waiting == q = 3 /\ phase = "vote"
        r == Plan \o <<Len(history),q,Latest,Final,Writes(receipts),checkpoint,tip,
                       Keys(signing),Keys(active),Keys(queued),Keys(voters),Keys(prior),
                       peer.disk,peer.stored,peer.selected,peer.el,peer.reply,peer.target,
                       IF q = 5 THEN peer.route ELSE 0,
                       IF q = 4 THEN Block(peer.reply)[9] ELSE 0,
                       IF q = 4 THEN Block(peer.reply)[14] ELSE 0,
                       IF waiting THEN Keys(prevotes) ELSE 0,
                       IF waiting THEN Keys(votes) ELSE 0,
                       IF q = 5 THEN replayed ELSE 0>>
    IN /\ history' = Append(history,r)
       /\ mode' = after /\ UNCHANGED <<vars,peer,prevotes>>
OfflineStep ==
    /\ UNCHANGED timing
    /\ CASE mode = "run" -> Run
         [] mode = "pause" -> Record(0,"stop")
         [] mode = "stop" -> Stop
         [] mode = "down" -> Record(1,"run")
         [] mode = "ten" -> Record(2,IF Late THEN "run" ELSE "open")
         [] mode = "away" -> Record(3,IF timing = 2 THEN "replace" ELSE "open")
         [] mode = "replace" -> ReplaceEL
         [] mode = "open" -> Open
         [] mode = "opened" -> Record(4,"launch")
         [] mode = "launch" -> Launch
         [] mode = "sync" -> Execute \/ Apply \/ Rejoin
         [] mode = "caught" -> Record(5,"run")
         [] mode = "eleven" -> Record(6,"run")
         [] mode = "twelve" -> Record(7,"done")
         [] OTHER -> FALSE
    \* Comet saved both block and state at the stop height. Only a block
    \* already on disk can be applied during the handshake.
    /\ replayed' = IF mode = "sync" /\ peer.el <= peer.disk /\ peer'.cursor > peer.cursor
                   THEN peer.el ELSE replayed
OfflineNext ==
    /\ OfflineStep
    /\ Exporting \/ history' = history \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* Independent check by schedule and observation number. The original
\* block reference uses the checkpoint in that block, not the latest read.
OfflineExpected(k) ==
    LET q == (IF Late THEN <<0,1,2,3,4,5,7>> ELSE <<0,1,2,4,5,6,7>>)[k+1]
        c == <<5-Flag(MissNine),5,6,7,6+Flag(Late),6+Flag(Late),7,8>>[q+1]
        stalled == Late /\ depth # 2 /\ q \in {3,4}
        h == c+4-Flag(stalled)
        r == Expected(h-6+Extra)
        local == IF q < 5 THEN 9-Flag(MissNine) ELSE h
        selected == IF local = 8 THEN 3 ELSE Survivor
        el == IF q = 4 /\ timing = 2 THEN 8 ELSE local
    IN Plan \o <<k,q,4*c-12,4*c-14,<<3,1,0>>[depth+1],c,h,r[12],r[13],r[14],r[15],r[16],
                 local,local-4,selected,el,IF q = 4 THEN el ELSE 0,
                 IF q \in 1..3 THEN 0 ELSE c,Flag(q = 5),
                 IF q = 4 THEN el-4 ELSE 0,
                 IF q # 4 THEN 0 ELSE IF el = 8 THEN 3 ELSE Survivor,
                 IF stalled /\ q = 3 THEN <<8,1>>[depth+1] ELSE 0,0,
                 IF q = 5 /\ timing = 2 THEN 9 ELSE 0>>
OfflineOrder ==
    /\ RosterOrder
    /\ prevotes \subseteq Present /\ votes \subseteq prevotes
    /\ votes # {} => Enough
    /\ peer.up /\ phase = "vote" => peer.cursor = tip
    /\ mode = "sync" => peer.target = checkpoint /\ peer.route = 1
    /\ peer.disk <= tip /\ peer.el <= tip /\ peer.cursor <= peer.disk
    /\ peer.el < peer.disk => timing = 2 /\ peer.el = 8 /\ peer.disk = 9
    /\ peer.cursor < peer.disk => timing = 2 /\ peer.cursor = 8 /\ peer.disk = 9
    /\ replayed # 0 => timing = 2 /\ replayed = 9 /\ peer.cursor >= replayed
    /\ peer.disk > 9 /\ timing = 2 => replayed = 9
    /\ peer.el <= peer.cursor+1 /\ (mode = "sync" => peer.cursor <= peer.el)
    /\ peer.stored+4 = peer.disk /\ peer.target <= peer.disk
    /\ peer.selected = IF peer.disk = 8 THEN 3 ELSE Survivor
    /\ ~peer.up /\ depth # 2 => tip <= 10
    /\ \A i \in DOMAIN history : history[i] = OfflineExpected(i-1)
OfflineSpec == OfflineInit /\ [][OfflineNext]_offlineVars /\ WF_offlineVars(OfflineNext)
OfflineProgress ==
    /\ [][Final' >= Final /\ SubSeq(chain',1,Final) = SubSeq(chain,1,Final)
           /\ tip' >= tip /\ peer.disk' \in peer.disk..(peer.disk+1)
           /\ (peer.cursor' < peer.cursor => mode = "open" /\ timing = 2)]_offlineVars
    /\ ((Exporting /\ history = <<>>) ~>
           (mode = "done" /\ peer.disk = 12 /\ tip = 12 /\ Len(history) = 7))
OfflineReport ==
    IF mode = "done" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
=============================================================================
