--------------------------- MODULE LaunchTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES history, mode, written, withdrawn, acknowledged, committedOnce, finalized, signing

\* START-10-4, START-10-6. Project the origin of StateSync onto a new
\* network at S = 0. The L1 fixture writes the start in block 64.
\* A process can first see no Inbox (1), an unwritten start (2), the
\* wrong local EL block (3), or the correct start at finality 64/65 (4/5).
\* 6 reopens a saved store at 65. 7/8 supply the wrong/correct InitChain
\* height. 9 drives the first ABCI block with a fresh anchor at 65.
Plan ==
    CASE mode = 1 -> <<4,8,9,6,8>>
      [] mode = 2 -> <<1,2,4,6,8,9>>
      [] mode = 3 -> <<2,5,8,6,8,9,6,8>>
      [] mode = 4 -> <<4,7,6,8,9>>
      [] mode = 5 -> <<1,2,3>>
      [] mode = 6 -> <<5,7>>
      [] mode \in {7,8} -> <<5,8,9,6,8>>
      [] mode = 9 -> <<4,8,6,8,9>>
\* At 65 the current key list may change while the generation record
\* still names the original keys at 64. No usable staked candidate.
Replacement == mode \in {8,9}
GenesisTime == 1760000000 + 12*64
Done == Len(history) = Len(Plan)
Flag(b) == IF b THEN 1 ELSE 0
Visible == written /\ ~withdrawn
TraceInit ==
    /\ Init /\ cfg.join = "origin" /\ cfg.fault # "originComet"
    /\ mode \in 1..9 /\ history = <<>> /\ finalized = 0
    /\ signing = <<0,0>>
    /\ written = FALSE /\ withdrawn = FALSE /\ acknowledged = FALSE /\ committedOnce = FALSE

\* During a restart the published directory is gone before the new EL
\* capability read finishes. The original document and app state survive.
Withdraw ==
    /\ Visible /\ withdrawn' = TRUE /\ acknowledged' = FALSE
    /\ UNCHANGED <<history, written, committedOnce, finalized, signing, vars>>

Finality(step) ==
    CASE step = 1 -> 62 [] step = 2 -> 63 [] step \in {3,4} -> 64
      [] step \in {5,6,9} -> 65 [] OTHER -> finalized
Outcome(step) ==
    CASE step <= 6 -> IF Finality(step) < 64 THEN 1 ELSE IF step = 3 THEN 2 ELSE 3
      [] step = 9 -> 6
      [] committedOnce -> 7
      [] step = 7 -> 5
      [] OTHER -> 4

\* Use the shared genesis selection and end of replay. The first ABCI
\* commit here is a local input. It does not extend the consensus history.
RecordLaunch(step) ==
    LET result == Outcome(step)
    IN /\ IF step <= 6 THEN (step = 6) = written ELSE Visible
       /\ step = 9 => acknowledged /\ ~committedOnce
       /\ CASE result = 3 /\ ~written -> Next /\ Start
            [] result = 4 /\ boot.stage = "genesis" -> Next /\ GenesisReplay
            [] OTHER -> UNCHANGED vars
       /\ finalized' = Finality(step)
       /\ written' = (written \/ result = 3)
       /\ committedOnce' = (committedOnce \/ result = 6)
       /\ acknowledged' = (acknowledged \/ result = 4)
       /\ withdrawn' = FALSE
       /\ signing' = CASE result = 3 /\ ~written -> <<1,1>>
                        [] result = 6 -> <<signing[2],IF Replacement THEN 2 ELSE 1>>
                        [] OTHER -> signing
       /\ LET height == Flag(committedOnce')
              anchor == IF committedOnce' THEN 65 ELSE IF written' THEN 64 ELSE 0
              \* The two lists have three disjoint keys each.
              updates == IF result = 6 /\ signing'[2] # signing[2] THEN 6 ELSE 0
              lookup == IF result # 3 \/ written THEN 0
                        ELSE IF Replacement THEN 64 ELSE finalized'
          IN history' = Append(history,
                <<mode,step,finalized',result,Flag(written'),Flag(Visible'),Flag(written'),
                  height,anchor,height,2*height,Flag(result = 4),Flag(withdrawn),
                  lookup,signing'[1],signing'[2],updates,
                  IF result = 6 THEN GenesisTime ELSE 0>>)

TraceNext ==
    /\ ~Done /\ UNCHANGED mode
    /\ LET step == Plan[Len(history)+1]
       IN IF step = 6 /\ ~withdrawn THEN Withdraw ELSE RecordLaunch(step)
    /\ Exporting \/ \E log \in Logs :
        Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

LaunchOrder ==
    /\ written <=> boot.prefix = InitialStart
    /\ withdrawn => written /\ ~acknowledged /\ ~Done
    /\ committedOnce => written /\ boot.stage = "done"
    /\ finalized < 64 => ~Visible
    /\ Done => (committedOnce <=> mode \notin {5,6})
    /\ Done /\ mode = 5 => ~written
    \* COMM-4.3-9. At most one block has committed. The immediate
    \* successor still uses the generation list, even after a restart.
    /\ signing[1] = Flag(written)
    /\ (signing[2] = 2) <=> committedOnce /\ Replacement
    /\ ~committedOnce => signing[2] = signing[1]
Report ==
    IF Done /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history)) ELSE TRUE
=========================================================================
