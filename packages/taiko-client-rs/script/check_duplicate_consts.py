#!/usr/bin/env python3
"""Fail when a crate redefines a constant that a shared protocol crate exports.

The shared crates are the workspace `protocol` crate and the alethia-reth crates. A `pub const`
defined there (for example `alethia_reth_primitives::SHASTA_EXTRA_DATA_LEN`) must be imported, not
copied into another crate as a new constant with the same name. Constants that no shared crate
exports are not checked, so two crates may keep private constants of the same name.

Usage: check_duplicate_consts.py   (run from packages/taiko-client-rs)
"""
import json
import os
import re
import subprocess
import sys
from collections import defaultdict

# Module-level only: associated constants in `impl` blocks are indented and are not matched.
CONST_RE = re.compile(r"^(?:pub(?:\([^)]*\))?\s+)?const\s+([A-Z][A-Z0-9_]*)\s*:", re.M)
EXPORTED_RE = re.compile(r"^pub\s+const\s+([A-Z][A-Z0-9_]*)\s*:", re.M)


def is_shared(crate):
    return crate == "protocol" or crate.startswith("alethia-reth-")


def crate_consts(src_dir, pattern=CONST_RE):
    """Map each module-level const name under `src_dir` to the files defining it."""
    found = defaultdict(list)
    for root, _, files in os.walk(src_dir):
        for name in sorted(files):
            if name.endswith(".rs"):
                path = os.path.join(root, name)
                with open(path, encoding="utf-8", errors="replace") as f:
                    for const in pattern.findall(f.read()):
                        found[const].append(path)
    return found


def duplicates(crates):
    """`crates` maps crate name to its src dir. Returns {const: [(crate, path), ...]} for every const
    that a shared crate exports and another crate defines again."""
    exported = defaultdict(set)
    for crate, src in crates.items():
        if is_shared(crate):
            for const, paths in crate_consts(src, EXPORTED_RE).items():
                exported[const].update((crate, p) for p in paths)
    dups = defaultdict(set)
    for crate, src in crates.items():
        for const, paths in crate_consts(src).items():
            owners = {d for d in exported.get(const, ()) if d[0] != crate}
            if owners:
                dups[const] |= owners | {(crate, p) for p in paths}
    return {c: sorted(v) for c, v in sorted(dups.items())}


def scanned_crates():
    out = subprocess.run(["cargo", "metadata", "--format-version", "1", "--locked"],
                         check=True, capture_output=True, text=True).stdout
    meta = json.loads(out)
    members = set(meta["workspace_members"])
    return {p["name"]: os.path.join(os.path.dirname(p["manifest_path"]), "src")
            for p in meta["packages"]
            if p["id"] in members or p["name"].startswith("alethia-reth-")}


def main():
    crates = scanned_crates()
    dups = duplicates(crates)
    cwd = os.getcwd()

    def shown(crate, path):
        base = cwd if path.startswith(cwd + os.sep) else os.path.dirname(crates[crate])
        return f"{crate} ({os.path.relpath(path, base)})"

    for const, defs in dups.items():
        where = ", ".join(shown(crate, path) for crate, path in defs)
        print(f"error: const {const} is a shared protocol constant defined more than once: {where}. "
              "Import the exported definition instead of copying it.", file=sys.stderr)
    return 1 if dups else 0


if __name__ == "__main__":
    sys.exit(main())
