"""Check full-range publication and lander retries against the staged Rust runner."""

import argparse
import json
import os
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

from check import HERE, REVISION, ROOT, changed, run, tlc
from client import index, stage
from restart import compare, typed

Row = namedtuple("Row", "mode step finalized before during reply start at_send reads proofs sends "
                        "p h blocks txs blobs cuts reference held result end start_l1 job_l1 end_l1")
SCHEDULES = {(case, 1, 2) for case in range(1, 13) if case != 6} | {(6, 1, 2, 3)}


def actions(model):
    # Leave the starting checkpoint, cached job, bytes and outcomes to Runner::step.
    return [[row[:6] for row in model[key]] for key in sorted(model)]


def observations(output, workspace):
    lines = output.splitlines()
    markers = [line for line in lines if line.startswith("ETNA-WORKSPACE ")]
    if markers != [f"ETNA-WORKSPACE {workspace}"]:
        raise SystemExit("Lander test binary does not identify the staged workspace")
    results = [line for line in lines if line.startswith("test result:")]
    if len(results) != 1 or not results[0].startswith("test result: ok. 1 passed; 0 failed; 0 ignored;"):
        raise SystemExit("Expected exactly one successful lander replay")
    try:
        return [json.loads(line.removeprefix("ETNA "))
                for line in lines if line.startswith("ETNA ")]
    except (ValueError, TypeError) as error:
        raise SystemExit(f"Malformed lander observation: {error}") from error


def parse(output, workspace, row_type=Row):
    try:
        return [typed(rows, row_type) for rows in observations(output, workspace)]
    except TypeError as error:
        raise SystemExit(f"Malformed lander observation: {error}") from error


def provider_options(client):
    src = client / "crates/lander/src"
    errors = [line.strip() for line in (src / "proof.rs").read_text().splitlines()
              if line.strip().startswith("ResourceLimit")]
    fields = [line.strip() for line in (src / "raiko2.rs").read_text().splitlines()]
    sgx = [line for line in fields if line.startswith("pub sgx_only:")]
    tls = [line for line in fields if line.startswith("pub tls:")]
    if errors == ["ResourceLimit,"] and not sgx and not tls:
        return False, False
    if (errors == ["ResourceLimit(String),"] and sgx == ["pub sgx_only: bool,"]
            and tls in ([], ["pub tls: Option<TlsFiles>,"])):
        return True, bool(tls)
    raise SystemExit("Unrecognized lander proof interface")


def provider_fixture(client, name):
    # Only adapt test initializers in the temporary archive. The worker runs
    # one SGX task and the paired fixture selects its own task set per case.
    dual, tls = provider_options(client)
    if name == "proof_pair.rs" and not dual:
        raise SystemExit("Lander predates paired proof requests")
    text = (HERE / name).read_text()
    if not dual:
        return text
    changes = {
        "publication.rs": [('ProofError::ResourceLimit', 'ProofError::ResourceLimit("too large".into())')],
        "proof_service.rs": [("ProofError::ResourceLimit", "ProofError::ResourceLimit(_)")],
        "proof_pair.rs": [],
    }[name]
    if name == "proof_service.rs" or (name == "proof_pair.rs" and tls):
        options = ["api_key: None,"]
        if tls:
            options.append("tls: None,")
        if name == "proof_service.rs":
            options.append("sgx_only: true,")
        changes.append((options[0], "\n        ".join(options)))
    for old, new in changes:
        if text.count(old) != 1:
            raise SystemExit(f"Unrecognized {name} fixture at {old}")
        text = text.replace(old, new)
    return text


def lander(client, test, inputs):
    env = dict(os.environ)
    env.setdefault("CARGO_PROFILE_TEST_DEBUG", "0")
    env.setdefault("CARGO_INCREMENTAL", "0")
    env.pop("RUST_TEST_NOCAPTURE", None)
    if test == "proof_pair":
        # The pinned HTTP client matches "*" against domains only. Its IP
        # matcher needs the actual address of the loopback fixture.
        env["NO_PROXY"] = env["no_proxy"] = "127.0.0.1"
    if inputs is None:
        env.pop("ETNA_LANDER_CASES", None)
    else:
        env["ETNA_LANDER_CASES"] = json.dumps(inputs)
    return run(
        ["cargo", "test", "--offline", "--locked", "-p", "lander", "--lib",
         f"runner::tests::{test}::replay", "--", "--exact", "--ignored", "--show-output"],
        client, timeout=1200, env=env,
    )


def observe(client, model=None):
    output = lander(client, "publication", None if model is None else actions(model))
    return index(parse(output, (client / "crates/lander").resolve()), SCHEDULES)


def controls(logs):
    for rows in logs.values():
        for i, row in enumerate(rows):
            for field in ("start", "at_send", "proofs", "sends", "held", "result", "end",
                          "start_l1", "job_l1", "end_l1"):
                yield changed(rows, i, **{field: getattr(row, field) ^ 1})
            yield changed(rows, i, reads=0 if row.reads else 10)
            if row.blocks:
                for field in ("p", "h", "blocks", "txs", "blobs", "cuts", "reference"):
                    yield changed(rows, i, **{field: getattr(row, field) ^ 1})
            # A self-consistent suffix still drops the prefix of a job in flight.
            if row.p < row.at_send < row.h:
                n = row.h - row.at_send
                yield changed(rows, i, p=row.at_send, blocks=n, txs=2 * n,
                              blobs=1 if n <= 7 else 2, cuts=n - 1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION, help="local Git revision of both packages")
    parser.add_argument("--traces", action="store_true", help="print native observations")
    args = parser.parse_args()
    jar = args.jar.resolve(strict=True)
    revision = run(["git", "rev-parse", "--verify", "--end-of-options",
                    args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna lander publication at {revision}", flush=True)
    model = index(tlc(jar, "Publication", module="PublicationTrace", row_type=Row), SCHEDULES)
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), revision)
        tests = client / "crates/lander/src/runner/tests"
        tests.mkdir(exist_ok=True)
        (tests / "publication.rs").write_text(provider_fixture(client, "publication.rs"))
        with tests.with_suffix(".rs").open("a") as out:
            out.write("\nmod publication;\n")
        native = observe(client)
        driven = observe(client, model)
    compare(jar, "Publication", "PublicationTrace", Row, model, driven, native, controls,
            args.traces, peer="lander", control_batch=100)


if __name__ == "__main__":
    main()
