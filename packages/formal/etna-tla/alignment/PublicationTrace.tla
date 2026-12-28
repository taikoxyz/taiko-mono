-------------------------- MODULE PublicationTrace --------------------------
EXTENDS Naturals, Sequences, TLC, TraceData
VARIABLES mode, frontier, job, cap, history, l1

\* One command per Runner::step. An advance before the poll or while
\* proving always follows the same decided chain. Zero means no advance.
\* Reply 1 is a busy prover, 2 a resource limit, 3 a reverted transaction,
\* and 4 a cancellation. The tip, anchors and payload sizes are fixture data.
Tip == 110
Cmd(f,b,d,r) == [final |-> f, before |-> b, during |-> d, reply |-> r]
Normal == Cmd(15,0,0,0)
Plan ==
    CASE mode = 1  -> <<Cmd(10,0,0,0),Normal>>
      [] mode = 2  -> <<Cmd(15,0,105,0),Normal>>
      [] mode = 3  -> <<Cmd(15,0,110,0),Normal>>
      [] mode = 4  -> <<Cmd(15,0,105,1),Normal>>
      [] mode = 5  -> <<Cmd(15,0,0,3),Cmd(15,105,0,0)>>
      [] mode = 6  -> <<Cmd(15,0,0,2),Normal,Normal>>
      [] mode = 7  -> <<Cmd(15,0,0,2),Cmd(15,102,0,0)>>
      [] mode = 8  -> <<Cmd(15,0,0,3),Cmd(15,110,0,0)>>
      [] mode = 9  -> <<Cmd(15,0,109,0),Normal>>
      [] mode = 10 -> <<Cmd(15,0,0,4),Cmd(16,105,0,0)>>
      [] mode = 11 -> <<Cmd(15,0,0,1),Cmd(15,110,0,0)>>
      [] mode = 12 -> <<Cmd(15,0,101,0),Normal>>

Vacant == [p |-> 0, h |-> 0, ref |-> 0, pin |-> 0, held |-> 0]
Unlimited == [p |-> 0, size |-> 0]
Advance(a,b) == IF b = 0 THEN a ELSE b
Bit(b) == IF b THEN 1 ELSE 0
Minimum(a,b) == IF a < b THEN a ELSE b
OnChain == TraceScenario = "PublishedOverlap"
Done == Len(history) = (IF OnChain THEN 1 ELSE Len(Plan))

\* During the first poll of these four schedules a rival lands on the
\* same chain. Expose three observation points inside that poll. Like
\* Settlement!Settle, the parent of a saved tip is the frontier at inclusion.
\* The initial landing at height 100 links back to genesis.
Exposed(rows) ==
    IF ~OnChain \/ rows = <<>> THEN rows ELSE
    LET r == rows[1]
        c == r[5]
        start == r[7]
        batch == SubSeq(r,12,17)
        sample(i,h,sent,status,prev) ==
            <<c,i,start>> \o batch \o <<h,r[10],sent,status,prev>>
        parent == IF r[11] = 1 THEN r[8] ELSE start
    IN <<sample(1,start,0,0,0), sample(2,c,0,0,start),
         sample(3,r[21],r[11],r[20],parent)>>

TraceInit ==
    /\ mode \in (IF OnChain THEN {2,3,9,12} ELSE 1..12) /\ frontier = 100 /\ l1 = 20
    /\ job = Vacant /\ cap = Unlimited /\ history = <<>>

\* For this fixture each block adds two opaque transactions, including
\* 17,000 low-compressibility bytes. The observed sizes are 5, 8 or 10
\* blocks. Only the first fits in one blob. No codec runs inside TLC.
Fields(b) ==
    LET n == b.h - b.p
    IN <<b.p,b.h,n,2*n,IF n <= 7 THEN 1 ELSE 2,n-1,b.ref>>
Build(p,f,pin) ==
    LET h == IF cap.p = p THEN Minimum(p + cap.size,Tip) ELSE Tip
    IN [p |-> p, h |-> h, ref |-> Minimum(f,pin - 1), pin |-> pin, held |-> 0]
Anchor(h) == 10 + ((h - 100) \div 6)

