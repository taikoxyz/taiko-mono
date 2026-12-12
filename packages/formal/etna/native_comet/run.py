#!/usr/bin/env python3
"""Run the pinned CometBFT validator-delay and median-time checks offline."""

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import shutil
import stat
import sys
import time
from typing import NamedTuple
import zipfile


PACKAGE = "taiko.local/etna/native_comet"
TESTS = (
    "TestValidatorUpdateDelay",
    "TestStrictMedianProposal",
    "TestCompatibleMedianValidation",
    "TestMedianExcludesNonCommitVotes",
)
SPEC_PATH = "packages/protocol/docs/etna/SPEC.md"
SPEC_SHA256 = "0d7557ac484ac267c987c1b2ea2ff975653c97c1c9af926edd59b541a50c9c8e"
COMET = "github.com/cometbft/cometbft"
COMET_VERSION = "v0.40.1"
COMET_COMMIT = "22a34944f1b94d090d8a485433716cea8029a596"
MODULE_SUM = "h1:mYA1p9Ud0nkh3cMdC9z+ruiGkpEB+dSjIZ/jegMnsz4="
ZIP_SHA256 = "07ce788725a4cf39f4a0721c1bf12fb3c7a897b12c78cfb023e20796a2c3ec39"
MODULE_FILES = ("go.mod", "go.sum", "native_test.go")
GO_TEST = ("test", "-mod=readonly", "-trimpath", "-buildvcs=false", "-count=1", "-json", "-timeout=30s", ".")


class Control(NamedTuple):
    path: str
    before: bytes
    after: bytes
    test: str
    assertion: str


CONTROLS = {
    "early-validator-activation": Control(
        "state/execution.go",
        b"Validators:                       state.NextValidators.Copy(),",
        b"Validators:                       nValSet.Copy(),",
        "TestValidatorUpdateDelay",
        "validator activation: after height 2 current got ",
    ),
    "legacy-proposal-median": Control(
        "state/state.go",
        b"ts, err := MedianTime(lastCommit, state.LastValidators)",
        b"ts, err := MedianTimeLegacy(lastCommit, state.LastValidators)",
        "TestStrictMedianProposal",
        "strict proposal median: got ",
    ),
    "strict-only-median-validation": Control(
        "state/validation.go",
        b"if !block.Time.Equal(legacyTime) {",
        b"if !block.Time.Equal(legacyTime) || !block.Time.Equal(medianTime) {",
        "TestCompatibleMedianValidation",
        "legacy block validation: invalid block time. Expected ",
    ),
}


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def verify_digest(path, expected):
    digest = sha256(path)
    if digest != expected:
        raise ValueError(f"SHA-256 mismatch for {path.name}: {digest}, expected {expected}")
    return digest


def extract_source(archive, destination, expected):
    verify_digest(archive, expected)
    prefix = f"{COMET}@{COMET_VERSION}/"
    entries = {}
    with zipfile.ZipFile(archive) as source:
        for entry in source.infolist():
            name = entry.orig_filename
            relative = name.removeprefix(prefix)
            parts = relative.split("/")
            mode = stat.S_IFMT(entry.external_attr >> 16)
            if (
                not name.startswith(prefix)
                or any(part in {"", ".", "..", ".git"} for part in parts)
                or any(character in relative for character in (chr(0), chr(92), ":"))
                or mode not in {0, stat.S_IFREG}
                or relative.casefold() in entries
            ):
                raise ValueError(f"unsafe archive entry: {name!r}")
            entries[relative.casefold()] = (parts, entry)
        if not entries:
            raise ValueError("empty module archive")
        destination.mkdir()
        for parts, entry in entries.values():
            target = destination.joinpath(*parts)
            target.parent.mkdir(parents=True, exist_ok=True)
            with source.open(entry) as content, target.open("xb") as output:
                shutil.copyfileobj(content, output)


