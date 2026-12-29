------------------------- MODULE RejoinTrace -------------------------
EXTENDS SignHistory, RosterPower, RecoveryRules, FiniteSets, TLC, TraceData, ShutdownSample, BlockPersistence
VARIABLES mode, r, history

\* Keep all distances needed by the launcher and the two-block bootstrap.
\* Collapse extra blocks only between samples (rejoin.py, project).
Cut == 1
First == mode \in {1,3,5,7}
Repeat == mode \in 5..8
Cancel == mode \in {7,8}
Rebuilt == mode \in {3,4}
Tip == IF First THEN Cut ELSE Cut+4
PendingHeight == Tip+1
Decision == IF Rebuilt THEN PendingHeight ELSE PendingHeight+1
Stopped == Decision+2
Gap == Stopped+2
Returned == Gap+3
Team == Keys(Roster(6))
Local == 1
Peers == Team \ {Local}
Startup == {Local,2}
\* In modes 6 and 8 the fourth validator stays offline for the entire
\* generation 1 prefix. Its EL receives the landed blocks before recovery.
PrefixVoters == IF Repeat THEN Startup \cup {3} ELSE Team
\* All four powers are equal. Any subset has the weight of a prefix.
Decides(voters) == Enough(6,Cardinality(voters))
Bit(b) == IF b THEN 1 ELSE 0
CanLoad == r.ready /\ CanResumeAt(r.head,r.file[r.domain],r.owner)
Emit(event) ==
    history' = Append(history, <<mode,event,r'.domain,r'.head,r'.comet,
                                 Bit(r'.key),r'.vote,r'.settled,r'.floor,Bit(r'.ready),
                                 r'.generation,r'.nonce,r'.start,0,0>>)
\* While the tracked node is down, observe its peer at the same tip.
\* A closed peer has only its committed app store and two exit statuses.
EmitPeer(event) ==
    LET live == r'.peer = "live"
    IN \E result \in DisconnectResults(~live) :
       history' = Append(history, <<mode,event,r'.domain,r'.head,
          IF live THEN r'.comet ELSE 0,Bit(live),0,r'.settled,0,Bit(live),
          r'.generation,r'.nonce,r'.start,result[1],result[2]>>)

\* The old file extends past the cut. Install a fresh home from an
\* authenticated generation record and the EL block at the cut.
TraceInit ==
    /\ mode \in 1..8
    /\ r = [stage |-> "old", generation |-> 0, domain |-> 0, peer |-> "none",
            head |-> 3, comet |-> 3,
            disk |-> BeforeBlock(1,1), signal |-> FALSE,
            nonce |-> 0, start |-> 0, file |-> [g \in 0..2 |-> IF g = 0 THEN 3 ELSE 0],
            floor |-> 0, ready |-> FALSE, owner |-> FALSE, key |-> FALSE,
            wal |-> 0, vote |-> 0, votes |-> {}, settled |-> Cut]
    /\ history = <<>>
Recover ==
    /\ r.stage \in {"old","authorized"}
    /\ LET height == IF r.stage = "old" THEN Cut ELSE Tip
           expected == IF r.stage = "old" THEN 0 ELSE IF Cancel THEN 2 ELSE 1
       IN RecoveryResult(r.settled,height,r.nonce,expected,FALSE) = "recovered"
    /\ r' = [AdvanceGeneration(r,r.settled) EXCEPT
             !.stage = IF r.stage = "old" THEN "released" ELSE "changed"]
    /\ UNCHANGED history
Install ==
    /\ r.stage = "released" /\ r.peer \in {"none","closed"}
    /\ r' = [r EXCEPT !.stage = "fresh", !.domain = r.generation,
             !.head = r.settled, !.comet = 0, !.ready = TRUE, !.owner = FALSE, !.wal = 0]
    /\ UNCHANGED history
Open ==
    /\ r.stage \in {"fresh","stopped"} /\ CanLoad
    /\ r' = [r EXCEPT !.key = TRUE, !.owner = TRUE,
             !.stage = IF r.stage = "fresh" THEN "new" ELSE "replaying"]
    /\ UNCHANGED history
Prefix ==
    /\ r.stage = "new" /\ ~First /\ r.generation = 1 /\ r.head = Cut /\ Decides(PrefixVoters)
    /\ r' = [r EXCEPT !.head = Tip, !.comet = Tip, !.file[r.domain] = Tip]
    /\ UNCHANGED history
