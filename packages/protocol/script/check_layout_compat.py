#!/usr/bin/env python3
"""Fails when a regenerated `*_Layout.sol` breaks the storage of an upgradeable contract.

For every layout file that exists both at <base-ref> and in the working tree:
  - every entry that is not a `__gap` keeps its slot, offset and type (a rename is reported, not failed);
  - every new entry takes only bytes that were a `__gap` or lay past the old end of storage.
Layout files that are new or deleted are skipped. Run from packages/protocol after `pnpm layout:<profile>`:

  python3 script/check_layout_compat.py origin/main
  python3 script/check_layout_compat.py origin/main --allow Bridge   # a deliberate break, named in the PR
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path
from typing import NamedTuple

ROW = re.compile(
    r"^//\s+(\S+)\s+\|\s+(.+?)\s+\|\s+Slot:\s*(\d+)\s+\|\s+Offset:\s*(\d+)\s+\|\s+Bytes:\s*(\d+)\s*$"
)


class Entry(NamedTuple):
    name: str
    type: str
    slot: int
    offset: int
    size: int

    @property
    def start(self) -> int:
        return self.slot * 32 + self.offset

    @property
    def end(self) -> int:
        return self.start + self.size

    @property
    def is_gap(self) -> bool:
        return self.name.startswith("__gap")


def parse(text: str) -> list[Entry]:
    entries = []
    for line in text.splitlines():
        m = ROW.match(line.rstrip())
        if m:
            name, typ, slot, offset, size = m.groups()
            entries.append(Entry(name, typ, int(slot), int(offset), int(size)))
    return entries


def compare(base: list[Entry], head: list[Entry]) -> tuple[list[str], list[str]]:
    """Returns (errors, notes) for one contract."""
    errors, notes = [], []
    head_at = {(e.slot, e.offset): e for e in head if not e.is_gap}
    kept = [e for e in base if not e.is_gap]
    matched = set()
    for b in kept:
        h = head_at.get((b.slot, b.offset))
        if h is None or h.type != b.type or h.size != b.size:
            now = f"{h.name} {h.type}" if h else "nothing"
            errors.append(f"`{b.name}` ({b.type}) at slot {b.slot} offset {b.offset} is now {now}")
            matched.add((b.slot, b.offset))  # reported once, here
            continue
        matched.add((h.slot, h.offset))
        if h.name != b.name:
            notes.append(f"`{b.name}` renamed to `{h.name}` at slot {b.slot} offset {b.offset}")
    base_at = {}
    for b in kept:
        base_at.setdefault(b.name, set()).add((b.slot, b.offset))
    for h in head:
        if h.is_gap or (h.slot, h.offset) in matched:
            continue
        if h.name in base_at and (h.slot, h.offset) not in base_at[h.name]:
            old_slot, old_offset = min(base_at[h.name])
            errors.append(
                f"`{h.name}` moved from slot {old_slot} offset {old_offset} to slot {h.slot} offset {h.offset}"
            )
            continue
        clash = next((b for b in kept if h.start < b.end and b.start < h.end), None)
        if clash:
            errors.append(
                f"new `{h.name}` ({h.type}) at slot {h.slot} offset {h.offset} overlaps `{clash.name}` "
                f"at slot {clash.slot} offset {clash.offset}"
            )
    return errors, notes


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=root, check=True, capture_output=True, text=True).stdout


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("base", help="git ref to compare against, e.g. origin/main")
    parser.add_argument("--allow", action="append", default=[], help="contract whose break is deliberate")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    top = Path(git(root, "rev-parse", "--show-toplevel").strip())
    failed = False
    base_files = git(root, "ls-tree", "-r", "--name-only", "--full-name", args.base, "--", "contracts").split()
    for repo_path in base_files:
        if not repo_path.endswith("_Layout.sol"):
            continue
        local = top / repo_path
        if not local.exists():
            continue
        contract = Path(repo_path).name.removesuffix("_Layout.sol")
        errors, notes = compare(parse(git(root, "show", f"{args.base}:{repo_path}")), parse(local.read_text()))
        for n in notes:
            print(f"note: {contract}: {n}")
        for e in errors:
            tag = "allowed" if contract in args.allow else "error"
            print(f"{tag}: {contract}: {e}")
        failed |= bool(errors) and contract not in args.allow
    if failed:
        print("\nStorage layout changed under an upgradeable contract. Append new state, or take slots from")
        print("a `__gap` and shrink it by the same count. If the break is deliberate (no live proxy uses this")
        print("layout), say so in the PR and rerun with --allow <Contract>.")
        return 1
    print("storage layouts compatible")
    return 0


if __name__ == "__main__":
    sys.exit(main())
