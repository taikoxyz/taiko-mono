------------------------ MODULE KeyRetryTrace ------------------------
EXTENDS Etna, TLC, TraceData, FiniteSets
VARIABLES plan, calls, refused, extended, samples

\* Non-nil block at 44/0. No cryptographic values enter this projection.
\* Sites 1 and 2 are the extension and main vote of a fresh precommit.
\* Site 3 is the extension still required to replay a saved precommit.
\* A positive cut reopens immediately after that refusal. Zero reopens
\* after the first precommit is durable, before broadcast.
Plans ==
    {<<0,0,0>>, <<2,2,1>>}
    \cup UNION {{<<i,n,k>> : i \in 1..2, k \in 0..n} : n \in 1..(IF Exporting THEN 1 ELSE 2)}
    \cup {<<3,n,0>> : n \in 1..(IF Exporting THEN 1 ELSE 2)}

RetryInit ==
    /\ Init /\ cfg.b44 = 0 /\ cfg.fault = "none"
    /\ plan = <<>> /\ calls = 0 /\ refused = 0 /\ extended = FALSE /\ samples = <<>>

Sample(event, answer) ==
    samples' = Append(samples, plan' \o <<event,Saved',calls',answer>>)
\* Use the normal protocol up to a durable prevote and a block quorum.
\* Hold the checkpoint fixed throughout this signer-only comparison.
PrepareVote ==
    /\ UNCHANGED <<calls,refused,extended>>
    /\ IF ENABLED PersistPrecommit
       THEN /\ UNCHANGED vars /\ plan' \in Plans /\ Sample(1,0)
       ELSE /\ Next /\ s'.stores = "running" /\ ~c'.waitedForRecord
            /\ c'.included.height = 40 /\ Decided' <= 43
            /\ UNCHANGED <<plan,samples>>

ReopenNow ==
    /\ s.stores = "running"
    /\ IF plan[3] = 0 THEN Saved = 2 ELSE refused = plan[3]
ReopenFile ==
    /\ Next /\ s'.stores = "same"
    /\ UNCHANGED <<calls,refused>> /\ extended' = FALSE /\ Sample(4,0)
\* Assume the same home and a successful record read before retrying.
RecheckHome ==
    /\ Next /\ IF Trusted THEN s'.phase = "live" ELSE Trusted'
    /\ UNCHANGED <<calls,refused,extended,samples>>

Cached == s.stores = "same" /\ s.reply = "none"
ServiceSite ==
    IF Cached THEN IF Saved = 1 THEN 0 ELSE 3
    ELSE IF extended THEN 2 ELSE 1
TryRequest ==
    /\ calls' = calls + (IF ServiceSite = 0 THEN 0 ELSE 1)
    /\ IF ServiceSite = plan[1] /\ refused < plan[2]
       THEN /\ UNCHANGED <<vars,extended>>
            /\ refused' = refused+1 /\ Sample(2,0)
       ELSE /\ UNCHANGED refused
            /\ CASE Cached ->
                     /\ Next /\ s'.reply = "saved"
                     /\ UNCHANGED extended /\ Sample(5,1)
                 [] ServiceSite = 1 ->
                     /\ UNCHANGED <<vars,samples>> /\ extended' = TRUE
                 [] OTHER ->
                     /\ Next /\ Saved' = 2 /\ extended' = FALSE /\ Sample(3,1)
RetryDone == Saved = 2 /\ s.reply = "saved"
RetryNext ==
    /\ ~RetryDone
    /\ IF plan = <<>> THEN PrepareVote
       ELSE /\ UNCHANGED plan
            /\ IF ReopenNow THEN ReopenFile
               ELSE IF s.phase = "checking" THEN RecheckHome ELSE TryRequest
    /\ Exporting \/ \E allowed \in Logs :
        Len(samples') <= Len(allowed) /\ samples' = SubSeq(allowed,1,Len(samples'))

retryVars == <<vars,plan,calls,refused,extended,samples>>
RetrySpec == RetryInit /\ [][RetryNext]_retryVars /\ WF_retryVars(RetryNext)
\* Conditional on the quorum, one reboot and a finite number of refusals.
RetryProgress == (Exporting /\ plan # <<>>) ~> RetryDone
RetryReport ==
    IF RetryDone /\ (Exporting \/ samples \in Logs)
    THEN PrintT("ETNA " \o ToString(samples))
    ELSE TRUE

\* Count the work independently of the service state machine. A restart
\* after a failed main signature loses the previously signed extension.
Denials(n) == [i \in 1..n |-> 2]
EventOrder(site,n,k) ==
    CASE k > 0 -> <<1>> \o Denials(k) \o <<4,5>> \o Denials(n-k) \o <<3>>
      [] site = 3 -> <<1,3,4>> \o Denials(n) \o <<5>>
      [] OTHER -> <<1>> \o Denials(n) \o <<3,4,5>>
RetryOrder ==
    plan # <<>> =>
    LET site == plan[1]
        n == plan[2]
        k == plan[3]
        events == EventOrder(site,n,k)
        savedAt == IF k > 0 THEN n+4 ELSE IF site = 3 THEN 2 ELSE n+2
        savedCalls == 2 + (IF site = 3 THEN 0 ELSE n) + (IF site = 2 /\ k > 0 THEN 1 ELSE 0)
        prior == IF k = 0 THEN savedCalls ELSE k + (IF site = 2 THEN 1 ELSE 0)
    IN /\ RetryDone <=> Len(samples) = Len(events)
       /\ Exporting /\ ~RetryDone => ENABLED RetryNext
       /\ "A" \notin f.precommits[44]
       /\ \A i \in DOMAIN samples :
           LET e == events[i]
               lost == Cardinality({j \in 1..i : events[j] = 2})
               signed == IF site = 1 THEN 0 ELSE IF site = 2 /\ (k = 0 \/ lost <= k) THEN 1 ELSE 2
               count == CASE e = 1 -> 0 [] e = 2 -> lost + signed [] e = 3 -> savedCalls
                          [] e = 4 \/ (e = 5 /\ k > 0) -> prior [] OTHER -> n+3
           IN samples[i] = plan \o <<e, IF i < savedAt THEN 1 ELSE 2, count,
                                     IF e \in {3,5} THEN 1 ELSE 0>>
=============================================================================
