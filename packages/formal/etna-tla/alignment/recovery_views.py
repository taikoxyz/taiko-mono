"""Compare validators with unequal finalized reads of one canonical L1 during consensus."""

import json
import os
import re
import shutil
from collections import namedtuple

from check import HERE, run, tlc
from devnet import run_case
from publication import parse
import recovery_joint as joint
from recovery_rollover import options
from restart import compare
from wait import index as index_inputs

MODULE = "RecoveryViewsTrace"
SCENARIO = "RecoveryViews"
Row = namedtuple("Row", "laggers staged interrupt step phase checkpoint view_a view_b tip stored "
                        "app anchor latest safe finalized b_app stalled confirmed voters info")
NATIVE = {
    (count, staged, interrupt): f"views::{prefix}{peers}_{path}"
    for count, peers in enumerate(("one", "two"), 1)
    for staged, path in enumerate(("jump", "staged"))
    for interrupt, prefix in enumerate(("", "restart_"))
}
FIXTURES = {
    "recovery_view_rpc.rs": "test-harness/src/formal_view_rpc.rs",
    "recovery_views.rs": "lander/tests/support/formal_views.rs",
    "recovery_view_branch.rs": "lander/tests/support/formal_view_branch.rs",
    "recovery_view_replay.rs": "lander/tests/support/formal_view_replay.rs",
    "recovery_view_votes.rs": "lander/tests/support/formal_view_votes.rs",
}
VOTES = ("testdata/view_votes.go", "testdata/view_votes_test.go")


def index(histories):
    logs = index_inputs(histories, set(NATIVE), inputs=lambda row: row[:3])
    for plan, rows in logs.items():
        laggers, staged, interrupt = plan
        if tuple(row.step for row in rows) != tuple(range(5 + laggers + staged + 2*interrupt)):
            raise SystemExit(f"Incomplete view history for {plan}")
    return logs


def controls(logs):
    return joint.controls(logs, Row._fields[3:])


def install(client):
    crates = client / "crates"
    for target in FIXTURES.values():
        if (crates / target).exists():
            raise SystemExit(f"Fixture path already in use at {target}")
    for source, target in FIXTURES.items():
        shutil.copyfile(HERE / source, crates / target)
    with (crates / "test-harness/src/lib.rs").open("a") as out:
        out.write("\npub mod formal_view_rpc;\n")
    with (crates / "lander/tests/formal_joint.rs").open("a") as out:
        out.write('\n#[path = "support/formal_views.rs"]\nmod views;\n')


def setup(client):
    install(client)
    decoder = client / "tools/etna-comet/cmd/formal-view-votes"
    decoder.mkdir(parents=True)
    for source in VOTES:
        shutil.copyfile(HERE / source, decoder / (HERE / source).name)
    (client / "target").mkdir(exist_ok=True)
    env = {**os.environ, "GOWORK": "off", "GOPROXY": "off"}
    run(["go", "test", "-mod=readonly", "-buildvcs=false", "-count=1", "."], decoder, env=env)
    run(["go", "build", "-mod=readonly", "-buildvcs=false", "-o",
         client / "target/formal-view-votes", "."], decoder, env=env)


def sources():
    files = ("recovery_views.py", *FIXTURES, *VOTES, MODULE + ".cfg", MODULE + ".tla")
    return {**joint.sources(), **{file: (HERE / file).read_bytes() for file in files}}


def block_id(value):
    """Use the same proposal identity as CometBFT's VoteSet. An empty tuple is a signed nil."""
    digest, parts = value["hash"], value["parts"]
    total, root = parts["total"], parts["hash"]
    if type(total) is not int:
        raise ValueError("invalid part count")
    if (digest, total, root) == ("", 0, ""):
        return ()
    if not (0 < total < 1 << 32 and all(re.fullmatch("[A-F0-9]{64}", h) for h in (digest, root))):
        raise ValueError("incomplete block ID")
    return digest, total, root


