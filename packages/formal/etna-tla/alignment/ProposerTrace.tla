--------------------------- MODULE ProposerTrace ---------------------------
EXTENDS Etna, TraceData, TLC
VARIABLE history

\* Keep the existing Bootstrap, RejectAuthor, Prevote and RecordVote rules.
\* The Go test restores at 136-2 and executes through 141. Only the next
\* offer in round zero is shared. Model height 44 maps to Comet height 142.
\* The fixture measures one signer. No peer quorum is inferred from its vote.
Source == IF cfg.join = "legacyRPC" THEN 1 ELSE 2
Bit(b) == IF b THEN 1 ELSE 0
VotedBlock == "A" \in f.votes[44]
Complete == VotedBlock \/ Nil44
Sample(event) ==
    <<Source,event,Applied+1+(142-44),Bit(~WrongAuthor),Bit(f.author # "pending"),
      Saved,Bit(VotedBlock),Bit(Nil44)>>

TraceInit == Init /\ cfg.b44 = 2 /\ history = <<>>
TraceNext ==
    /\ ~Complete /\ Next
    /\ IF history = <<>>
       THEN history' = IF CanSign(44)' /\ Decided' = 43
                       THEN <<Sample(1)'>> ELSE <<>>
       ELSE /\ Complete' \/ (f.author = "pending" /\ f'.author = "rejected")
            /\ history' = Append(history,IF Complete' THEN Sample(3)' ELSE Sample(2)')
    /\ Exporting \/ \E log \in Logs :
         Len(history') <= Len(log) /\ history' = SubSeq(log,1,Len(history'))

\* Independent of the sample expression, the stock store disagrees only
\* at this probe. Rejecting the offer leaves the signer silent until timeout.
Events == IF cfg.join = "legacyRPC" THEN <<1,2,3>> ELSE <<1,3>>
OfferOrder ==
    /\ Len(history) <= Len(Events)
    /\ history # <<>> => Applied = 43 /\ Decided = 43 /\ CanSign(44)
    /\ Complete => Len(history) = Len(Events)
    /\ \A i \in DOMAIN history :
         LET row == history[i]
             rejected == cfg.join = "legacyRPC" /\ i > 1
             signed == Events[i] = 3
         IN /\ row[1] = (IF cfg.join = "legacyRPC" THEN 1 ELSE 2)
            /\ row[2] = Events[i] /\ row[3] = 142
            /\ row[4] = Bit(cfg.join = "fixedRPC")
            /\ row[5] = Bit(rejected) /\ row[6] = Bit(signed)
            /\ row[7] = Bit(signed /\ ~rejected)
            /\ row[8] = Bit(signed /\ rejected)

Report ==
    IF Complete /\ (Exporting \/ history \in Logs)
    THEN PrintT("ETNA " \o ToString(history))
    ELSE TRUE
============================================================================
