----------------------- MODULE BlockPersistence -----------------------
EXTENDS Naturals

\* One application and two CometBFT stores at a block boundary. With
\* genesis at H the empty stores report zero even when H is above one.
\* response records whether the target's FinalizeBlock result is on disk.
BeforeBlock(initial, target) ==
    LET prior == IF initial = target THEN 0 ELSE target - 1
    IN [app |-> prior, block |-> prior, state |-> prior, response |-> 0]

\* SaveBlock, SaveFinalizeBlockResponse, ABCI Commit, state.Store.Save.
\* The application may already have staged its next state in memory.
WriteBlock(d, h) == [d EXCEPT !.block = h]
WriteResponse(d) == [d EXCEPT !.response = 1]
WriteApplication(d) == [d EXCEPT !.app = d.block]
WriteConsensus(d) == [d EXCEPT !.state = d.block]

\* Handshaker.ReplayBlocksWithContext. The first expected height is
\* one in v0.40.1 or the configured initial height in the two test patches.
\* The app never trails saved state here. Empty apps see InitChain even
\* when the next check fails (#22547). A committed app is not called
\* again when replay uses a saved response.
DiskHandshake(d, first) ==
    LET next == IF d.state = 0 THEN first ELSE d.state + 1
        gap == d.block > next
        replay == d.block = next
        live == replay /\ d.app = d.state
        updated == IF live THEN WriteApplication(WriteResponse(d)) ELSE d
    IN [disk |-> IF replay THEN WriteConsensus(updated) ELSE d,
        result |-> IF gap THEN 2 ELSE 1, blocks |-> IF replay THEN 1 ELSE 0,
        calls |-> IF live THEN 1 ELSE 0, init |-> IF d.app = 0 THEN 1 ELSE 0]
========================================================================
