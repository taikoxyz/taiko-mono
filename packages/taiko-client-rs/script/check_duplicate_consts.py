#!/usr/bin/env python3
"""Fail when a crate redefines a protocol constant that another crate owns.

SHARED_CONSTS lists the protocol constants that more than one crate uses, each with the crate that
defines it. Every other crate must import it, not copy its value into a new constant (for example
`const SHASTA_EXTRA_DATA_LEN: usize = 7;` instead of `alethia_reth_primitives::SHASTA_EXTRA_DATA_LEN`).
Add a constant here when a second crate starts to use it.

Usage: check_duplicate_consts.py   (run from packages/taiko-client-rs)
"""
import json
import os
import re
import subprocess
import sys

SHARED_CONSTS = {
    # alethia-reth
    "SHASTA_EXTRA_DATA_LEN": "alethia-reth-primitives",
    "PAYLOAD_ID_VERSION_V2": "alethia-reth-primitives",
    "TAIKO_GOLDEN_TOUCH_ADDRESS": "alethia-reth-primitives",
    "TAIKO_MAINNET_CHAIN_ID": "alethia-reth-chainspec",
    "TAIKO_HOODI_CHAIN_ID": "alethia-reth-chainspec",
    "TAIKO_DEVNET_CHAIN_ID": "alethia-reth-chainspec",
    "ANCHOR_V4_SELECTOR": "alethia-reth-consensus",
    "ANCHOR_V3_V4_GAS_LIMIT": "alethia-reth-consensus",
    "SHASTA_INITIAL_BASE_FEE": "alethia-reth-consensus",
    "BASE_FEE_MAX_CHANGE_DENOMINATOR": "alethia-reth-consensus",
    "MAX_GAS_TARGET_PERCENT": "alethia-reth-consensus",
    "ELASTICITY_MULTIPLIER": "alethia-reth-consensus",
    "BLOCK_TIME_TARGET": "alethia-reth-consensus",
    "MIN_BASE_FEE": "alethia-reth-consensus",
    "MAINNET_MIN_BASE_FEE": "alethia-reth-consensus",
    "MAX_BASE_FEE": "alethia-reth-consensus",
    # workspace `protocol` crate
    "DERIVATION_SOURCE_MAX_BLOCKS": "protocol",
    "MAX_ANCHOR_OFFSET": "protocol",
    "MIN_BLOCK_GAS_LIMIT": "protocol",
    "MAX_BLOCK_GAS_LIMIT": "protocol",
    "BLOCK_GAS_LIMIT_MAX_CHANGE": "protocol",
    "GAS_LIMIT_DENOMINATOR": "protocol",
    "MAINNET_ANCHOR_CHECK_SKIP_PROPOSAL_OFFSET": "protocol",
    "PROPOSAL_MAX_BLOB_BYTES": "protocol",
}

# Module-level only: associated constants in `impl` blocks are indented and are not matched.
CONST_RE = re.compile(r"^(?:pub(?:\([^)]*\))?\s+)?const\s+([A-Z][A-Z0-9_]*)\s*:", re.M)


def copies(crates, shared=SHARED_CONSTS):
    """`crates` maps crate name to its src dir. Returns [(const, owner, crate, path)] for every
    definition of a shared constant outside the crate that owns it."""
    found = []
    for crate, src in sorted(crates.items()):
        for root, _, files in os.walk(src):
            for name in sorted(files):
                if not name.endswith(".rs"):
                    continue
                path = os.path.join(root, name)
                with open(path, encoding="utf-8", errors="replace") as f:
                    for const in CONST_RE.findall(f.read()):
                        owner = shared.get(const)
                        if owner and owner != crate:
                            found.append((const, owner, crate, path))
    return found


def workspace_crates():
    out = subprocess.run(["cargo", "metadata", "--format-version", "1", "--no-deps"],
                         check=True, capture_output=True, text=True).stdout
    return {p["name"]: os.path.join(os.path.dirname(p["manifest_path"]), "src")
            for p in json.loads(out)["packages"]}


def main():
    found = copies(workspace_crates())
    for const, owner, crate, path in found:
        print(f"error: {crate} ({os.path.relpath(path)}) redefines {const}, which {owner} owns. "
              "Import it instead of copying its value.", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
