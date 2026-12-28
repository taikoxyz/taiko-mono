---------------------------- MODULE ArchiveTrace ---------------------------
EXTENDS Etna, TLC, TraceData
VARIABLES competitor, packets, part, cursor, imported, history

\* Shift EL heights by 40. InitialInbox already contains the first
\* landing. The fixture does not project the model's own generation start.
TraceInit ==
    /\ Init /\ competitor \in {42,43}
    /\ packets = <<Packet(40,41)>>
    /\ part = 1 /\ cursor = 1 /\ imported = <<>> /\ history = <<>>

Collect ==
    /\ jobs.result = "pending" /\ Next
    /\ jobs'.saved # <<>> => jobs'.saved[1].tip.height = 44
    /\ CASE jobs'.result # "pending" ->
               /\ jobs'.test = "original" /\ jobs'.result = "ok"
               /\ Frontier = competitor
               /\ packets' = Append(packets,jobs'.sent[1])
         [] Frontier' # Frontier /\ jobs'.result = "pending" ->
               /\ jobs.saved # <<>> /\ Frontier = 41 /\ Frontier' = competitor
               /\ packets' = Append(packets,Packet(Frontier,Frontier'))
         [] OTHER -> UNCHANGED packets
    /\ UNCHANGED <<competitor,part,cursor,imported,history>>

Confirm ==
    /\ jobs.result = "ok" /\ Next /\ FinalizeLanding
    /\ UNCHANGED <<competitor,packets,part,cursor,imported,history>>

\* DATA-5.3-5/6/7. Read the entire publication from the proof parent.
\* The stored landing parent determines where execution may resume.
ReadBlock ==
    /\ jobs.result = "ok" /\ c.final = c.included /\ part \in DOMAIN packets
    /\ LET tx == packets[part]
           lo == tx.parent.height
           hi == tx.tip.height
           cut == inbox.records[hi].parent
           h == lo + cursor
           item == tx.payload[cursor]
       IN /\ lo <= cut /\ cut < hi /\ hi = lo + Len(tx.payload)
          /\ cursor = 1 => 40 + Len(imported) = cut
          /\ IF h <= cut
             THEN /\ imported[h-40] = item /\ UNCHANGED imported
             ELSE /\ h = Len(imported) + 41 /\ imported' = Append(imported,item)
          /\ history' = Append(history,
                 <<competitor-40, Len(history)+1, lo-40, cut-40, hi-40,
                   Len(tx.payload), h-40, Len(imported'), Len(imported'), c.final.height-40>>)
          /\ part' = IF h = hi THEN part+1 ELSE part
          /\ cursor' = IF h = hi THEN 1 ELSE cursor+1
    /\ UNCHANGED <<vars,competitor,packets>>

Compatible ==
    Exporting \/ \E log \in Logs :
        Len(history) <= Len(log) /\ history = SubSeq(log,1,Len(history))
TraceNext == (Collect \/ Confirm \/ ReadBlock) /\ Compatible'
Complete == part > Len(packets)
Reconstructed ==
    /\ imported # <<>> => c.final = c.included /\ 40 + Len(imported) <= c.final.height
    /\ \A i \in DOMAIN imported : imported[i] = BlockAt(chain,40+i)
    /\ Complete => /\ Len(packets) = 3 /\ Len(imported) = 4
                   /\ imported[4] = inbox.records[Frontier].leaf.el
Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
============================================================================