Prevote ==
    /\ r.stage = "new" /\ r.head = Tip
    /\ r.key /\ ~Decides(Startup)
    /\ r' = [r EXCEPT !.stage = "pending", !.file[r.domain] = r.head+1,
             !.wal = r.head+1, !.vote = 1]
    /\ Emit(1)
Stop ==
    /\ r.stage = "pending"
    /\ r' = [r EXCEPT !.stage = CASE Rebuilt -> "replacing"
                             [] Repeat /\ r.generation = 1 -> "settling"
                             [] OTHER -> "stopped",
             !.key = FALSE, !.ready = FALSE, !.vote = 0]
    /\ UNCHANGED history
\* The same key has a pending prevote at H in both generations.
\* Landing changes the checkpoint. Invalidation affects only the nonce.
FinishPrefix ==
    /\ r.stage = "settling" /\ r.head = Tip
    /\ r' = [r EXCEPT !.stage = "poll", !.peer = "live", !.settled = Tip]
    /\ UNCHANGED history
SeeCheckpoint ==
    /\ r.stage \in {"poll","invalidated"} /\ r.peer = "live"
    /\ r.generation = r.domain /\ r.head = r.settled
    /\ r' = [r EXCEPT !.stage = IF Cancel /\ r.stage = "poll" THEN "cancel" ELSE "authorized"]
    /\ EmitPeer(IF r.stage = "poll" THEN 8 ELSE 9)
CancelAuthorization ==
    /\ r.stage = "cancel"
    /\ r' = [CancelNonce(r) EXCEPT !.stage = "invalidated"]
    /\ UNCHANGED history
\* The app observes a newer generation in its own finalized view.
\* Sample both processes only after the launcher sees the disconnect.
HaltPeer ==
    /\ r.stage = "changed" /\ r.generation > r.domain /\ r.peer = "live"
    /\ r' = [r EXCEPT !.peer = "halted"]
    /\ UNCHANGED history
ClosePeer ==
    /\ r.stage = "changed" /\ r.peer = "halted"
    /\ r' = [r EXCEPT !.stage = "released", !.peer = "closed"]
    /\ EmitPeer(10)

\* Re-authenticate the local checkpoint on each retained-store restart.
Recheck ==
    /\ r.stage \in {"stopped","behind"} /\ ~r.ready /\ r.head >= r.settled
    /\ r' = [r EXCEPT !.ready = TRUE]
    /\ UNCHANGED history
Replay ==
    /\ r.stage = "replaying" /\ r.wal = r.head+1
    /\ r' = [r EXCEPT !.stage = "restored", !.vote = 1]
    /\ Emit(3)

\* Empty stores with a current-generation EL above the latest settlement
\* cannot publish a start. No ABCI/Comet head is available in this row.
Replace ==
    /\ r.stage = "replacing"
    /\ r' = [r EXCEPT !.stage = IF Tip > r.settled THEN "waiting" ELSE "installed",
             !.head = IF Tip > r.settled THEN 0 ELSE r.settled,
             !.comet = 0, !.owner = FALSE, !.ready = FALSE, !.wal = 0]
    /\ IF Tip > r.settled THEN Emit(2) ELSE UNCHANGED history
LandPrefix ==
    /\ r.stage = "waiting" /\ Tip > r.settled
    /\ r' = [r EXCEPT !.stage = "installed", !.settled = Tip,
             !.floor = Tip-2, !.head = Tip-2]
    /\ UNCHANGED history
MatchTarget ==
    /\ r.stage = "installed"
    /\ r' = [r EXCEPT !.stage = "trusted", !.ready = TRUE,
             !.head = r.settled, !.comet = IF r.settled = Cut THEN 0 ELSE r.settled]
    /\ UNCHANGED history
Observe ==
    /\ r.stage = "trusted"
    /\ r' = [r EXCEPT !.stage = "observer", !.key = CanLoad,
             !.disk = BeforeBlock(r.start+1,PendingHeight)]
    /\ Emit(3)

\* After replay the tracked key is one of exactly three online. In a
\* rebuilt home all three peers must decide H without the tracked key.
Online ==
    CASE r.stage = "restored" -> Startup \cup {3}
      [] r.stage \in {"observer","away"} -> Peers
      [] r.stage = "caught" -> Team
