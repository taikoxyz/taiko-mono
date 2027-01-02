-------------------- MODULE RecoveryKeyReturnTrace --------------------
EXTENDS RecoveryOfflineTrace

\* Keep the two branches where C is required for H11. C stops at H8
\* before either branch selects its next signing set. AB commits 9 and
\* 10 as in the single-block recovery. One batch then lands 7..endpoint.
VARIABLES endpoint, matched, signed11, samples
keyVars == <<offlineVars,endpoint,matched,signed11,samples>>
KeyPlan == <<depth,endpoint>>
KeyInit ==
    /\ OfflineSeed /\ MissNine /\ depth \in 0..1
    /\ endpoint \in {8,9} /\ matched = 0 /\ signed11 = 0 /\ samples = <<>>
    /\ Exporting \/ KeyPlan \in {SubSeq(s[1],1,2) : s \in Logs}

ReadSample(after) ==
    LET q == Len(samples)
        r == KeyPlan \o <<q,Latest,Final,Writes(receipts),checkpoint,tip,
                           Keys(active),Keys(queued),peer.disk,peer.stored,peer.selected,
                           peer.el,peer.reply,peer.target,matched,peer.route,
                           IF q = 3 THEN signed11 ELSE Keys(prior),
                           IF q = 1 THEN Keys(prevotes) ELSE 0,
                           IF q = 1 THEN Keys(votes) ELSE 0>>
    IN /\ samples' = Append(samples,r)
       /\ mode' = after /\ UNCHANGED <<vars,peer,prevotes,matched>>
Batch ==
    /\ LandAt(endpoint) /\ phase' = "vote" /\ mode' = "hold"
    /\ UNCHANGED <<depth,rows,peer,prevotes,matched,samples>>

\* A single canonical chain supplies both target hashes here. Matching
\* requires the applied block, even when the EL has already executed it.
Reopen ==
    /\ peer' = [peer EXCEPT !.reply = peer.disk, !.target = checkpoint]
    /\ matched' = IF peer.disk >= checkpoint THEN checkpoint ELSE 0
    /\ mode' = "before" /\ UNCHANGED <<vars,prevotes,samples>>
Start ==
    /\ peer' = [peer EXCEPT !.reply = 0, !.route = IF matched = peer.target THEN 1 ELSE 0]
    /\ mode' = "sync" /\ UNCHANGED <<vars,prevotes,matched,samples>>
MatchTarget ==
    /\ matched = 0 /\ peer.cursor >= peer.target
    /\ matched' = peer.target /\ UNCHANGED <<vars,mode,peer,prevotes,samples>>
Restart ==
    /\ peer.route = 0 /\ matched = peer.target
    /\ peer' = [peer EXCEPT !.route = 2]
    /\ UNCHANGED <<vars,mode,prevotes,matched,samples>>
Sync ==
    \/ MatchTarget
    \/ Restart
    \/ /\ Execute \/ Apply \/ (peer.route # 0 /\ Rejoin)
       /\ UNCHANGED <<matched,samples>>

\* Decide up to the new unsettled limit. H12 carries H11's votes.
\* A further decision at H13 must preserve this observation.
Resume ==
    \/ /\ Collect /\ UNCHANGED <<matched,samples>>
    \/ /\ Enough /\ Vote /\ UNCHANGED <<depth,mode,peer,prevotes,matched,samples>>
    \/ /\ Enough /\ Decide
       /\ peer' = Live(tip',checkpoint,Keys(queued'),peer.route)
       /\ prevotes' = {} /\ mode' = IF tip' = checkpoint+4 THEN "finish" ELSE "run"
       /\ UNCHANGED <<depth,matched,samples>>
KeyFlow ==
    CASE mode = "ten" -> ReadSample("batch")
      [] mode = "batch" -> Batch
      [] mode = "hold" -> (Collect \/ WaitForC) /\ UNCHANGED <<matched,samples>>
      [] mode = "away" -> ReadSample("reopen")
      [] mode = "reopen" -> Reopen
      [] mode = "before" -> ReadSample("start")
      [] mode = "start" -> Start
      [] mode = "sync" -> Sync
      [] mode = "run" -> Resume
      [] mode = "finish" -> ReadSample("done")
      [] OTHER -> FALSE
KeyNext ==
    /\ UNCHANGED endpoint
    /\ IF samples = <<>> /\ mode # "ten"
       THEN OfflineStep /\ UNCHANGED <<matched,samples>>
       ELSE KeyFlow /\ UNCHANGED <<timing,history,replayed>>
    /\ signed11' = IF tip = 11 /\ tip' = 12 THEN Keys(prior') ELSE signed11
    /\ Exporting \/ samples' = samples \/ \E log \in Logs :
         Len(samples') <= Len(log) /\ samples' = SubSeq(log,1,Len(samples'))

KeyExpected(q) ==
    LET h == IF q = 0 THEN 12 ELSE 16
        disk == IF q = 3 THEN endpoint+4 ELSE 8
        seen == IF q = 3 \/ (q = 2 /\ endpoint = 8) THEN endpoint ELSE 0
    IN KeyPlan \o <<q,h,h-2,<<3,1>>[depth+1],IF q = 0 THEN 6 ELSE endpoint,
                    IF q = 3 THEN disk ELSE 10,Survivor,Survivor,disk,disk-4,
                    IF q = 3 THEN Survivor ELSE 3,disk,IF q = 2 THEN 8 ELSE 0,
                    IF q >= 2 THEN endpoint ELSE 0,seen,IF q = 3 THEN endpoint-7 ELSE 0,
                    IF q = 3 THEN Survivor ELSE 3,IF q = 1 THEN <<8,1>>[depth+1] ELSE 0,0>>
KeyOrder ==
    /\ RosterOrder /\ prevotes \subseteq Present /\ votes \subseteq prevotes
    /\ votes # {} => Enough
    /\ peer.cursor = peer.disk /\ peer.disk <= peer.el /\ peer.el <= tip
    /\ peer.stored = IF peer.disk <= 10 THEN peer.disk-4 ELSE endpoint
    /\ peer.selected = IF peer.disk = 8 THEN 3 ELSE Survivor
    /\ matched # 0 => matched = endpoint /\ matched = peer.target /\ peer.cursor >= matched
    /\ peer.route # 0 => matched = endpoint /\ peer.route = endpoint-7
    /\ peer.up /\ tip >= 10 => peer.route # 0
    /\ mode \in {"finish","done"} => prevotes = {}
    /\ tip >= 11 => peer.up /\ peer.route # 0 /\ peer.cursor = tip
    /\ signed11 = IF tip >= 12 THEN Survivor ELSE 0
    /\ \A i \in DOMAIN samples : samples[i] = KeyExpected(i-1)
KeySpec == KeyInit /\ [][KeyNext]_keyVars /\ WF_keyVars(KeyNext)
KeyProgress ==
    /\ [][Final' >= Final /\ SubSeq(chain',1,Final) = SubSeq(chain,1,Final)
           /\ tip' >= tip /\ checkpoint' >= checkpoint
           /\ peer.disk' \in peer.disk..(peer.disk+1) /\ matched' >= matched]_keyVars
    /\ ((Exporting /\ samples = <<>>) ~>
           (mode = "done" /\ tip = endpoint+4 /\ peer.disk = tip /\ Len(samples) = 4))
KeyReport ==
    IF mode = "done" /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples)) ELSE TRUE
=============================================================================
