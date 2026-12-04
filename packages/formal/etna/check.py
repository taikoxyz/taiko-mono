#!/usr/bin/env python3
"""Run the selected finite Etna models offline and retain exact evidence."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time


def verify_digest(path, expected):
    actual = hashlib.sha256(path.read_bytes()).hexdigest()
    if actual != expected:
        raise ValueError(f"{path.name}: SHA-256 differs from pinned input")
    return actual


def parse_header(text):
    lines = text.splitlines()
    expected = re.fullmatch(r"\\\* EXPECT: (PASS|INVARIANT [A-Za-z]\w*)", lines[0] if lines else "")
    kind = re.fullmatch(r"\\\* KIND: (safety|control|witness)", lines[1] if len(lines) > 1 else "")
    if not expected or not kind:
        raise ValueError("CFG requires exact EXPECT and KIND headers")
    expected, kind = expected[1], kind[1]
    if (expected == "PASS") != (kind == "safety"):
        raise ValueError("only a safety case may expect PASS")
    return expected, kind


def parse_config(text):
    """Validate the complete supported CFG, not just its expectation comments."""
    expected, kind = parse_header(text)
    lines = [line.strip() for line in text.splitlines()[2:]
             if line.strip() and not line.lstrip().startswith("\\*")]
    effective = "\n".join(lines)
    contract = re.fullmatch(
        r'SPECIFICATION Spec\nCONSTANT Fault = "([a-z0-9-]+)"\n'
        r'CHECK_DEADLOCK FALSE\nINVARIANT ([A-Za-z]\w*)', effective)
    if not contract:
        raise ValueError("CFG must use the exact supported Spec/Fault/deadlock/invariant contract")
    fault, invariant = contract.groups()
    required = "Safety" if kind == "safety" else expected.removeprefix("INVARIANT ")
    if invariant != required or (fault == "none") != (kind != "control"):
        raise ValueError("CFG property or fault differs from its declared evidence category")
    return expected, kind


def counts(output):
    match = re.search(r"([\d,]+) states generated, ([\d,]+) distinct states found, ([\d,]+) states left", output)
    return [int(value.replace(",", "")) for value in match.groups()] if match else None


def classify(returncode, output, expected, kind):
    if returncode is None:
        return "INCONCLUSIVE"
    if re.search(r"(?i)parsing or semantic analysis failed|parse error|exception|evaluation failed", output):
        return "ERROR"
    errors = re.findall(r"(?m)^Error: (.*)$", output)
    if expected == "PASS":
        size = counts(output)
        complete = "Model checking completed. No error has been found." in output and "Finished in" in output
        return "PASS" if (returncode == 0 and not errors and complete and size
                          and size[0] >= size[1] > 0 and size[2] == 0) else "ERROR"
    name = expected.removeprefix("INVARIANT ")
    allowed = {f"Invariant {name} is violated.", "The behavior up to this point is:"}
    violations = re.findall(r"Invariant (\w+) is violated\.", output)
    size = counts(output)
    trace = "The behavior up to this point is:" in output and re.search(r"(?m)^State 1:", output)
    if (returncode != 12 or violations != [name] or not errors or not trace
            or "Finished in" not in output or not size or not size[0] >= size[1] > 0
            or any(message not in allowed for message in errors)
            ):
        return "ERROR"
    return "CONTROL_CONFIRMED" if kind == "control" else "WITNESS_FOUND"


def case_paths(root, inventory, selected):
    if not inventory or len(inventory) != len(set(inventory)):
        raise ValueError("case inventory must be nonempty and unique")
    if any(not re.fullmatch(r"[A-Za-z]\w*--[a-z0-9-]+", name) for name in inventory):
        raise ValueError("invalid case identity")
    actual = {path.stem for path in root.glob("*.cfg")}
    if actual != set(inventory):
        raise ValueError(f"case inventory differs: missing={sorted(set(inventory)-actual)}, extra={sorted(actual-set(inventory))}")
    names = inventory if selected is None else selected
    if not names or len(names) != len(set(names)) or set(names) - actual:
        raise ValueError("selected cases must be nonempty, known and unique")
    return [root / (name + ".cfg") for name in names]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tlc-jar", required=True, type=Path)
    parser.add_argument("--java", default="java")
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--case", action="append")
    args = parser.parse_args()
    package = Path(__file__).resolve().parent
    try:
        profile_bytes = (package / "source.json").read_bytes()
        profile = json.loads(profile_bytes)
        source = package.parents[2] / profile["spec_path"]
        verify_digest(source, profile["spec_sha256"])
        verify_digest(args.tlc_jar, profile["tlc_sha256"])
        configs = case_paths(package / "configs", profile["cases"], args.case)
        files = [package / "check.py", package / "source.json", *package.glob("*.tla"), *package.joinpath("configs").glob("*.cfg")]
        if any(p.is_symlink() or not p.is_file() for p in files):
            raise ValueError("inputs must be regular files, not symbolic links")
        for config in configs:
            module = config.stem.split("--")[0]
            if not (package / (module + ".tla")).is_file():
                raise ValueError(f"missing module for {config.stem}")
        args.output_dir = args.output_dir.resolve()
        args.output_dir.mkdir(parents=True, exist_ok=True)
        run = Path(tempfile.mkdtemp(prefix="etna-review-", dir=args.output_dir))
        inputs = run / "inputs"
        inputs.mkdir()
        hashes = {}
        for original in files:
            relative = original.relative_to(package)
            target = inputs / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(original, target)
            hashes[str(relative)] = hashlib.sha256(target.read_bytes()).hexdigest()
        if (inputs / "source.json").read_bytes() != profile_bytes:
            raise ValueError("source profile changed during snapshot preparation")
        configs = case_paths(inputs / "configs", profile["cases"], args.case)
        headers = {p.stem: parse_config(p.read_text()) for p in configs}
        shutil.copyfile(source, inputs / "SPEC.md")
        verify_digest(inputs / "SPEC.md", profile["spec_sha256"])
        shutil.copyfile(args.tlc_jar, inputs / "tla2tools.jar")
        verify_digest(inputs / "tla2tools.jar", profile["tlc_sha256"])
    except (OSError, ValueError, KeyError) as error:
        parser.error(str(error))
    results = []
    for original in configs:
        name = original.stem
        module = name.split("--")[0]
        expected, kind = headers[name]
        case = run / name
        case.mkdir()
        command = [args.java, "-Xmx512m", "-XX:+UseParallelGC", "-cp", str(inputs / "tla2tools.jar"),
                   "tlc2.TLC", "-workers", "1", "-seed", "1", "-deadlock",
                   "-metadir", str(case / "states"), "-config", str(inputs / "configs" / original.name), module]
        started = time.monotonic()
        try:
            result = subprocess.run(command, cwd=inputs, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    timeout=45, check=False, env={"PATH": os.defpath, "LANG": "C.UTF-8"})
            code, output = result.returncode, result.stdout.decode(errors="replace")
        except subprocess.TimeoutExpired as error:
            code, output = None, (error.stdout or b"").decode(errors="replace") + "\nCHECKER TIMEOUT\n"
        except OSError as error:
            code, output = -1, str(error)
        (case / "tlc.log").write_text(output)
        outcome = classify(code, output, expected, kind)
        row = {"case": name, "module": module, "kind": kind, "expected": expected,
               "outcome": outcome, "exit_code": code, "counts": counts(output),
               "seconds": round(time.monotonic() - started, 3), "log": name + "/tlc.log"}
        results.append(row)
        print(f"{name}: {outcome}", flush=True)
    receipt = {"source_commit": profile["source_commit"], "spec_sha256": profile["spec_sha256"],
               "tlc_sha256": profile["tlc_sha256"], "inputs": hashes,
               "complete_inventory": args.case is None, "cases": results,
               "ok": all(row["outcome"] in {"PASS", "CONTROL_CONFIRMED", "WITNESS_FOUND"} for row in results)}
    (run / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(f"receipt: {run / 'receipt.json'}")
    return 0 if receipt["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
