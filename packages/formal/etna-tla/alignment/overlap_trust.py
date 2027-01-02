"""Compare a held full proof, a competing landing and an app restart on one network."""

import shutil
from collections import namedtuple

import proof_service
import proof_success
from check import HERE, run, tlc
from client import stage
from devnet import build_comet, build_test, images, run_case
from publication import parse
from restart import compare

MODULE = "OverlapTrustTrace"
DRIVEN = {(1, 1, 0), (2, 0, 0), (1, 0, 1), (2, 1, 1), (1, 0, 2), (2, 1, 2)}
NATIVE = {(1, 0, 0), (2, 1, 0), (1, 1, 1), (2, 0, 1), (1, 1, 2), (2, 0, 2)}
Row = namedtuple("Row", "cut early late event width included finalized parent sends rival head "
                        "online el trusted attempts outcome reverted")


def actions(logs):
    # Only rival height, restart timing and the point of competition are inputs.
    return sorted(logs)


def reestimate(rows):
    # Only the first local receipt can select the extra retry. A covering
    # rival invalidates the job even if the local transaction also reverts.
    cut, early, late = rows[0][:3]
    if (cut, late) != (1, 2):
        return False
    index = 3 + early  # proof, estimate, rival and possibly a restart
    if index >= len(rows) or rows[index].sends != 1 or rows[index].reverted not in (0, 1):
        raise SystemExit("Missing first local receipt")
    return bool(rows[index].reverted)


def schedule(rows, expected):
    if not rows:
        raise SystemExit("Empty overlap and restart history")
    key = rows[0][:3]
    if key not in expected or any(row[:3] != key for row in rows):
        raise SystemExit(f"Mixed or unexpected overlap schedule {key}")
    cut, early, late = key
    retry = [7] if late == 1 and cut == 2 else [9] * reestimate(rows)
    events = [1] + [8] * (late == 2) + [2] + [3] * early + retry + [4, 5] + [6] * (1 - early)
    if [row.event for row in rows] != events:
        raise SystemExit(f"Incomplete or reordered overlap history {key}")
    return key


def group(histories):
    paths = {key: {} for key in DRIVEN}
    for rows in histories:
        key = schedule(rows, DRIVEN)
        retry = reestimate(rows)
        if retry in paths[key]:
            raise SystemExit(f"Repeated overlap outcome for {key}")
        paths[key][retry] = rows
    for key, outcomes in paths.items():
        if outcomes.keys() != ({False, True} if (key[0], key[2]) == (1, 2) else {False}):
            raise SystemExit(f"Missing overlap outcome for {key}")
    return paths


def select(paths, actual):
    if actual.keys() != paths.keys():
        raise SystemExit("Missing overlap input")
    return {key: paths[key][reestimate(rows)] for key, rows in actual.items()}


def require_retry(driven, native):
    if not any(reestimate(rows) for rows in (*driven.values(), *native.values())):
        raise SystemExit("No mined revert led to a second gas estimate")


def index(histories, expected):
    logs = {}
    for rows in histories:
        key = schedule(rows, expected)
        if key in logs:
            raise SystemExit(f"Repeated overlap schedule {key}")
        logs[key] = rows
    if logs.keys() != expected:
        raise SystemExit(f"Missing overlap histories {expected - logs.keys()}")
    return logs


def controls(logs):
    yield from proof_service.controls(logs)
    for (cut, early, late), rows in logs.items():
        # Keep all subsequent rows consistent with the same mistaken decision.
        if cut == 1:
            yield tuple(r._replace(width=1) if r.event in (4, 5, 6) else r for r in rows)
            yield tuple(r._replace(parent=0) for r in rows)
            if reestimate(rows):
                # Preserve the retry observation but erase the second transaction.
                yield tuple(r._replace(sends=1, attempts=1) if r.event in (4, 5, 6)
                            else r for r in rows)
                # Moving all the app and EL fields together must not hide an
                # observation taken before or after the prefix was final.
                for checkpoint in (0, 2):
                    yield tuple(r._replace(finalized=checkpoint, head=checkpoint + 2,
                                           el=2 + r.online * checkpoint,
                                           trusted=r.online * checkpoint)
                                if r.event == 4 else r for r in rows)
        elif late == 2:
            yield tuple(r._replace(sends=0, reverted=0) for r in rows)
            yield tuple(r._replace(reverted=0) for r in rows)
        else:
            yield tuple(r if r.event < 4 else r._replace(sends=1) for r in rows)
            if late:
                yield tuple(r if r.event < 4 else r._replace(attempts=0) for r in rows)
        if early:
            yield tuple(r if r.event not in (3, 4, 9) else r._replace(trusted=cut) for r in rows)


