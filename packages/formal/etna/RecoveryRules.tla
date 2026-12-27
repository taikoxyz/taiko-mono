------------------------ MODULE RecoveryRules ------------------------
EXTENDS Naturals

\* SPEC 8.3. The owner, initialized checkpoint and valid rules are
\* preconditions in both models. Preserve the contract's check order.
RecoveryResult(height, expectedHeight, nonce, expectedNonce, expired) ==
    IF height # expectedHeight THEN "moved"
    ELSE IF nonce # expectedNonce THEN "cancelled"
    ELSE IF expired THEN "expired" ELSE "recovered"

CancelNonce(state) == [state EXCEPT !.nonce = @ + 1]
AdvanceGeneration(state, height) ==
    [CancelNonce(state) EXCEPT !.generation = @ + 1, !.start = height]
======================================================================
