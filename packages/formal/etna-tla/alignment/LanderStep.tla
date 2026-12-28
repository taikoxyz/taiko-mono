---------------------------- MODULE LanderStep ----------------------------
EXTENDS Naturals

\* Publication and the backpressure handoff share the outcomes of a poll.
\* A busy provider leaves a batch without a proof. A reverted transaction
\* leaves the same batch and its proof. Cancellation clears the job.
Retained(active, reply, send) ==
    CASE active /\ reply = 1 -> 1
      [] send /\ reply = 3 -> 2
      [] OTHER -> 0

PollResult(waiting, lag, held, send) ==
    CASE waiting -> 1
      [] lag -> 4
      [] held = 1 -> 5
      [] held = 2 -> 6
      [] send -> 3
      [] OTHER -> 2
==========================================================================
