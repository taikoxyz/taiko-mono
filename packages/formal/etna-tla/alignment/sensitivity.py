"""Check that specific ordering errors in temporary TLA+ copies trip the intended invariants."""

import argparse
import subprocess
from functools import partial
from pathlib import Path

import anchor_rpc
import check
import cutover
import handover_delay
import interrupted
import proof_service
import pruned_join
import pruned_peer
import remote_archive
import resume_chain
import rollout
import snapshot_archive


# Use the same completeness checks as the live comparisons. A mutation
# cannot earn credit against a baseline missing one of its schedules.
BASELINES = {
    "AnchorRpcTrace": (anchor_rpc.Row, anchor_rpc.histories),
    "ResumeChainTrace": (resume_chain.Row, resume_chain.index),
    "SnapshotArchiveTrace": (snapshot_archive.Row, partial(snapshot_archive.index, expected=snapshot_archive.EXPORT)),
    "CutoverTrace": (cutover.Row, partial(cutover.index, expected=cutover.DRIVEN)),
    "RolloutTrace": (rollout.Row, partial(rollout.index, expected=rollout.DRIVEN)),
    "InterruptedTrace": (interrupted.Row, partial(interrupted.index, expected=interrupted.DRIVEN)),
    "PrunedPeerTrace": (pruned_peer.Row, pruned_peer.index),
    "HandoverDelayTrace": (handover_delay.Row, handover_delay.group),
    "RemoteArchiveTrace": (remote_archive.Row, partial(remote_archive.index, expected=remote_archive.EXPORT)),
    "ProofServiceTrace": (proof_service.Row, partial(proof_service.index, expected=proof_service.DRIVEN)),
    "PrunedJoinTrace": (pruned_join.Row, partial(pruned_join.index, expected=pruned_join.EXPORT)),
}


