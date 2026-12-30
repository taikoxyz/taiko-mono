"""Check what a lander process observes before and after a recovery is replaced."""

import argparse
import shutil
from collections import namedtuple
from pathlib import Path
from tempfile import TemporaryDirectory

import recovery_reorg as recovery
import reference
from check import HERE, REVISION, ROOT, run, tlc
from client import stage
from devnet import build_test, images, run_case
from publication import parse

Row = namedtuple("Row", "prefix hold branch tip era nonce checkpoint generation auth runner")


def install_gate(path):
    # Pause one status reply after the CLI has already taken its L1 snapshot.
    source = path.read_text()
    before = "    let chain = chain.read().await;"
    if source.count(before) != 1 or "crate::gate(" in source:
        raise SystemExit("Unexpected lander test RPC")
    path.write_text(source.replace(before, """    if let Some(reply) = crate::gate(&request).await {
        return Json(reply);
    }
""" + before))


def build(client, pin):
    reference.prepare(client, pin)
    tests = client / "bin/client/tests"
    install_gate(tests / "support/lander.rs")
    # Only the test owner of the child can wait for its natural exit.
    with (tests / "support/process.rs").open("a") as out:
        out.write("""
impl Process {
    pub async fn exit(&mut self) -> Result<ExitStatus> {
        Ok(tokio::time::timeout(Duration::from_secs(15), self.child.wait()).await??)
    }
}
""")
    shutil.copyfile(HERE / "recovery_cli.rs", tests / "formal_recovery_cli.rs")
    return build_test(client, "taiko-client", "formal_recovery_cli")


def check(output, client, history, hold):
    observed = parse(output, (client / "bin/client").resolve(), Row)
    # Anvil has two descendants above its finalized tag. The last empty
    # block in each TLC plan changes none of these fields.
    expected = tuple(Row(r.prefix, hold, r.event, r.tip, r.era, r.nonce, r.checkpoint,
                         r.generation, r.auth, 0 if hold and r.event == 1 else r.runner)
                     for r in history[:2])
    if observed != [expected]:
        raise SystemExit(f"Unexpected lander process observations {observed}, expected {expected}")


def compare(client, executable, pins, model, *, traces):
    # These invalid URLs would fail CLI parsing if the child inherited
    # the test environment. The HTTP client's wildcard covers domain
    # names only, so name the devnet IP explicitly in both variables.
    env = {**pins, "LANDER_RAIKO2_URL": "invalid", "LANDER_SIGNER_URL": "invalid",
           "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1"}
    for prefix in (0, 2):
        history = model[prefix, 2, 0]
        for hold in (0, 1):
            output = run_case(client, executable, env, "poll_recovery", "ETNA_RECOVERY_CLI",
                              (prefix, hold), package="bin/client")
            check(output, client, history, hold)
            if traces:
                for line in output.splitlines():
                    if line.startswith(("ETNA ", "ETNA-CLI ")):
                        print(line, flush=True)


def sources():
    names = ("recovery_cli.py", "recovery_cli.rs", "recovery_reorg.py",
             recovery.MODULE + ".cfg", recovery.MODULE + ".tla")
    return {**reference.sources(), **{HERE / n: (HERE / n).read_bytes() for n in names}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("jar", type=Path)
    parser.add_argument("--revision", default=REVISION)
    parser.add_argument("--traces", action="store_true")
    args = parser.parse_args()
    pin = run(["git", "rev-parse", "--verify", "--end-of-options",
               args.revision + "^{commit}"], ROOT).strip()
    print(f"Etna lander CLI across recovery at {pin}", flush=True)
    start = sources()
    model = recovery.index(tlc(args.jar.resolve(strict=True), recovery.SCENARIO,
                               module=recovery.MODULE, row_type=recovery.Row))
    with TemporaryDirectory() as temp:
        client = stage(Path(temp), pin)
        pins = images(client, anvil="LANDER_ANVIL_IMAGE")
        executable = build(client, pin)
        compare(client, executable, pins, model, traces=args.traces)
    if sources() != start:
        raise SystemExit("Recovery process comparison inputs changed during the run")
    print("Lander CLI: four process controls over two existing recovery histories")


if __name__ == "__main__":
    main()
