"""Check first-attempt success behind a prefix with a controlled local gas estimate."""

import re
from pathlib import Path

import overlap_trust
import proof_success
import same_block
from client import stage
from devnet import images, run_case
from publication import parse
from restart import check_recorded


def check_quotes(output, *, require_gas=False):
    """Pair each Rust history with one adjusted estimate in the same test run."""
    pending = None
    used = None
    for line in output.splitlines():
        if line.startswith("ETNA-QUOTE"):
            match = re.fullmatch(r"ETNA-QUOTE ([0-9]{1,20}) ([0-9]{1,20})", line)
            if not match or pending is not None:
                raise SystemExit("Malformed or duplicate local gas estimate")
            original, offered = map(int, match.groups())
            if not (0 < original < offered < 2**64 and offered == original + original // 8):
                raise SystemExit("Unexpected local gas estimate margin")
            pending = offered
        elif require_gas and line.startswith("ETNA-GAS"):
            match = re.fullmatch(r"ETNA-GAS ([0-9]{1,20}) ([0-9]{1,20}) 1", line)
            if not match or used is not None:
                raise SystemExit("Expected one successful local receipt")
            signed, used = map(int, match.groups())
            if pending != signed or not 0 < used <= signed:
                raise SystemExit("Receipt does not match the adjusted estimate")
        elif line.startswith("ETNA "):
            if pending is None:
                raise SystemExit("Missing local gas estimate")
            if require_gas and used is None:
                raise SystemExit("Missing local gas receipt")
            pending = used = None
    if pending is not None:
        raise SystemExit("Local gas estimate without a history")


def decode(output, workspace, projection):
    histories = parse(output, workspace, projection.Row)
    check_quotes(output)
    # The unmodified projections allow a mined revert and a successful retry.
    # Require the other branch here, even though both end at the same tip.
    cases = {(1, 1)} if projection is same_block else {(1, 0, 2), (1, 1, 2)}
    logs = projection.index(histories, cases)
    for rows in logs.values():
        if projection is same_block:
            first_try = rows[-1].local == rows[-1].rival == rows[-1].nonce == 1
        else:
            first_try = rows[-1].sends == 1 and rows[-1].reverted == 0
        if not first_try:
            raise SystemExit("Expected the first local transaction to settle after the rival")
    return logs


def check(jar, projection, logs, traces):
    rejected = check_recorded(jar, "Backpressure", projection.MODULE, projection.Row,
                              logs, projection.controls, control_batch=100)
    count = "1 history" if len(logs) == 1 else f"{len(logs)} histories"
    print(f"{projection.MODULE} controlled estimate -> TLC: {count}, "
          f"{sum(map(len, logs.values()))} observations, {rejected} negative controls rejected")
    if traces:
        print(projection.MODULE, *projection.Row._fields)
        for rows in logs.values():
            for row in rows:
                print(" ", *row)


def sources():
    script = Path(__file__)
    return {**same_block.sources(), script: script.read_bytes()}


def verify(jar, work, pin, binaries, traces):
    before = sources()
    client = stage(work, pin)
    pins = images(client, anvil="LANDER_ANVIL_IMAGE")
    pins.update(proof_success.worker_bins(binaries))
    executable = same_block.build(client, pin)
    for projection, case, variable in (
        (same_block, "same_block::margin", "ETNA_BLOCK_INPUTS"),
        (overlap_trust, "margin", "ETNA_TRUST_INPUTS"),
    ):
        output = run_case(client, executable, pins, f"success::overlap_trust::{case}",
                          variable, package="crates/lander")
        logs = decode(output, (client / "crates/lander").resolve(), projection)
        if traces:
            for line in output.splitlines():
                if line.startswith("ETNA-QUOTE "):
                    print(line)
        check(jar, projection, logs, traces)
    if sources() != before:
        raise SystemExit("Estimate inputs changed during the run")


if __name__ == "__main__":
    proof_success.main(verify, __doc__)
