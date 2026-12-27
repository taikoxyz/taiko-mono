#!/usr/bin/env python3
"""Fail when a crate redefines a protocol constant that another crate owns.

SHARED_CONSTS lists the protocol constants that more than one crate uses, each with the crate that
defines it. Every other crate must import it, not copy its value into a new constant (for example
`const SHASTA_EXTRA_DATA_LEN: usize = 7;` instead of `alethia_reth_primitives::SHASTA_EXTRA_DATA_LEN`).
Add a constant here when a second crate starts to use it. A listed name is a copy at any scope
(module, inline module, impl or function body); comments and string literals are not code.

Usage: check_duplicate_consts.py   (run from packages/taiko-client-rs)
"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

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
    "SHASTA_BLOCK_TIME_TARGET": "alethia-reth-consensus",
    "ETNA_BLOCK_TIME_TARGET": "alethia-reth-consensus",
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

# A generic parameter starts after '<' or ',' and may carry attributes and a default.
CONST_RE = re.compile(
    r"(?:(?P<generic>[<,])\s*(?:#\s*\[[^\]]*\]\s*)*)?"
    r"\bconst\s+(?:r#)?(?P<name>[A-Z][A-Z0-9_]*)\s*:"
)
TYPE_DELIMITER = re.compile(r"[\[\];=]")
# A raw string opener (r, br or cr, then N hashes and a quote); it closes at a quote and N hashes.
RAW_STR_RE = re.compile(r'(?<![A-Za-z0-9_])[bc]?r(#*)"')
# A char or byte literal; a lifetime or label ('a) has no closing quote after one character.
CHAR_RE = re.compile(r"'(?:\\(?:u\{[0-9a-fA-F_]*\}|x[0-9a-fA-F]{2}|.)|[^\\'\n])'")


def code_only(src):
    """Returns `src` with comments and string/char literals blanked (newlines kept)."""
    out, i, n = [], 0, len(src)
    while i < n:
        if src.startswith("//", i):
            end = src.find("\n", i)
            end = n if end < 0 else end
        elif src.startswith("/*", i):  # block comments nest
            depth, end = 0, i
            while end < n:
                if src.startswith("/*", end):
                    depth, end = depth + 1, end + 2
                elif src.startswith("*/", end):
                    depth, end = depth - 1, end + 2
                    if depth == 0:
                        break
                else:
                    end += 1
        elif m := RAW_STR_RE.match(src, i):
            close = src.find('"' + m[1], m.end())
            end = n if close < 0 else close + 1 + len(m[1])
        elif src[i] == '"':
            end = i + 1
            while end < n and src[end] != '"':
                end += 2 if src[end] == "\\" else 1
            end += 1
        elif m := CHAR_RE.match(src, i):
            end = m.end()
        else:
            out.append(src[i])
            i += 1
            continue
        out.append(re.sub(r"[^\n]", " ", src[i:end]))
        i = end
    return "".join(out)


def definitions(code):
    """Yield constant items with initializers, excluding generic parameters and trait requirements."""
    for match in CONST_RE.finditer(code):
        if match["generic"]:
            continue
        # Look for the initializer, ignoring semicolons in array types such as [u8; 32].
        depth = 0
        for token in TYPE_DELIMITER.finditer(code, match.end()):
            if token[0] == "[":
                depth += 1
            elif token[0] == "]":
                depth -= 1
            elif not depth:
                if token[0] == "=":
                    yield match["name"]
                break


def copies(crates, shared=SHARED_CONSTS):
    """Report shared constants defined in source files outside their owning crate."""
    found = []
    for crate, files in sorted(crates.items()):
        for path in sorted(files):
            code = code_only(path.read_text(encoding="utf-8"))
            for const in definitions(code):
                owner = shared.get(const)
                if owner and owner != crate:
                    found.append((const, owner, crate, path))
    return found


def workspace_crates(cwd=None):
    """Collect Cargo target roots and their modules, including integration tests and examples."""
    out = subprocess.run(["cargo", "metadata", "--format-version", "1", "--no-deps"],
                         cwd=cwd, check=True, capture_output=True, text=True).stdout
    crates = {}
    for package in json.loads(out)["packages"]:
        root = Path(package["manifest_path"]).parent
        files = {Path(t["src_path"]) for t in package["targets"]}
        # A root-level build.rs must not cause a scan of target/ or nested packages.
        for directory in {f.parent for f in files}:
            if directory != root and directory.is_relative_to(root):
                files.update(directory.rglob("*.rs"))
        crates[package["name"]] = files
    return crates


def main():
    found = copies(workspace_crates())
    for const, owner, crate, path in found:
        print(f"error: {crate} ({os.path.relpath(path)}) redefines {const}, which {owner} owns. "
              "Import it instead of copying its value.", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
