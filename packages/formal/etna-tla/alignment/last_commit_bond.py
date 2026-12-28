"""Feed each verified successor header into the pinned block-start handler."""

import json
import os
from collections import namedtuple

import successor
from bond import forge_rows
from check import changed, protocol, run, tlc
from restart import compare


Row = namedtuple("Row", "mode power route delivery step bit count held eff paid word "
                 "snapshot full total weight")
HEIGHTS = (42, 43, 44, 127, 128)
TESTS = {f"test_policy{mode}()": mode for mode in range(1, 5)}
SCHEDULES = {(mode, *key) for mode in TESTS.values() for key in successor.INPUTS}


def inputs(headers):
    if headers.keys() != successor.INPUTS:
        raise SystemExit("Expected the complete set of successor schedules")
    result = []
    for key, trace in sorted(headers.items()):
        if not trace:
            raise SystemExit(f"Missing successor header for {key}")
        last = trace[-1]
        if (any(type(x) is not int for x in last) or last[:3] != key or last.event != 8
                or (last.a_applied, last.b_applied) != (43, 43)
                or last.embedded not in (1, 2, 3) or last.miss != int(last.embedded != 2)):
            raise SystemExit(f"Invalid committed successor header for {key}: {last}")
        # Transfer the observed header bit without recomputing it from either saved commit.
        result.append((*key, last.miss))
    return result


def index(policies, data):
    result = {}
    for rows in policies:
        if len(rows) != len(data) * len(HEIGHTS):
            raise SystemExit("Incomplete or extra block-start rows")
        mode = rows[0].mode
        for i, (power, route, delivery, bit) in enumerate(data):
            key = (mode, power, route, delivery)
            if key in result:
                raise SystemExit(f"Duplicate block-start schedule {key}")
            part = rows[i * len(HEIGHTS):(i + 1) * len(HEIGHTS)]
            for row, height in zip(part, HEIGHTS, strict=True):
                if (row[:4] != key or row.step != height or row.bit != (bit if height == 43 else 0)
                        or row.held not in (0, 1)):
                    raise SystemExit(f"Invalid block-start observation for {key} at {height}: {row}")
            result[key] = part
    if result.keys() != SCHEDULES:
        raise SystemExit("Missing or extra block-start schedules")
    return result


def forge(work, headers):
    data = inputs(headers)
    env = {**os.environ, "FOUNDRY_PROFILE": "default", "FOUNDRY_FFI": "false",
           "FOUNDRY_SRC": "alignment", "FOUNDRY_TEST": "alignment",
           "ETNA_PARENT_COMMITS": ",".join(str(x) for row in data for x in row)}
    output = run(["forge", "test", "--offline", "-vv", "--json",
                  "--match-contract", "^LastCommitBondTraceTest$"], work, env=env, timeout=300)
    suite = json.loads(output)["alignment/LastCommitBondTrace.t.sol:LastCommitBondTraceTest"]
    return index(forge_rows(suite["test_results"], TESTS, "PARENT", Row), data)


def controls(logs):
    bad = []
    for trace in logs.values():
        initial, hit, after, before, full = trace
        bad.extend([
            trace[:1] + trace[2:],
            changed(trace, 0, word=0),
            changed(trace, 1, bit=1 - hit.bit),
            changed(trace, 1, count=1 - hit.count),
            changed(trace, 1, word=1 - hit.word, held=1 - hit.held),
            changed(trace, 2, count=1),
            changed(trace, 3, full=before.step),
            changed(trace, 4, full=initial.full),
            changed(trace, 4, total=full.total + 1),
            changed(trace, 4, weight=1 - full.weight),
        ])
        # A false debit or a missing payment can still conserve the balance.
        wrong = 0 if hit.paid else initial.eff // 10
        bad.append(changed(trace, 1, paid=wrong, eff=initial.eff - wrong))
        if before.total != full.total:
            bad.append(changed(trace, 3, total=full.total, weight=full.weight))
    return bad


def verify(jar, revision, driven_headers, native_headers, traces):
    module = "LastCommitBondTrace"
    paths = tlc(jar, "ProposalWait", module=module, row_type=Row)
    model = {trace[0][:4]: trace for trace in paths}
    if model.keys() != SCHEDULES or len(model) != len(paths):
        raise SystemExit("Expected one block-start trace per policy and schedule")
    with protocol(revision, module + ".t.sol") as work:
        driven = forge(work, driven_headers)
        native = forge(work, native_headers)
    compare(jar, "ProposalWait", module, Row, model, driven, native, controls, traces,
            peer="ABCI/EtnaStaking")
