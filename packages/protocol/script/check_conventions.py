#!/usr/bin/env python3
"""Checks the Solidity house rules that forge fmt and solhint do not cover.

Rules, by id:
  spdx-mit           every file under contracts/ starts with `// SPDX-License-Identifier: MIT`
  security-contact   every file under contracts/ carries `/// @custom:security-contact security@taiko.xyz`
  named-import       contracts/ imports name what they use: `import {A} from "./A.sol";`
  param-underscore   function and constructor parameters in contracts/ start with `_` (`$` is allowed)
  return-underscore  named return values in contracts/ end with `_`
  internal-notice    internal and private functions in contracts/ use `@dev`, never `@notice`
  error-natspec      custom errors in contracts/ carry no NatSpec
  error-placement    custom errors are declared after the last function of a contract, never in an interface
  require-string     the second argument of `require` in contracts/ is not a string literal, `string(...)`
                     or `string.concat(...)`. A string constant or variable is not detected.
  test-name          test functions are named `test_<function>_<Description>` or `testFuzz_<function>_<Description>`

Violations that predate a rule are listed in script/conventions_baseline.txt. The check fails on
a violation missing from the baseline, and on a baseline line that no longer matches a violation,
so the baseline only shrinks. Run from packages/protocol:

  python3 script/check_conventions.py                  # check
  python3 script/check_conventions.py --write-baseline # rewrite the baseline (reviewers see the diff)
"""

from __future__ import annotations

import argparse
import collections
import re
import subprocess
import sys
from pathlib import Path

BASELINE = Path(__file__).with_name("conventions_baseline.txt")
SPDX = "// SPDX-License-Identifier: MIT"
CONTACT = "/// @custom:security-contact security@taiko.xyz"
UNNAMED_ENDINGS = {"memory", "calldata", "storage", "payable", "indexed", "external", "internal", "pure", "view"}
TEST_NAME = re.compile(r"^test(?:Fuzz)?_[A-Za-z0-9]+_\w+$")
REASON_STRING = re.compile(r"(?:unicode\s*)?[\"']|string\s*[.(]")


def blank_comments(src: str) -> str:
    """Returns `src` with comments replaced by spaces, keeping every offset and newline."""
    out = list(src)
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c in "\"'":
            j = i + 1
            while j < n and src[j] != c:
                j += 2 if src[j] == "\\" else 1
            i = j + 1
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out[i:j] = " " * (j - i)
            i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out[i:j] = [ch if ch == "\n" else " " for ch in src[i:j]]
            i = j
        else:
            i += 1
    return "".join(out)


def blank_strings(code: str) -> str:
    """Returns `code` with the contents of string literals replaced by spaces, keeping the quotes."""
    out = list(code)
    i, n = 0, len(code)
    while i < n:
        if code[i] in "\"'":
            j = i + 1
            while j < n and code[j] != code[i]:
                j += 2 if code[j] == "\\" else 1
            out[i + 1 : min(j, n)] = " " * (min(j, n) - i - 1)
            i = j + 1
        else:
            i += 1
    return "".join(out)


def balanced(code: str, open_at: int) -> int:
    """Returns the index of the parenthesis that closes the one at `open_at`."""
    depth = 0
    for i in range(open_at, len(code)):
        if code[i] == "(":
            depth += 1
        elif code[i] == ")":
            depth -= 1
            if depth == 0:
                return i
    return len(code)


def split_top(text: str) -> list[str]:
    """Splits a parameter list on commas outside parentheses."""
    parts, depth, start = [], 0, 0
    for i, c in enumerate(text):
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        elif c == "," and depth == 0:
            parts.append(text[start:i])
            start = i + 1
    parts.append(text[start:])
    return [p.strip() for p in parts if p.strip()]


def param_name(param: str) -> str | None:
    """Returns the declared name of a parameter, or None when it is unnamed."""
    tokens = param.split()
    if len(tokens) < 2 or tokens[-1] in UNNAMED_ENDINGS or tokens[-1].endswith(")"):
        return None
    return tokens[-1]


def doc_block(src: str, start: int) -> str:
    """Returns the `///` lines directly above the line holding offset `start`."""
    lines = src[: src.rfind("\n", 0, start) + 1].splitlines()
    doc = []
    for line in reversed(lines):
        if not line.strip().startswith("///"):
            break
        doc.append(line)
    return "\n".join(reversed(doc))


def braced(code: str, open_at: int) -> int:
    """Returns the index of the brace that closes the one at `open_at`."""
    depth = 0
    for i in range(open_at, len(code)):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return i
    return len(code)


