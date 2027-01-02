------------------------ MODULE SnapshotArchiveTrace ------------------------
EXTENDS ArchiveTrace
VARIABLES baseAt, observed

\* DATA-5.3-4/5/6. The consumer starts with the authenticated state and
\* headers up to s. It never needs the pre-s sidecars used to make that DB.
\* The model starts at 40, the producer network at 0.
SeedHeight == baseAt - 40
Rival == competitor - 40
SnapshotInputs == <<10 * SeedHeight + Rival, Len(observed) + 1, SeedHeight, Rival>>

SnapshotInit ==
    /\ TraceInit
    /\ baseAt \in {41,competitor}
    /\ Exporting => baseAt = (IF competitor = 42 THEN competitor ELSE 41)
    /\ observed = <<>>

\* DATA-5.3-4. Generation zero only. The competing record is finalized
\* before the original submission. Records at or below the finalized cut
\* are unchanged by that submission. A covered interior height has no key.
Candidates == <<44,44,IF competitor = 42 THEN 43 ELSE 42,baseAt>>
Probe ==
    /\ jobs.result = "ok" /\ Len(observed) < Len(Candidates)
    /\ IF observed = <<>> THEN c.final.height = competitor ELSE c.final = c.included
    /\ LET at == Candidates[Len(observed)+1]
           latest == at \in DOMAIN inbox.records
           retained == latest /\ at <= c.final.height
           parent == IF latest THEN inbox.records[at].parent - 40 ELSE 0
           outcome == IF retained THEN 3 ELSE IF latest THEN 1 ELSE 2
       IN observed' = Append(observed, SnapshotInputs \o
            <<parent, IF retained THEN parent ELSE 0, Frontier-40, 0, at-40, 0, 0,
              c.final.height-40, 0, outcome>>)
    /\ UNCHANGED <<vars,competitor,packets,part,cursor,imported,history,baseAt>>

InstallSnapshot ==
    /\ jobs.result = "ok" /\ c.final = c.included
    /\ Len(observed) = Len(Candidates)
    /\ observed[Len(observed)][14] = 3
    /\ baseAt <= c.final.height /\ baseAt \in DOMAIN inbox.records
    /\ LET record == inbox.records[baseAt]
           prev == record.parent - 40
       IN /\ record.leaf.el = BlockAt(chain,baseAt)
          /\ imported' = [i \in 1..SeedHeight |-> BlockAt(chain,40+i)]
          /\ part' = IF baseAt = competitor THEN 3 ELSE 2
          /\ observed' = Append(observed, SnapshotInputs \o <<prev, prev, SeedHeight, 0, SeedHeight,
                                       0, SeedHeight, c.final.height-40, 0, 0>>)
    /\ UNCHANGED <<vars,competitor,packets,cursor,history,baseAt>>

\* Retain the publication start, actual landing parent and every decoded
\* block from ArchiveTrace. Engine calls start at zero on the new EL.
\* Only fixture block 4 pays the tracked recipient.
ReadSuffix ==
    /\ imported # <<>> /\ ReadBlock /\ UNCHANGED baseAt
    /\ LET row == history'[Len(history')]
       IN observed' = Append(observed, SnapshotInputs \o SubSeq(row,3,7)
            \o <<row[8] - SeedHeight, row[9], row[10], IF row[9] = 4 THEN 123 ELSE 0, 0>>)

SnapshotNext ==
    /\ \/ Collect /\ (jobs'.result = "ok" => c.final.height = competitor)
          /\ UNCHANGED <<baseAt,observed>>
       \/ Len(observed) = 1 /\ Confirm /\ UNCHANGED <<baseAt,observed>>
       \/ Probe
       \/ InstallSnapshot
       \/ ReadSuffix
    /\ Exporting \/ \E log \in Logs :
        Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

SnapshotState ==
    IF Len(observed) <= Len(Candidates) THEN imported = <<>>
    ELSE
        /\ c.final = c.included /\ Len(imported) >= SeedHeight
        /\ imported[SeedHeight] = inbox.records[baseAt].leaf.el
        /\ Complete => observed[Len(observed)][10] = 4 - SeedHeight

\* Check the observer against the finalized endpoints of this fixture.
\* A block inside a landed range need not have its own landing record.
ProbeOrder ==
    \A i \in DOMAIN observed :
        LET row == observed[i]
            at == row[9]
            head == row[11]
            finalized == row[12]
        IN IF i <= 4 THEN
             /\ head = 0 /\ row[10] = 0
             /\ i <= 2 => at = 4
             /\ i = 3 => at \in {2,3} \ {Rival}
             /\ i = 4 => at = SeedHeight
             /\ finalized = (IF i = 1 THEN Rival ELSE 4)
             /\ row[14] = (IF at > finalized THEN 1
                            ELSE IF at \in {1,Rival,4} THEN 3 ELSE 2)
           ELSE
             /\ row[14] = 0 /\ finalized = 4
             /\ head = (IF at <= row[6] THEN row[6] ELSE at)
             /\ head = SeedHeight + row[10]
             /\ i = 5 => at = SeedHeight /\ row[10] = 0

SnapshotReport ==
    IF Complete /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
============================================================================
