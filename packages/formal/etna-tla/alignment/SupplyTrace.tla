---------------------------- MODULE SupplyTrace ----------------------------
EXTENDS PressureSteps, LanderStep
VARIABLES trialId, attempts, cached, samples

\* Reply 0 permits a successful landing, 1 is busy, 3 reverts and 4 cancels.
\* The final two experiments stop at the blocked prefix.
Replies == << <<0>>, <<1,0>>, <<3,0>>, <<1,3,0>>, <<4,0>>,
              <<1,1,0>>, <<1,4,3,0>>, <<1,1>>, <<3>> >>
Script == Replies[trialId]
SupplyInit ==
    /\ TraceInit /\ Mode = 12
    /\ trialId \in DOMAIN Replies
    /\ attempts = 0 /\ cached = 0 /\ samples = <<>>

\* The pressure projection uses abstract heights 40..44. Receipts and
\* latest L1 numbers are the unshifted fixture observations. Pin 103 is
\* the adoption of 69, after the poll at 67 and a possible revert at 68.
Sample(step, poll, viewRow) ==
    <<trialId,step>> \o poll \o SubSeq(viewRow,3,Len(viewRow))

\* Use PressureStep for X, finality, anchor adoption and both applications.
\* The only inclusion must be the landing supplied by Poll below.
ClientStep ==
    /\ PressureStep /\ Frontier' = Frontier
    /\ UNCHANGED <<attempts, cached>>
    /\ samples' = IF history' = history THEN samples
                  ELSE LET obs == history'[Len(history')]
                       IN Append(samples, Sample(obs[2],<<0,0,0,0,0,0,0,0,0>>,obs))

Poll ==
    /\ Applied = 42 /\ Len(history) = 1 /\ attempts < Len(Script)
    /\ attempts' = attempts + 1
    /\ LET reply == Script[attempts']
           send == reply \in {0,3}
           held == Retained(TRUE,reply,send)
           result == PollResult(FALSE,FALSE,held,send)
           receipt == CASE result = 3 -> 69 [] send -> 68 [] OTHER -> 0
           data == <<reply, IF cached = 0 THEN 2 ELSE 0, IF cached = 2 THEN 0 ELSE 1,
                     IF send THEN 1 ELSE 0, held, result, receipt,
                     IF send THEN receipt ELSE 67, Frontier' - 39>>
       IN /\ cached' = held
          /\ IF result = 3
             THEN /\ PressureStep /\ Frontier' = Applied
                  /\ samples' = Append(samples, Sample(12,data,Observation(12)'))
             ELSE /\ UNCHANGED <<vars, history>>
                  \* An unsuccessful attempt offers no new peer witness.
                  /\ samples' = Append(samples, Sample(12,data,Observation(15)))

SupplyNext ==
    /\ UNCHANGED trialId
    /\ ClientStep \/ Poll
    /\ Exporting \/ \E log \in Logs :
         Len(samples') <= Len(log) /\ samples' = SubSeq(log,1,Len(samples'))

Report ==
    LET complete == attempts = Len(Script) /\
                    IF Script[Len(Script)] = 0 THEN Applied = 44 ELSE Applied = 42
    IN IF complete /\ (Exporting \/ samples \in Logs)
       THEN PrintT("ETNA " \o ToString(samples))
       ELSE TRUE
============================================================================