def check_error_placement(path: str, code: str) -> list[tuple[str, str]]:
    found = []
    for m in re.finditer(r"\b(contract|library|interface)\s+(\w+)[^{;]*\{", code):
        body = code[m.end() : braced(code, m.end() - 1)]
        errors = list(re.finditer(r"\berror\s+(\w+)", body))
        if not errors:
            continue
        if m.group(1) == "interface":
            found += [("error-placement", f"{path}:{m.group(2)}:{e.group(1)}") for e in errors]
        elif re.search(r"\b(function|constructor|modifier|receive|fallback)\b", body[errors[0].start() :]):
            found.append(("error-placement", f"{path}:{m.group(2)}"))
    return found


def check_contract_file(path: str, src: str) -> list[tuple[str, str]]:
    found = []
    if not src.startswith(SPDX):
        found.append(("spdx-mit", path))
    if CONTACT not in src:
        found.append(("security-contact", path))
    code = blank_comments(src)
    for m in re.finditer(r'^\s*import\s+"([^"]+)"', code, re.M):
        found.append(("named-import", f"{path}:{m.group(1)}"))
    code = blank_strings(code)
    for m in re.finditer(r"\b(function\s+(\w+)|constructor)\s*\(", code):
        name = m.group(2) or "constructor"
        close = balanced(code, m.end() - 1)
        body = re.search(r"[{;]", code[close:])
        header = code[close + 1 : close + (body.start() if body else 0)]
        for p in split_top(code[m.end() : close]):
            pname = param_name(p)
            if pname and pname != "$" and not pname.startswith("_"):
                found.append(("param-underscore", f"{path}:{name}:{pname}"))
        returns = re.search(r"\breturns\s*\(", header)
        if returns:
            r_open = close + 1 + returns.end() - 1
            for p in split_top(code[r_open + 1 : balanced(code, r_open)]):
                rname = param_name(p)
                if rname and not rname.endswith("_"):
                    found.append(("return-underscore", f"{path}:{name}:{rname}"))
        if m.group(2) and re.search(r"\b(internal|private)\b", header):
            if "@notice" in doc_block(src, m.start()):
                found.append(("internal-notice", f"{path}:{name}"))
    for m in re.finditer(r"^[ \t]*error\s+(\w+)", code, re.M):
        if doc_block(src, m.start()):
            found.append(("error-natspec", f"{path}:{m.group(1)}"))
    for m in re.finditer(r"\brequire\s*\(", code):
        args = split_top(code[m.end() : balanced(code, m.end() - 1)])
        if len(args) > 1 and REASON_STRING.match(args[1]):
            fn = re.findall(r"\bfunction\s+(\w+)|\b(constructor)\b", code[: m.start()])
            found.append(("require-string", f"{path}:{''.join(fn[-1]) if fn else '-'}"))
    return found + check_error_placement(path, code)


def check_test_file(path: str, src: str) -> list[tuple[str, str]]:
    code = blank_strings(blank_comments(src))
    return [
        ("test-name", f"{path}:{m.group(1)}")
        for m in re.finditer(r"\bfunction\s+(test\w*)\s*\(", code)
        if not TEST_NAME.match(m.group(1))
    ]


def collect(root: Path) -> collections.Counter:
    files = subprocess.run(
        ["git", "ls-files", "contracts/**.sol", "test/**.t.sol"],
        cwd=root, check=True, capture_output=True, text=True,
    ).stdout.split()
    found: collections.Counter = collections.Counter()
    for f in files:
        src = (root / f).read_text()
        if f.startswith("contracts/") and not f.endswith("_Layout.sol"):
            found.update(f"{rule} {key}" for rule, key in check_contract_file(f, src))
        elif f.startswith("test/"):
            found.update(f"{rule} {key}" for rule, key in check_test_file(f, src))
    return found


def read_baseline() -> collections.Counter:
    if not BASELINE.exists():
        return collections.Counter()
    lines = BASELINE.read_text().splitlines()
    return collections.Counter(l for l in lines if l and not l.startswith("#"))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--write-baseline", action="store_true")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    found = collect(root)
    if args.write_baseline:
        header = "# Violations that predate script/check_conventions.py. Fix one, then delete its line.\n"
        BASELINE.write_text(header + "".join(f"{v}\n" for v in sorted(found.elements())))
        print(f"wrote {sum(found.values())} lines to {BASELINE.name}")
        return 0
    baseline = read_baseline()
    new, stale = found - baseline, baseline - found
    for v in sorted(new.elements()):
        print(f"violation: {v}")
    for v in sorted(stale.elements()):
        print(f"fixed, delete from {BASELINE.name}: {v}")
    if new or stale:
        print(f"\n{sum(new.values())} new violation(s), {sum(stale.values())} stale baseline line(s).")
        print("Rules: see the docstring of script/check_conventions.py.")
        return 1
    print(f"conventions OK ({sum(baseline.values())} baselined)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
