------------------------ MODULE RemoteArchiveTrace ------------------------
EXTENDS ArchiveTrace
VARIABLES gap, requests, fetched, observed

\* DATA-5.3-5/6/8. Each of three finalized publications fits one blob.
\* The archive is missing either the competing or the final publication
\* on its first request. For Rival = 3 the first retry serves the primer.
\* Only the requested publication permits decoding.
Rival == competitor - 40
RemoteInit ==
    /\ TraceInit /\ gap \in {2,3}
    /\ Exporting => gap = Rival
    /\ requests = 0 /\ fetched = FALSE /\ observed = <<>>

Retries == IF Rival = 3 THEN 2 ELSE 1
Sample(status, fields) ==
    observed' = Append(observed, <<Rival,gap,Len(observed)+1,part,requests',status>>
                        \o fields \o <<IF Len(imported') = 4 THEN 123 ELSE 0,
                                       IF status = 200 /\ fetched' THEN 1 ELSE 0>>)
Fetch ==
    /\ jobs.result = "ok" /\ c.final = c.included /\ part \in DOMAIN packets
    /\ ~fetched /\ cursor = 1
    /\ UNCHANGED <<vars,competitor,packets,part,cursor,imported,history,gap>>
    /\ requests' = requests + 1
    /\ LET tx == packets[part]
           h == tx.tip.height
           missing == part = gap /\ requests' = part
           stale == part = gap /\ Rival = 3 /\ requests' = part+1
       IN /\ fetched' = (~missing /\ ~stale)
          /\ Sample(IF missing THEN 404 ELSE 200,
                    <<tx.parent.height-40, inbox.records[h].parent-40, h-40, 0, 0,
                      Len(imported), Len(imported), c.final.height-40>>)
Decode ==
    /\ fetched /\ ReadBlock /\ UNCHANGED <<gap,requests>>
    /\ fetched' = (part' = part)
    /\ Sample(0,SubSeq(history'[Len(history')],3,10))
RemoteNext ==
    /\ \/ (Collect \/ Confirm) /\ UNCHANGED <<gap,requests,fetched,observed>>
       \/ Fetch \/ Decode
    /\ Exporting \/ \E log \in Logs :
        Len(observed') <= Len(log) /\ observed' = SubSeq(log,1,Len(observed'))

\* Check the wire and EL observations independently of the producer.
\* Every decoded header, even in the overlap, follows a successful GET.
RemoteOrder ==
    /\ Complete => requests = 3 + Retries /\ ~fetched
    /\ \A i \in DOMAIN observed :
         LET row == observed[i]
             packet == row[4]
             count == row[5]
             status == row[6]
             cut == row[8]
             at == row[11]
             head == row[13]
             prior == IF i = 1 THEN 0 ELSE observed[i-1][5]
         IN /\ row[14] = 4 /\ row[12] = head
            /\ row[15] = (IF head = 4 THEN 123 ELSE 0)
            /\ IF status = 0
               THEN /\ i > 1 /\ count = prior /\ observed[i-1][4] = packet
                    /\ row[16] = 0 /\ (observed[i-1][6] = 0 \/ observed[i-1][16] = 1)
                    /\ head = (IF at <= cut THEN cut ELSE at)
               ELSE /\ count = prior + 1 /\ at = 0 /\ head = cut
                    /\ packet = CASE count < gap -> count
                                  [] count < gap + Retries -> gap
                                  [] OTHER -> count - Retries
                    /\ row[16] = (IF count \in gap..(gap+Retries-1) THEN 0 ELSE 1)
                    /\ status = (IF count = gap THEN 404 ELSE 200)
RemoteReport ==
    IF Complete /\ (Exporting \/ observed \in Logs)
    THEN PrintT("ETNA " \o ToString(observed))
    ELSE TRUE
============================================================================