Collect ==
    /\ r.stage \in {"restored","observer","away","caught"}
    /\ \E voter \in Online \ r.votes :
          /\ voter = Local => r.key
          /\ r' = [r EXCEPT !.votes = @ \cup {voter}]
    /\ UNCHANGED history
Confirm ==
    /\ r.stage \in {"restored","caught"} /\ Local \in r.votes /\ Decides(r.votes)
    /\ LET h == IF r.stage = "restored" THEN Decision ELSE Returned
       IN r' = [r EXCEPT !.stage = IF h = Decision THEN "joined" ELSE "returned",
                !.head = h, !.comet = h, !.vote = 2, !.file[r.domain] = h,
                !.wal = 0, !.votes = {}]
    /\ Emit(IF r.stage = "restored" THEN 4 ELSE 6)
\* Only refine the block that lets a rebuilt observer load its key.
\* r.comet is the block store. r.disk.state can still be zero when
\* the launcher's /status poll sees the newly committed head.
StorePending ==
    /\ r.stage = "observer" /\ Decides(r.votes)
    /\ r' = [r EXCEPT !.stage = "stored", !.comet = PendingHeight,
             !.disk = WriteBlock(@,PendingHeight), !.votes = {}]
    /\ UNCHANGED history
StoreResponse ==
    /\ r.stage = "stored"
    /\ r' = [r EXCEPT !.stage = "responded", !.disk = WriteResponse(@)]
    /\ UNCHANGED history
CommitPending ==
    /\ r.stage = "responded"
    /\ r' = [r EXCEPT !.stage = "synced", !.head = PendingHeight, !.disk = WriteApplication(@)]
    /\ UNCHANGED history
SavePending ==
    /\ r.stage = "synced"
    /\ r' = [r EXCEPT !.stage = "saved", !.disk = WriteConsensus(@)]
    /\ UNCHANGED history
SignalKey ==
    /\ r.stage \in {"synced","saved"} /\ ~r.signal /\ CanLoad
    /\ r' = [r EXCEPT !.signal = TRUE]
    /\ UNCHANGED history
\* The restart checks the gate again and writes the ownership record
\* before NewNode. Here key means a running signer, not the startup gauge.
OpenPending ==
    /\ r.stage \in {"synced","saved"} /\ r.signal /\ CanLoad
    /\ r' = [r EXCEPT !.stage = "opening", !.owner = TRUE]
    /\ UNCHANGED history
InitialReplay == TraceScenario = "InitialPromotion"
PendingReplay == DiskHandshake(r.disk, IF InitialReplay THEN r.start+1 ELSE 1)
Reopen ==
    /\ r.stage = "opening"
    /\ LET h == PendingReplay
       IN /\ r' = [r EXCEPT !.stage = IF h.result = 1 THEN "joined" ELSE "blocked",
                    !.disk = h.disk, !.key = (h.result = 1)]
          /\ IF h.result = 1 THEN Emit(4) ELSE UNCHANGED history
Leave ==
    /\ r.stage = "joined" /\ Decides(Team)
    /\ \E last \in r.file[r.domain]..(Stopped+1) :
         r' = [r EXCEPT !.stage = "away", !.key = FALSE, !.ready = FALSE, !.vote = 0,
               !.head = Stopped, !.comet = Stopped, !.file[r.domain] = last]
    /\ UNCHANGED history
AdvancePeers ==
    /\ r.stage = "away" /\ Decides(r.votes)
    /\ r' = [r EXCEPT !.stage = "behind", !.comet = Gap, !.votes = {}]
    /\ Emit(5)
CatchUp ==
    /\ r.stage = "behind" /\ CanLoad
    /\ r' = [r EXCEPT !.stage = "caught", !.head = r.comet, !.key = TRUE]
    /\ UNCHANGED history
Land ==
    /\ r.stage = "returned"
    /\ r' = [r EXCEPT !.stage = "landed", !.settled = r.head]
    /\ Emit(7)