def check_go_output(raw, stderr, returncode, expected_failure=None):
    failing_test, assertion = expected_failure or (None, None)
    terminal = "fail" if failing_test else "pass"
    expected_code = 1 if failing_test else 0
    if returncode != expected_code:
        raise ValueError(f"unexpected Go exit code {returncode}, expected {expected_code}")
    if stderr:
        raise ValueError("Go or namespace stderr is nonempty")
    tests = {}
    diagnostics = []
    started = finished = ended = False
    for line in raw.splitlines():
        event = json.loads(line)
        if not isinstance(event, dict) or event.get("Package") != PACKAGE or ended:
            raise ValueError("unexpected Go package or event")
        action, test = event.get("Action"), event.get("Test")
        if test is None:
            if action == "start" and not started:
                started = True
            elif not started:
                raise ValueError("Go package event precedes start")
            elif action == "output" and isinstance(event.get("Output"), str):
                output = event["Output"]
                if output in {"PASS\n", "FAIL\n"}:
                    if finished or output != terminal.upper() + "\n" or set(tests) != set(TESTS):
                        raise ValueError("unexpected Go test process outcome")
                    finished = True
            elif action == terminal and finished:
                ended = True
            else:
                raise ValueError(f"unexpected Go package action {action!r}")
            continue
        if not started or finished or test not in TESTS:
            raise ValueError(f"unexpected Go test event for {test!r}")
        status = tests.get(test)
        if action == "run" and status is None:
            tests[test] = "running"
        elif action == "output" and status == "running" and isinstance(event.get("Output"), str):
            if test == failing_test:
                diagnostics.append(event["Output"])
        elif action in {"pass", "fail"} and status == "running":
            tests[test] = action
        else:
            raise ValueError(f"unexpected Go lifecycle for {test}: {status} -> {action!r}")
    expected = {test: "fail" if test == failing_test else "pass" for test in TESTS}
    if not ended or tests != expected:
        raise ValueError(f"incorrect terminal outcome: {tests}, expected {expected}")
    if assertion is not None:
        pattern = re.compile(r"^\s+native_test\.go:\d+: " + re.escape(assertion))
        if sum(bool(pattern.match(line)) for line in diagnostics) != 1:
            raise ValueError(f"{failing_test} did not report the expected assertion {assertion!r}")
    return tests


def copy_input(source, target):
    if source.is_symlink() or not source.is_file():
        raise ValueError(f"input must be a regular file: {source.name}")
    shutil.copyfile(source, target)


def snapshot_spec(package, inputs):
    copy_input(package.parent / "source.json", inputs / "source.json")
    profile = json.loads((inputs / "source.json").read_text())
    if not isinstance(profile, dict) or profile.get("spec_path") != SPEC_PATH or profile.get("spec_sha256") != SPEC_SHA256:
        raise ValueError("Etna SPEC pin changed")
    source_commit = profile.get("source_commit")
    if not isinstance(source_commit, str) or not re.fullmatch(r"[0-9a-f]{40}", source_commit):
        raise ValueError("invalid source commit in the Etna profile")
    copy_input(package.parents[3] / SPEC_PATH, inputs / "SPEC.md")
    verify_digest(inputs / "SPEC.md", SPEC_SHA256)
    return {"profile_source_commit": source_commit, "sha256": SPEC_SHA256}


def manifest(directory):
    files = sorted(path for path in directory.rglob("*") if path.is_file())
    return "".join(f"{sha256(path)}  {path.relative_to(directory).as_posix()}\n" for path in files)


def checked_directory(path):
    directory = path.resolve(strict=True)
    host_home = Path.home().resolve()
    if (
        not directory.is_dir()
        or host_home.is_relative_to(directory)
        or Path(__file__).resolve().is_relative_to(directory)
        or ".git" in directory.parts
        or (directory / ".git").exists()
    ):
        raise ValueError(f"refusing to bind {path} as a native dependency directory")
    return directory


def prepare_module(work, inputs):
    module = work / "test"
    module.mkdir()
    for name in MODULE_FILES:
        shutil.copyfile(inputs / name, module / name)
    with (module / "go.mod").open("a") as mod_file:
        mod_file.write(f"\nreplace {COMET} => ../comet\n")