# Change one transition at a time. Use only the scenarios' exported inputs,
# without implementation logs that could exclude the changed behavior.
SUITES = {
    "AnchorRpcTrace": ("Anchor", "Durable", (
        ("write during finalization", "[] OTHER -> saved",
         '[] stage = "confirmed" -> [saved EXCEPT !.height = 3, !.anchor = 66]\n'
         '                        [] OTHER -> saved'),
        ("forget a halt", "!.halted = TRUE", "!.halted = FALSE"),
        ("skip the payload", "THEN calls + 1 ELSE calls", "THEN calls ELSE calls"),
        ("ignore the JSON timestamp", r"reply \in {8,9} THEN", "reply = 8 THEN"),
    )),
    "ResumeChainTrace": ("FullNodeResume", "ResumeOrder", (
        ("release finality before replay", r"THEN running /\ Trusted /\ Applied = 43 ELSE",
         "THEN running ELSE"),
        ("release before the intermediate match", r"THEN running /\ Trusted /\ Applied = 43 ELSE",
         r"THEN running /\ Applied = 43 ELSE"),
        ("lose the root on restart", "fin, root, file", "fin, IF event = 1 THEN root ELSE 0, file"),
        ("match before replay", r"running /\ Applied = 43 /\ Next /\ ReadRecord",
         r"running /\ Next /\ ReadRecord"),
    )),
    "SnapshotArchiveTrace": ("Settlement", "ProbeOrder", (
        ("accept before finality", r"latest /\ at <= c.final.height", "latest"),
        ("skip the interior height", "IF competitor = 42 THEN 43 ELSE 42", "44"),
        ("probe a different seed", "ELSE 42,baseAt", "ELSE 42,44"),
        ("accept a missing record", "IF latest THEN 1 ELSE 2", "IF latest THEN 1 ELSE 3"),
        ("execute the overlap again", "row[8] - SeedHeight",
         "row[8] - SeedHeight + (IF row[7] <= row[4] THEN 1 ELSE 0)"),
        ("advance before installation", "0, at-40, 0, 0", "0, at-40, 0, 1"),
    )),
    "CutoverTrace": ("RecoveryCutover", "HistorySafe", (
        ("retain the old key", "!.key = FALSE, !.ready = FALSE", "!.key = TRUE, !.ready = FALSE"),
        ("lose the halt", "!.oldFatal = TRUE", "!.oldFatal = FALSE"),
        ("lose the signing history", "!.oldFatal = TRUE", "!.oldFatal = TRUE, !.oldKept = FALSE"),
        ("skip start verification", "!.verified = TRUE", "!.verified = FALSE"),
        ("confirm without a successor", "!.comet = r.comet + 1", "!.comet = r.comet"),
    )),
    "RolloutTrace": ("Upgrade", "Preserved", (
        ("check the stop at the candidate", "0, p, Threshold + 2", "0, Threshold + 2, Threshold + 2"),
        ("check the ruleset at the parent", "0, p, Threshold + 2", "0, p, p"),
        ("keep the previous binary", r"IF late = 1 /\ Len(history) = 2 THEN 1 ELSE 2", "1"),
        ("ignore cancellation", "!.l1 = AfterL1", "!.l1 = Pending"),
        ("drop signing history", '!.phase = "running"', '!.kept = FALSE, !.phase = "running"'),
    )),
    "InterruptedTrace": ("RecoveryCutover", "ResumeOrder", (
        ("sign before launching Comet", "[r EXCEPT !.verified = FALSE]",
         "[r EXCEPT !.verified = FALSE, !.newFile = First]"),
        ("keep the key active while stopped", "!.key = FALSE, !.verified = FALSE",
         "!.key = TRUE, !.verified = FALSE"),
        ("reset FilePV on interruption", "!.ready = FALSE, !.key = FALSE",
         "!.newFile = 0, !.ready = FALSE, !.key = FALSE"),
        ("collect before replay", r"replayed = StopAtVote /\ Collect", r"TRUE /\ Collect"),
    )),
    "PrunedPeerTrace": ("PrunedPeer", "Safety", (
        ("drop retained evidence", "body, body, 1, 1,", "body, body, 0, 0,"),
        ("use an unreachable peer", "base <= NextHeight THEN Tip", "base <= NextHeight + 1 THEN Tip"),
        ("apply without a successor", r"{NextHeight, NextHeight+1} \subseteq pending",
         r"NextHeight \in pending"),
        ("skip a height", r"applied' = NextHeight /\ pending'",
         r"applied' = NextHeight + 1 /\ pending'"),
        ("count one source twice", "3-history[Len(history)][5]", "history[Len(history)][5]"),
        ("reopen early", "applied = Tip-1 /\\ stage' = \"done\"",
         "applied = Tip-2 /\\ stage' = \"done\""),
    )),
    "HandoverDelayTrace": ("HandoverDelay", "DelaySafety", (
        ("charge using the next set", "power == PowerOf(r.last)", "power == PowerOf(r.active)"),
        ("vote before restart", "h <= restartAt THEN {0}", "h < restartAt THEN {0}"),
        ("charge an ineligible member", "bit == power > 0", "bit == TRUE"),
        ("count restart as a vote", r"h > restartAt /\ signed = 1", "h >= restartAt"),
    )),
    "RemoteArchiveTrace": ("Settlement", "RemoteOrder", (
        ("decode on a miss", "fetched' = (~missing /\\ ~stale)", "fetched' = TRUE"),
        ("decode a stale HTTP success", r"~missing /\ ~stale", "~missing"),
        ("skip a request", "requests' = requests + 1", "requests' = requests + 2"),
        ("advance during retrieval", "Len(imported), Len(imported), c.final.height-40",
         "Len(imported), Len(imported)+1, c.final.height-40"),
        ("pay twice", "THEN 123 ELSE 0,", "THEN 246 ELSE 0,"),
        ("execute the overlap again", "Sample(0,SubSeq(history'[Len(history')],3,10))",
         "LET r == history'[Len(history')] IN Sample(0,SubSeq([r EXCEPT ![8] = "
         "IF r[7] <= r[4] THEN @+1 ELSE @],3,10))"),
    )),
    "ProofServiceTrace": ("Backpressure", "CapacityOrder", (
        ("discard a retained job", "same' = 1", "same' = 0"),
        ("halve before a temporary retry", r'''same' = 1 /\ UNCHANGED ceiling''',
         r'''same' = 1 /\ ceiling' = 1'''),
        ("keep the refused size", r"ceiling' = ceiling \div 2", "ceiling' = ceiling"),
        ("carry the cap into the new checkpoint", "THEN 2 ELSE ceiling", "THEN 1 ELSE ceiling"),
        ("reuse a terminated lander", "early = 0 -> \"stopped\"", "FALSE -> \"stopped\""),
        ("skip exhaustion", '''[] early = 1 -> "rival"''', '''[] TRUE -> "rival"'''),
    )),
    "PrunedJoinTrace": ("HaltedJoin", "JoinOrder", (
        ("discard evidence", "Base,0,1,1,0,0,0", "Base,0,0,0,0,0,0"),
        ("claim complete history", "IF h < Base THEN 7", "IF h < Base THEN 15"),
        ("skip replay", "local' = local + 1", "local' = local + 2"),
        ("use the peer base locally", "Shifted(boot.oldest),root", "Base,root"),
        ("match at the tip", "root,Shifted(c.matched.height)", "root,Tip"),
    )),
}


def edit(source, old, new):
    if source.count(old) != 1 or old == new:
        raise ValueError(f"Expected one distinct rule change at {old!r}")
    return source.replace(old, new)


def expected(code, output, invariant):
    lines = output.splitlines()
    if invariant is None:
        return (code == 0 and "Model checking completed. No error has been found." in lines
                and any(line.startswith('"ETNA ') for line in lines))
    return code == 12 and f"Error: Invariant {invariant} is violated." in lines


def probe(jar, module, scenario, invariant=None, change=None):
    with check.trace_run(jar, scenario, module, None) as (root, command):
        label = "baseline"
        if change is not None:
            label, old, new = change
            path = root / f"{module}.tla"
            path.write_text(edit(path.read_text(), old, new))
        result = subprocess.run(command, cwd=root, text=True, timeout=180,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if not expected(result.returncode, result.stdout, invariant):
        lines = [line for line in result.stdout.splitlines() if line.startswith("Error:")]
        detail = lines[0] if lines else result.stdout[-500:]
        raise SystemExit(f"{module} {label} expected {invariant or 'clean export'}, "
                         f"got exit {result.returncode}\n{detail}")
    if invariant is None:
        row, validate = BASELINES[module]
        validate(check.parse_traces(result.stdout, row))
    print(module, label, "->", invariant or "clean export", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--module", choices=SUITES)
    parser.add_argument("--exports-only", action="store_true",
                        help="check the complete input grids without changing any rules")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    for module in ([args.module] if args.module else SUITES):
        scenario, invariant, changes = SUITES[module]
        probe(jar, module, scenario)
        if args.exports_only:
            continue
        for change in changes:
            probe(jar, module, scenario, invariant, change)


if __name__ == "__main__":
    main()