TraceNext ==
    /\ ~Done
    /\ UNCHANGED mode
    /\ LET i == Len(history) + 1
           c == Plan[i]
           p == Advance(frontier,c.before)
           fresh == job.held = 0
           pin == l1 + Bit(c.before # 0)
           b == IF fresh THEN Build(p,c.final,pin) ELSE job
           reads == IF fresh THEN b.h - p ELSE 0
           waiting == fresh /\ p = Tip
           stale == ~fresh /\ p >= b.h
           lag == fresh /\ b.ref < Anchor(b.h)
           active == ~waiting /\ ~stale /\ ~lag
           proving == active /\ b.held # 2
           now == IF proving THEN Advance(p,c.during) ELSE p
           send == active /\ c.reply \in {0,3} /\ now < b.h
           held == CASE active /\ c.reply = 1 -> 1
                     [] send /\ c.reply = 3 -> 2
                     [] OTHER -> 0
           result == CASE waiting -> 1
                       [] lag -> 4
                       [] held = 1 -> 5
                       [] held = 2 -> 6
                       [] send -> 3
                       [] OTHER -> 2
           data == IF active THEN Fields(b) ELSE <<0,0,0,0,0,0,0>>
       IN /\ job' = IF held = 0 THEN Vacant ELSE [b EXCEPT !.held = held]
          /\ cap' = IF proving /\ c.reply = 2
                    THEN [p |-> b.p, size |-> (b.h - b.p) \div 2] ELSE Unlimited
          /\ l1' = pin + Bit(proving /\ c.during # 0) + Bit(send)
          /\ frontier' = IF result = 3 THEN b.h ELSE now
          /\ history' = Append(history,
                <<mode,i,c.final,c.before,c.during,c.reply,p,
                  IF send THEN now ELSE 0,reads,Bit(proving),Bit(send)>>
                \o data \o <<held,result,frontier',pin,IF active THEN b.pin ELSE 0,l1'>>)
    /\ Exporting \/ \E log \in Logs :
         LET seen == Exposed(history')
         IN Len(seen) <= Len(log) /\ seen = SubSeq(log,1,Len(seen))

\* Check the expected ranges independently of the selection and retry rules.
\* Columns 12..18 describe the job observed at proof or send. Compare the
\* entire job across a retry, even when the checkpoint has moved inside it.
ExpectedRange(i) ==
    CASE i = 1 /\ mode = 1 -> <<0,0>>
      [] i = 1 -> <<100,110>>
      [] mode = 6 -> IF i = 2 THEN <<100,105>> ELSE <<105,110>>
      [] mode = 7 -> <<102,110>>
      [] mode = 10 -> <<105,110>>
      [] mode \in {1,4,5} -> <<100,110>>
      [] OTHER -> <<0,0>>
CompleteRange ==
    /\ frontier \in 100..Tip
    /\ Done => frontier = Tip
    /\ \A i \in DOMAIN history :
        LET r == history[i]
        IN /\ <<r[12],r[13]>> = ExpectedRange(i)
           /\ r[14] = r[13] - r[12] /\ r[15] = 2*r[14]
           /\ r[14] > 0 => r[17]+1 = r[14] /\ r[18] >= Anchor(r[13])
           /\ r[11] = 1 => r[12] <= r[8] /\ r[8] < r[13]
           /\ r[21] >= r[7]
           /\ r[22] = (IF i = 1 THEN 20 ELSE history[i-1][24]) + Bit(r[4] # 0)
           /\ r[24] = r[22] + Bit(r[5] # 0) + r[11]
           /\ r[23] = IF r[14] = 0 THEN 0
                        ELSE IF i = 2 /\ mode \in {4,5} THEN 20 ELSE r[22]
           /\ i = 2 /\ mode \in {4,5} =>
                /\ SubSeq(r,12,18) = SubSeq(history[1],12,18)
                /\ r[8] = 105 /\ r[9] = 0 /\ r[10] = Bit(mode = 4) /\ r[11] = 1
           /\ i = 2 /\ mode \in {8,11} => SubSeq(r,9,11) = <<0,0,0>> /\ r[20] = 2
Report ==
    IF Done /\ (Exporting \/ Exposed(history) \in Logs)
    THEN PrintT("ETNA " \o ToString(Exposed(history))) ELSE TRUE
=============================================================================
