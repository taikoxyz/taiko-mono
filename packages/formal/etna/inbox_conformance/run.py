#!/usr/bin/env python3
"""Run the pinned synthetic Inbox fixture in a disposable offline namespace."""

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import sys
import tempfile

HERE = Path(__file__).resolve().parent
SUITE = "test/InboxConformance.t.sol:InboxConformance"
CASES = (
    "testOverlapPreservesStatement()",
    "testFrontierIdentity()",
    "testRecoveryCoordinatesAndOrigin()",
    "testRecoveryListAndRulesAtomicity()",
    "testCheckpointFailureRollsBackLanding()",
)
SPEC_SHA = "0d7557ac484ac267c987c1b2ea2ff975653c97c1c9af926edd59b541a50c9c8e"


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def copy_checked(source, dest, expected):
    data = source.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError(f"input digest mismatch: {source}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON field: {key}")
        result[key] = value
    return result


def check_results(raw, code):
    if code:
        raise ValueError(f"Foundry exit code {code}")
    payload = json.loads(raw, object_pairs_hook=unique)
    if not isinstance(payload, dict) or set(payload) != {SUITE}:
        raise ValueError("unexpected Foundry suite")
    suite = payload[SUITE]
    if not isinstance(suite, dict) or not isinstance(suite.get("test_results"), dict):
        raise ValueError("invalid Foundry suite result")
    cases = suite["test_results"]
    if set(cases) != set(CASES):
        raise ValueError(f"unexpected Foundry inventory: {sorted(cases)}")
    for case, outcome in cases.items():
        if not isinstance(outcome, dict) or outcome.get("status") != "Success" or outcome.get("reason") is not None:
            raise ValueError(f"unsuccessful Foundry case: {case}")
    return sorted(cases)


def execute(args, out, receipt):
    inputs = out / "inputs"
    project = inputs / "project"
    project.mkdir(parents=True)
    for name in ("sources.json", "run.py"):
        shutil.copyfile(HERE / name, inputs / name)
    shutil.copyfile(HERE.parent / "native_comet/isolate.py", inputs / "isolate.py")
    for name in ("foundry.toml", "test/InboxConformance.t.sol"):
        target = project / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(HERE / name, target)
    pins = json.loads((inputs / "sources.json").read_text())
    copy_checked(HERE.parents[3] / "packages/protocol/docs/etna/SPEC.md", inputs / "SPEC.md", SPEC_SHA)
    for root, files in pins["files"].items():
        for name, sha in files.items():
            copy_checked(getattr(args, root) / name, project / root / name, sha)
    mod = importlib.util.spec_from_file_location("isolation", inputs / "isolate.py")
    launcher = importlib.util.module_from_spec(mod)
    mod.loader.exec_module(launcher)
    receipt["commands"] = []
    with tempfile.TemporaryDirectory(prefix="inbox-run-") as tmp:
        work = Path(tmp)
        scratch = work / "scratch"
        scratch.mkdir()
        read = {"/tmp/project": project}
        for tool in ("forge", "solc"):
            target = work / tool
            copy_checked(getattr(args, tool), target, pins["tools"][tool])
            target.chmod(0o555)
            read["/tmp/" + tool] = target
        env = {**launcher.BASE_ENV, "TMPDIR": "/tmp/scratch",
               "FOUNDRY_DISABLE_NIGHTLY_WARNING": "1", "NO_COLOR": "1"}
        def command(name, argv):
            log = out / (name + ".stdout")
            with log.open("w") as stdout, (out / (name + ".stderr")).open("w") as stderr:
                code = launcher.run_command(
                    read=read, write={"/tmp/scratch": scratch}, cwd="/tmp/project", env=env,
                    argv=argv, jail_parent=work, stdout=stdout, stderr=stderr,
                )
            receipt["commands"].append({"argv": argv, "exit": code})
            if code:
                raise ValueError(f"{name} exit code {code}; see retained logs")
            return log.read_text()
        for tool in ("forge", "solc"):
            command(tool + "-version", ["/tmp/" + tool, "--version"])
        raw = command("foundry", ["/tmp/forge", "test", "--offline", "--json", "-vvv",
                                  "--match-path", "test/InboxConformance.t.sol",
                                  "--match-contract", "^InboxConformance$"])
        receipt["cases"] = check_results(raw, 0)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("protocol", "deps", "forge", "solc", "output"):
        parser.add_argument("--" + key, type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    receipt = {"status": "FAILED"}
    try:
        execute(args, args.output.resolve(), receipt)
        receipt["status"] = "PASS"
    except (OSError, ValueError, KeyError, TypeError) as error:
        receipt["error"] = str(error)
    finally:
        inputs = args.output / "inputs"
        receipt["inputs"] = {
            str(p.relative_to(inputs)): digest(p) for p in sorted(inputs.rglob("*")) if p.is_file()
        }
        receipt["logs"] = {
            p.name: digest(p) for p in sorted(args.output.iterdir())
            if p.suffix in (".stdout", ".stderr")
        }
        (args.output / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(receipt.get("error", receipt["status"]))
    return int(receipt["status"] != "PASS")


if __name__ == "__main__":
    sys.exit(main())