RejoinStep ==
    /\ UNCHANGED mode
    /\ Recover \/ Install \/ Open \/ Prefix \/ Prevote \/ Stop
          \/ FinishPrefix \/ SeeCheckpoint \/ CancelAuthorization \/ HaltPeer \/ ClosePeer
          \/ Recheck \/ Replay \/ Replace \/ LandPrefix
          \/ MatchTarget \/ Observe \/ Collect \/ Confirm
          \/ StorePending \/ StoreResponse \/ CommitPending \/ SavePending
          \/ SignalKey \/ OpenPending \/ Reopen \/ Leave \/ AdvancePeers \/ CatchUp \/ Land
TraceNext ==
    /\ RejoinStep
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))
HistorySafe ==
    /\ ShutdownOrder(history,2,10,14)
    /\ r.file[0] = 3
    /\ r.generation \in 0..2
    /\ r.nonce = r.generation + Bit(Cancel /\ (r.stage \in {"invalidated","authorized"} \/ r.generation = 2))
    /\ r.generation = 1 => r.start = Cut /\ r.file[2] = 0
    /\ r.generation = 2 => Repeat /\ r.start = Tip /\ r.file[1] = PendingHeight
    /\ r.stage = "fresh" => r.file[r.domain] = 0 /\ ~r.key /\ ~r.owner /\ r.wal = 0
    /\ r.stage \in {"settling","poll","cancel","invalidated","authorized"} =>
         /\ r.generation = 1 /\ ~r.key /\ ~r.ready /\ r.vote = 0
         /\ r.file[1] = PendingHeight /\ r.wal = PendingHeight
    /\ (r.generation > r.domain) <=> (r.stage \in {"changed","released"})
    /\ r.generation >= r.domain
    /\ r.stage = "changed" => r.domain = 1 /\ ~r.key /\ r.wal = PendingHeight
    /\ r.peer = "halted" => r.stage = "changed"
    /\ r.domain = 2 => r.peer = "closed"
    /\ r.key => r.domain = r.generation /\ CanLoad
    /\ r.ready => r.head >= r.settled
    /\ r.floor # 0 => mode = 4 /\ r.floor + 2 = Tip /\ r.head >= r.floor
    /\ r.stage \in {"pending","stopped","replaying","restored","replacing"} =>
         /\ r.comet = (IF r.head = r.start THEN 0 ELSE r.head)
         /\ r.file[r.domain] = r.wal /\ r.wal = r.head+1
         /\ ~CanResumeAt(r.head,r.file[r.domain],FALSE)
    /\ r.stage = "restored" => r.vote = 1 /\ r.key
    /\ r.stage = "waiting" => ~r.key /\ ~r.ready /\ Tip > r.settled
    /\ r.stage = "installed" => ~r.key /\ ~CanLoad /\ r.head = (IF First THEN Cut ELSE Tip-2)
    /\ r.stage = "observer" => ~r.key /\ ~CanLoad /\ r.ready /\ r.file[1] > r.head
    /\ r.stage \in {"observer","stored","responded","synced","saved","opening","blocked"} =>
         /\ Rebuilt /\ r.file[1] = PendingHeight /\ r.ready /\ ~r.key /\ r.vote = 0
         /\ r.comet = r.disk.block
         /\ r.head = (IF r.disk.app = 0 THEN r.start ELSE r.disk.app)
         /\ CanLoad <=> r.stage \in {"synced","saved","opening","blocked"}
         /\ r.signal => CanLoad
         /\ r.owner <=> r.stage \in {"opening","blocked"}
         /\ r.owner => r.signal
    /\ r.stage = "blocked" =>
         /\ ~InitialReplay /\ mode = 3 /\ r.head = PendingHeight /\ r.disk.state = 0
         /\ r.disk.response = 1 /\ r.comet = r.head /\ Len(history) = 2
    /\ r.stage = "joined" => r.key /\ r.vote = (IF Rebuilt THEN 0 ELSE 2)
    /\ Rebuilt /\ r.stage = "joined" =>
         /\ r.signal /\ r.owner /\ r.disk.response = 1
         /\ r.disk.state = r.head /\ r.disk.app = r.head /\ r.disk.block = r.head
    /\ r.stage = "behind" => r.head < r.comet /\ r.file[r.domain] < r.comet /\ ~r.key /\ r.vote = 0
    /\ r.stage = "landed" => r.vote = 2 /\ r.settled = Returned
    /\ (Exporting /\ r.stage \notin {"landed","blocked"}) => ENABLED TraceNext
Report ==
    IF r.stage = "landed" /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
========================================================================
