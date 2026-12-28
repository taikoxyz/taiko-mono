"""Check that specific ordering errors in temporary TLA+ copies trip the intended invariants."""

import argparse
import subprocess
from pathlib import Path

import check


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
    print(module, label, "->", invariant or "clean export", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--module", choices=SUITES)
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    for module in ([args.module] if args.module else SUITES):
        scenario, invariant, changes = SUITES[module]
        probe(jar, module, scenario)
        for change in changes:
            probe(jar, module, scenario, invariant, change)


if __name__ == "__main__":
    main()