def sources():
    paths = [HERE / file for file in ("overlap_trust.py", "overlap_trust.rs", "estimate.rs",
                                     "join_landing.rs", MODULE + ".tla", MODULE + ".cfg")]
    return {**proof_success.sources(), **{path: path.read_bytes() for path in paths}}


def observe(client, executable, pins, model=None):
    case = "native" if model is None else "driven"
    args = None if model is None else actions(model)
    output = run_case(client, executable, pins, f"success::overlap_trust::{case}",
                      "ETNA_TRUST_INPUTS", args, package="crates/lander")
    logs = parse(output, (client / "crates/lander").resolve(), Row)
    return index(logs, NATIVE if model is None else DRIVEN)


def estimate_dependencies(client):
    # Only the temporary lander tests need direct access to Tower. Use the
    # existing workspace dependency, keeping every locked package unchanged.
    manifest = client / "crates/lander/Cargo.toml"
    lock = client / "Cargo.lock"
    source, packages = manifest.read_text(), lock.read_text().split("[[package]]")
    marker = "[dev-dependencies]\n"
    entries = [entry for entry in packages if entry.startswith('\nname = "lander"\n')]
    towers = [entry for entry in packages if entry.startswith('\nname = "tower"\n')]
    pair = ' "tokio",\n "tracing",'
    if (source.count(marker) != 1 or len(entries) != 1 or len(towers) != 1
            or entries[0].count(pair) != 1 or ' "tower",' in entries[0]):
        raise SystemExit("Unknown lander test dependencies")
    i = packages.index(entries[0])
    packages[i] = entries[0].replace(pair, ' "tokio",\n "tower",\n "tracing",')
    dev = ('tower = { workspace = true }\n'
           'alloy = { workspace = true, features = ["rpc-client", "json-rpc", "transports"] }\n')
    manifest.write_text(source.replace(marker, marker + dev))
    lock.write_text("[[package]]".join(packages))


def stage_race(client, pin):
    tests = proof_success.stage_native(client, pin)
    estimate_dependencies(client)
    for name in ("overlap_trust.rs", "join_landing.rs", "estimate.rs"):
        shutil.copyfile(HERE / name, tests / "formal" / name)
    with (tests / "formal/proof_success.rs").open("a") as out:
        out.write('\n#[path = "overlap_trust.rs"]\nmod overlap_trust;\n')
    target = tests / "formal_trust.rs"
    (tests / "formal_service.rs").rename(target)
    with target.open("a") as out:
        out.write('\nuse support as contracts_support;\n#[path = "formal/join_landing.rs"]\n'
                  'mod join_landing;\n')
    return target


def build_race(client, target):
    build_comet(client)
    executable = build_test(client, "lander", target)
    for name in ("estimate::holds_one_successful_estimate",
                 "estimate::only_first_quote_gets_margin",
                 "estimate::requires_matching_covered_estimate_without_submission",
                 "distinguishes_covered_range_from_other_reverts",
                 "requires_propagated_gas_exhaustion"):
        test = f"success::overlap_trust::{name}"
        if "1 passed" not in run([executable, "--exact", test], client):
            raise SystemExit(f"Missing landing check {test}")
    return executable


def build_peer(client, pin, name):
    filename = {"same_block": "formal_block.rs", "pending": "formal_pending.rs"}[name]
    target = stage_race(client, pin)
    dest = target.parent / "formal"
    shutil.copyfile(HERE / f"{name}.rs", dest / f"{name}.rs")
    with (dest / "overlap_trust.rs").open("a") as out:
        out.write(f'\n#[path = "{name}.rs"]\nmod {name};\n')
    target = target.rename(target.with_name(filename))
    return build_race(client, target.stem)


def build(client, pin):
    target = stage_race(client, pin)
    return build_race(client, target.stem)


def verify(jar, work, pin, binaries, traces):
    start = sources()
    model = group(tlc(jar, "Backpressure", module=MODULE, row_type=Row))
    client = stage(work, pin)
    pins = images(client, anvil="LANDER_ANVIL_IMAGE")
    pins.update(proof_success.worker_bins(binaries))
    executable = build(client, pin)
    native = observe(client, executable, pins)
    driven = observe(client, executable, pins, model)
    if sources() != start:
        raise SystemExit("Overlap and restart inputs changed during the run")
    require_retry(driven, native)
    compare(jar, "Backpressure", MODULE, Row, select(model, driven), driven, native, controls,
            traces, peer="native Raiko2, Inbox and restarted app", control_batch=128)


if __name__ == "__main__":
    proof_success.main(verify, __doc__)