def verify_used_modules(listing, sums, cache):
    pins = dict(line.rsplit(maxsplit=1) for line in sums.read_text().splitlines())
    used = sorted(set(line for line in listing.splitlines() if line))
    if f"{COMET} {COMET_VERSION}" not in used:
        raise ValueError("isolated module did not load the pinned CometBFT source")
    for identity in used:
        module, version = identity.split()
        if identity not in pins:
            raise ValueError(f"used module is absent from go.sum: {identity}")
        if module == COMET:
            continue  # The local replacement came from the verified archive.
        path = re.sub(r"[A-Z]", lambda match: "!" + match[0].lower(), module)
        version = re.sub(r"[A-Z]", lambda match: "!" + match[0].lower(), version)
        ziphash = cache / "cache/download" / path / "@v" / f"{version}.ziphash"
        if ziphash.read_text().strip() != pins[identity]:
            raise ValueError(f"used module cache hash differs from go.sum: {identity}")
    return {identity: pins[identity] for identity in used}


def execute(args, output, receipt):
    package = Path(__file__).resolve().parent
    inputs = output / "inputs"
    inputs.mkdir()
    for name in (*MODULE_FILES, "run.py", "isolate.py", "bridge.go.txt"):
        copy_input(package / name, inputs / name)
    receipt["etna_spec"] = snapshot_spec(package, inputs)

    go = args.go.resolve(strict=True)
    if go.name != "go" or go.parent.name != "bin" or not go.is_file():
        raise ValueError("--go must point to bin/go in an installed Go SDK")
    sdk = checked_directory(go.parent.parent)
    if not (sdk / "pkg/tool").is_dir():
        raise ValueError("Go SDK is missing pkg/tool")
    cache = checked_directory(args.module_cache)
    if not (cache / "cache/download").is_dir() or (cache / "cache/vcs").exists():
        raise ValueError("--module-cache must be a separately prepared Go proxy cache")
    if f"{COMET} {COMET_VERSION} {MODULE_SUM}" not in (inputs / "go.sum").read_text().splitlines():
        raise ValueError("pinned CometBFT sum missing")
    copy_input(args.module_zip.resolve(strict=True), output / "module.zip")
    normal = output / "normal"
    normal.mkdir()
    source = normal / "comet"
    extract_source(output / "module.zip", source, ZIP_SHA256)
    receipt["cometbft"] = {
        "module": COMET, "version": COMET_VERSION, "commit": COMET_COMMIT,
        "module_sum": MODULE_SUM, "module_zip_sha256": ZIP_SHA256,
    }
    bridge = source / "state/etna_native_bridge.go"
    with bridge.open("xb") as dest:
        dest.write((inputs / "bridge.go.txt").read_bytes())
    prepare_module(normal, inputs)
    expected_source = manifest(source)
    expected_module = manifest(normal / "test")
    (inputs / "comet-tree.sha256").write_text(expected_source)
    (inputs / "test-module.sha256").write_text(expected_module)
    shutil.copyfile(normal / "test/go.mod", inputs / "effective.go.mod")
    receipt["tools"] = {
        "go": {"path": str(go), "sha256": sha256(go)},
        "python": {"path": sys.executable, "version": sys.version, "sha256": sha256(Path(sys.executable))},
    }
    launcher_spec = importlib.util.spec_from_file_location("native_isolation", inputs / "isolate.py")
    launcher = importlib.util.module_from_spec(launcher_spec)
    launcher_spec.loader.exec_module(launcher)
    receipt["go_env"] = launcher.GO_ENV
    build_cache = output / "build-cache"
    scratch = output / "scratch"
    build_cache.mkdir()
    scratch.mkdir()

    def command(work, name, arguments, suffix):
        stdout_path, stderr_path = output / f"{name}.{suffix}", output / f"{name}.stderr"
        start = time.monotonic()
        with stdout_path.open("w") as stdout, stderr_path.open("w") as stderr:
            code = launcher.run(sdk, cache, work, build_cache, scratch, arguments, stdout, stderr)
        row = {
            "name": name, "cwd": f"{work.name}/test",
            "args": list(arguments), "returncode": code, "seconds": round(time.monotonic() - start, 3),
            "stdout": stdout_path.name, "stderr": stderr_path.name,
            "stdout_sha256": sha256(stdout_path), "stderr_sha256": sha256(stderr_path),
        }
        receipt["commands"].append(row)
        return row, stdout_path.read_text(), stderr_path.read_text()

    def tool_command(name, arguments):
        row, stdout, stderr = command(normal, name, arguments, "stdout")
        if row["returncode"] != 0 or stderr:
            raise ValueError(f"{name} failed (exit {row['returncode']}); see {row['stderr']}")
        return stdout.strip()

    receipt["tools"]["go"]["version"] = tool_command("go-version", ("version",))
    if tool_command("go-mod-verify", ("mod", "verify")) != "all modules verified":
        raise ValueError("Go module cache verification did not complete")
    listing = tool_command("go-used-modules", (
        "list", "-mod=readonly", "-deps", "-test", "-f",
        "{{with .Module}}{{if .Version}}{{.Path}} {{.Version}}{{end}}{{end}}", ".",
    ))
    receipt["module_sums"] = verify_used_modules(listing, inputs / "go.sum", cache)
    environment = json.loads(tool_command("go-toolchain", ("env", "-json", "GOOS", "GOARCH", "GOTOOLDIR")))
    tool_dir = Path(environment["GOTOOLDIR"]).relative_to("/tmp/go")
    receipt["tools"]["go"]["target"] = environment
    receipt["tools"]["go"]["tools"] = {
        name: sha256(sdk / tool_dir / name) for name in ("asm", "compile", "link", "vet")
    }

    def suite(work, name, expected, source_path=None):
        row, stdout, stderr = command(work, name, GO_TEST, "jsonl")
        actual = manifest(work / "test")
        row["test_module_manifest_sha256"] = hashlib.sha256(actual.encode()).hexdigest()
        row["comet_tree_manifest_sha256"] = hashlib.sha256(manifest(work / "comet").encode()).hexdigest()
        if source_path is not None:
            row["changed_path"] = source_path
            row["changed_path_sha256"] = sha256(work / "comet" / source_path)
        if actual != expected_module:
            raise ValueError("actual test module differs from its snapshot")
        try:
            row["tests"] = check_go_output(stdout, stderr, row["returncode"], expected)
        except ValueError as error:
            row["outcome"] = "REJECTED"
            row["error"] = str(error)
        else:
            row["outcome"] = "CONTROL_CONFIRMED" if expected else "PASS"
            if expected:
                row["expected_assertion"] = list(expected)
        print(f"{name}: {row['outcome']}", flush=True)
        return row["outcome"] != "REJECTED"

    if not suite(normal, "normal", None):
        return False
    passed = True
    for name, control in CONTROLS.items():
        work = output / name
        shutil.copytree(normal, work)
        if manifest(work / "comet") != expected_source:
            raise ValueError(f"pristine source mismatch for {name}")
        target = work / "comet" / control.path
        original = target.read_bytes()
        if original.count(control.before) != 1:
            raise ValueError(f"source fault requires exactly one edit location in {control.path}")
        changed = original.replace(control.before, control.after, 1)
        evidence = inputs / "controls" / name
        evidence.mkdir(parents=True)
        (evidence / "original.go").write_bytes(original)
        (evidence / "modified.go").write_bytes(changed)
        try:
            target.write_bytes(changed)
            detected = suite(work, name, (control.test, control.assertion), control.path)
        finally:
            target.write_bytes(original)
        if manifest(work / "comet") != expected_source:
            raise ValueError(f"CometBFT source restoration mismatch for {name}")
        restored = suite(work, name + "-restored", None, control.path)
        passed = passed and detected and restored
    return passed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--go", type=Path, required=True)
    parser.add_argument("--module-zip", type=Path, required=True)
    parser.add_argument("--module-cache", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()
    output = args.output_dir.resolve()
    try:
        output.mkdir(parents=True)
    except OSError as error:
        parser.error(str(error))
    receipt = {"ok": False, "commands": []}
    try:
        receipt["ok"] = execute(args, output, receipt)
    except (KeyError, OSError, ValueError, zipfile.BadZipFile) as error:
        receipt["error"] = str(error)
        print(str(error), file=sys.stderr)
    finally:
        receipt["inputs"] = {
            path.relative_to(output).as_posix(): sha256(path)
            for path in sorted((output / "inputs").rglob("*"))
            if path.is_file()
        }
        (output / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(f"receipt: {output / 'receipt.json'}", flush=True)
    return 0 if receipt["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
