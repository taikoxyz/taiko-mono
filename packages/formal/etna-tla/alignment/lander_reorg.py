"""Switch the observed Inbox branch during proof, after estimation or after a receipt."""

import argparse
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import reference
from check import HERE, REVISION, ROOT, changed, run, tlc
from client import stage
from devnet import images, run_case
from estimate_margin import check_quotes
from publication import parse
from restart import compare
from wait import index as by_input

MODULE = "LanderReorgTrace"
SCENARIO = "Backpressure"
GRID = {(t, b) for t in range(3) for b in range(6)}
NATIVE = {(t, b) for t, b in GRID if (t + b) % 2}
DRIVEN = GRID - NATIVE
# Only the quote made before the switch to 0 -> 2 -> 3 can still land
# with a new interior cut check. Allow either outcome for its first limit.
CROSSING = (1, 3)
PAUSED = {(t, b) for t in range(3) for b in (2, 3)}
Row = namedtuple("Row", "timing path event poll p h proofs attempts estimates missing sends "
                        "receipt outcome tip records parent nonce paid")


def exhausted(rows):
    return any(r.event == 4 and r.poll == 1 and r.receipt == 5 for r in rows)


def index(histories, expected=GRID):
    logs = by_input(histories, expected, inputs=lambda row: row[:2])
    for key, rows in logs.items():
        timing, path = key
        order = {0: [1, 3, 4], 1: [1, 2, 3, 4], 2: [1, 4, 3]}[timing]
        if key == (1, 2) or exhausted(rows):
            order.append(4)  # The next poll must use the already proved job.
        if path in (0, 2) or (timing == 2 and path in (1, 3)):
            order.extend([1, 4])
        order.append(4)
        if [r.event for r in rows] != order or (exhausted(rows) and key != CROSSING):
            raise SystemExit(f"Incomplete or reordered landing after reorg for {key}")
        step = 1
        for i, row in enumerate(rows):
            if (row.poll != step or (row.outcome == 1) != (i == len(rows)-1)
                    or (row.event != 4 and (row.outcome or row.receipt))):
                raise SystemExit(f"Incorrect runner step after reorg for {key}")
            if row.event == (3 if timing == 2 and step == 1 else 4):
                step += 1
    return logs


def group(histories):
    ordinary, failures = [], []
    for rows in histories:
        (failures if exhausted(rows) else ordinary).append(rows)
    paths = {k: {False: rows} for k, rows in index(ordinary).items()}
    paths[CROSSING][True] = index(failures, {CROSSING})[CROSSING]
    return paths


def select(paths, driven):
    if driven.keys() != DRIVEN:
        raise SystemExit("Missing driven lander reorg inputs")
    return {k: paths[k][exhausted(rows)] for k, rows in driven.items()}


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            yield rows[:i] + rows[i+1:]
            for field in Row._fields[3:]:
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
        if rows[0].timing == 2:
            # Count the orphaned payment against the caller on the new branch.
            yield tuple(r if i < 2 else r._replace(nonce=r.nonce+1, paid=1) for i, r in enumerate(rows))
        if rows[0].path in (2, 3):
            # Keep the cut at three, change only the presence of the earlier record.
            i = next(i for i, r in enumerate(rows) if r.event == 3)
            yield changed(rows, i, records=rows[i].records ^ 2)


def observe(client, executable, pins, model=None, *, traces=False):
    native = model is None
    if not native and model.keys() != GRID:
        raise SystemExit("Missing L1 branch inputs")
    case = "lander_reorg::native" if native else "lander_reorg::driven"
    inputs = None if native else sorted(DRIVEN.intersection(model))
    output = run_case(client, executable, pins, case, "ETNA_LANDER_REORG_INPUTS", inputs,
                      package="crates/lander")
    if traces:
        for line in output.splitlines():
            if line.startswith(("ETNA ", "ETNA-GAS ")):
                print(case, line, flush=True)
    return index(parse(output, (client / "crates/lander").resolve(), Row),
                 NATIVE if native else DRIVEN)


def check_margin(output, workspace, model):
    cases = {(1, 2), CROSSING}
    logs = index(parse(output, workspace, Row), cases)
    check_quotes(output)
    for key, rows in logs.items():
        if rows != model[key][False]:
            raise SystemExit(f"Unexpected landing with the controlled quote for {key}")
    return logs


def check_pause(output, workspace, model):
    logs = index(parse(output, workspace, Row), PAUSED)
    # Pause should be invisible to the landing transitions. Check that
    # both flags actually stayed on and that SignalService kept up.
    expected = []
    for key, rows in logs.items():
        if rows != model[key][exhausted(rows)]:
            raise SystemExit(f"Unexpected landing during pause for {key}")
        for r in rows:
            expected.append(f"ETNA-PAUSE {r.timing} {r.path} {r.event} {r.poll} 1 1 {r.records}")
    if [line for line in output.splitlines() if line.startswith("ETNA-PAUSE")] != expected:
        raise SystemExit("Pause or SignalService observations do not match the landing history")
    return logs


def sources():
    names = ("lander_reorg.py", "lander_reorg.rs", "three_evidence.rs", MODULE + ".cfg", MODULE + ".tla")
    return {**reference.sources(), **{HERE / n: (HERE / n).read_bytes() for n in names}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna lander after L1 branch replacement at {pin}", flush=True)
    start = sources()
    model = group(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = reference.build(client, pin, extra=("three_evidence", "lander_reorg"),
                                     checks=("three_evidence::checks_checkpoint_pins",
                                             "three_evidence::checks_record_identity",
                                             "three_evidence::checks_signal_record"))
        native = observe(client, executable, pins, traces=args.traces)
        driven = observe(client, executable, pins, model, traces=args.traces)
        output = run_case(client, executable, pins, "lander_reorg::margin", "ETNA_LANDER_REORG_INPUTS",
                          package="crates/lander")
        if args.traces:
            for line in output.splitlines():
                if line.startswith(("ETNA-QUOTE ", "ETNA ", "ETNA-GAS ")):
                    print("lander_reorg::margin", line, flush=True)
        extra = check_margin(output, (client / "crates/lander").resolve(), model)
        print(f"Controlled quote: {len(extra)} histories, {sum(map(len, extra.values()))} observations")
        output = run_case(client, executable, pins, "lander_reorg::paused", "ETNA_LANDER_REORG_INPUTS",
                          package="crates/lander")
        if args.traces:
            for line in output.splitlines():
                if line.startswith(("ETNA-PAUSE ", "ETNA ", "ETNA-GAS ")):
                    print("lander_reorg::paused", line, flush=True)
        paused = check_pause(output, (client / "crates/lander").resolve(), model)
        print(f"Paused proxies: {len(paused)} histories, {sum(map(len, paused.values()))} observations")
    compare(jar, SCENARIO, MODULE, Row, select(model, driven), driven,
            native, controls, False, peer="lander across reorg", control_batch=52,
            control_key=lambda t: t[0][:2])
    if sources() != start:
        raise SystemExit("Lander branch comparison inputs changed during the run")


if __name__ == "__main__":
    main()