def ballots(output, actor, laggers, *, heavy=None, fallback11=None):
    """Match each version of a commit to local WAL votes, in A/B/C/D order."""
    # A and B each have one unit in both candidate sets. C and D have
    # four of six (exactly two thirds) or five of seven between them.
    if fallback11 is not None:
        if type(fallback11) is not bool or type(heavy) is not int or heavy != 3 or laggers != 0:
            raise SystemExit("Expected candidate power through 10 before delaying A at 11")
    elif heavy is not None and (type(heavy) is not int or heavy not in (2, 3) or laggers != 2):
        raise SystemExit("Expected a candidate schedule with both readers delayed")

    def quorum(h, bits):
        fallback = heavy is None or (h == 11 and fallback11)
        power = (1, 1, 1, 1) if fallback else (1, 1, 2, heavy)
        return 3 * sum(w for i, w in enumerate(power) if bits & (1 << i)) > 2 * sum(power)

    lines = [s.removeprefix("ETNA-BALLOTS ") for s in output.splitlines()
             if s.startswith("ETNA-BALLOTS ")]
    try:
        raw, = lines
        data = json.loads(raw)
        wait, decisions, wal = data["wait"], data["decisions"], data["wal"]
        if len(wal) != 4 or [d[0] for d in decisions] != [9, 10, 11]:
            raise ValueError("incomplete set of validators or commits")
        signed, late = {}, []
        for bit, i in enumerate((actor, 3-actor, 0, 3)):
            for h, r, kind, block, after in wal[i]:
                slot = (h, r, kind, bit)
                if (any(type(v) is not int for v in (h, r, after)) or
                        slot in signed or h not in (9, 10, 11) or r < 0 or after not in (h-1, h) or
                        kind not in ("prevote", "precommit")):
                    raise ValueError(f"invalid or repeated vote {slot}")
                signed[slot] = block_id(block)
                if after == h:
                    late.append((h, r, kind, "ABCD"[bit]))

        def mask(h, r, kind, block):
            return sum(1 << i for i in range(4) if signed.get((h, r, kind, i)) == block)

        if fallback11 or (laggers == 2 and heavy != 3):
            # At 9 two delayed readers vote nil. At 11 B has stopped and only A lags.
            height, peers, missing = (11, 3, 1) if fallback11 else (9, 4, 3)
            before, after = wait
            if (len(before) != peers or len(after) != peers or
                    any(type(r) is not int or r < 0 for r in (*before, *after))):
                raise ValueError("missing peer rounds")
            # A vote strictly between these bounds is inside every peer's
            # observation interval, even when one peer changes rounds later.
            lo, hi = max(before), min(after)
            split = sorted(r for (h, r, kind, bit), block in signed.items()
                           if h == height and kind == "prevote" and bit == 2 and lo < r < hi and
                           block and mask(h, r, kind, block) == 12 and mask(h, r, kind, ()) == missing)
            if not split or not lo + 4 < hi <= decisions[height-9][1]:
                raise ValueError(f"no signed split before release at {height} in {wait}")
            print(f"H{height} split rounds {split} between peer rounds {before} and {after}", flush=True)
        elif wait is not None:
            raise ValueError("unexpected stalled round")

        observed = {}
        for h, r, block, seen, carried in decisions:
            block = block_id(block)
            yes = mask(h, r, "prevote", block)
            nil = mask(h, r, "prevote", ())
            signed_block = mask(h, r, "precommit", block)
            if (type(h) is not int or type(r) is not int or not block or
                    any(type(m) is not int or not 0 < m < 16 or not quorum(h, m) or
                        m & ~signed_block for m in (seen, carried))):
                raise ValueError(f"commit without matching WAL quorum at {h}")
            # A can join the round at 10 after C has already saved its commit.
            if heavy is None:
                if h == 9 and yes != 14 or h == 10 and (yes & 14 != 14 or seen != 14) or (
                        h == 11 and (yes, seen, carried) != (13, 13, 13)):
                    raise ValueError(f"unexpected G1 votes at {h}, masks {yes}, {seen}, {carried}")
            elif (not quorum(h, yes) or
                  fallback11 is None and h == 9 and yes != (12 if heavy == 3 else 14) or
                  fallback11 is not None and h == 11 and yes != (13 if fallback11 else 12) or
                  h == 11 and (yes | signed_block) & 2):
                raise ValueError(f"unexpected votes at {h}, masks {yes}, {seen}, {carried}")
            observed[h] = r, yes, nil, signed_block, seen, carried
        if late:
            print(f"Votes recorded after the same height's end marker {late}", flush=True)
        return observed
    except (IndexError, KeyError, TypeError, ValueError) as exc:
        raise SystemExit(f"Invalid validator evidence: {exc}") from exc


def observe(client, executable, pins, plan, *, driven=False):
    name = "views::driven" if driven else NATIVE[plan]
    choice = list(plan) if driven else None
    output = run_case(client, executable, pins, name, "ETNA_JOINT_INPUTS", choice,
                      package="crates/lander")
    return history(output, client, name, plan, driven)


def history(output, client, name, plan, driven):
    logs = parse(output, (client / "crates/lander").resolve(), Row)
    if len(logs) != 1 or not logs[0] or logs[0][0][:3] != plan:
        raise SystemExit(f"Expected one view history with inputs {plan}")
    actor = 3-plan[0] if driven else plan[0]
    joint.check_roles(output, actor)
    evidence = ballots(output, actor, plan[0])
    print(f"{name} {plan}, A={actor} B={3-actor}, "
          f"(round, yes, nil, precommit, seen, carried) {evidence}", flush=True)
    return logs[0]


def main():
    jar, revision, traces = options(__doc__)
    print(f"Etna G1 delayed L1 finality at {revision}", flush=True)
    start = sources()
    model = index(tlc(jar, SCENARIO, module=MODULE, row_type=Row))
    with joint.network(revision, extend=setup) as args:
        client, executable, _ = args
        for case in ("views::observed_wait", "views::replay::handshake_order"):
            if "1 passed" not in run([executable, "--exact", case], client):
                raise SystemExit(f"Missing view check {case}")
        native = index(observe(*args, plan) for plan in NATIVE)
        driven = index(observe(*args, plan, driven=True) for plan in sorted(model))
    if sources() != start:
        raise SystemExit("Finality view inputs changed during the run")
    compare(jar, SCENARIO, MODULE, Row, model, driven, native, controls, traces,
            peer="G1 validators with unequal finalized L1 views",
            control_batch=256, control_key=lambda rows: rows[0][:3])


if __name__ == "__main__":
    main()
