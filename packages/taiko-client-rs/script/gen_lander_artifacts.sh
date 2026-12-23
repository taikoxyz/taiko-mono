#!/usr/bin/env bash
# Reproduce the Etna contract fixtures from this checkout's `packages/protocol`.
# `just check-contract-artifacts` checks the result against the committed files.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIENT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(git -C "$CLIENT_DIR" rev-parse --show-toplevel)"
# Dependencies must be installed before invoking Foundry. Offline regeneration is supported
# with PNPM_OFFLINE=1 after the lockfile's dependencies have been cached.
INSTALL_FLAGS=(--filter @taiko/protocol --frozen-lockfile --ignore-scripts)
if [[ "${PNPM_OFFLINE:-0}" == 1 ]]; then INSTALL_FLAGS+=(--offline); fi
(cd "$REPO_ROOT" && pnpm install "${INSTALL_FLAGS[@]}")
(cd "$REPO_ROOT/packages/protocol" && FOUNDRY_PROFILE=layer1 forge build \
    contracts/layer1/etna/impl/EtnaInbox.sol \
    contracts/shared/signal/EtnaSignalService.sol test/layer1/etna/EtnaInboxTestBase.sol \
    test/layer1/etna/MockUnzenInbox.sol \
    --build-info)
# The L2 staking contract, the proxy it is deployed behind and the L2 TAIKO token it stakes.
(cd "$REPO_ROOT/packages/protocol" && FOUNDRY_PROFILE=layer2 forge build \
    contracts/layer2/etna/EtnaStaking.sol \
    node_modules/@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol \
    contracts/layer2/mainnet/BridgedTaikoToken.sol \
    --build-info)

python3 - "$REPO_ROOT" "$CLIENT_DIR" <<'PYTHON'
import json
import pathlib
import subprocess
import sys

checkout, client = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
protocol = checkout / "packages/protocol"
output = client / "crates/lander/tests/bytecode.json"

# Name -> (Foundry profile, artifact path under that profile's output).
artifacts = {
    "ERC1967Proxy": ("layer2", "ERC1967Proxy.sol/ERC1967Proxy.json"),
    "EtnaInbox": ("layer1", "EtnaInbox.sol/EtnaInbox.json"),
    # The root-only SignalService that L1 runs on an Etna network.
    "EtnaSignalService": ("layer1", "EtnaSignalService.sol/EtnaSignalService.json"),
    "MockLandProofVerifier": ("layer1", "EtnaInboxTestBase.sol/MockLandProofVerifier.json"),
    "MockUnzenInbox": ("layer1", "MockUnzenInbox.sol/MockUnzenInbox.json"),
    "EtnaStaking": ("layer2", "EtnaStaking.sol/EtnaStaking.json"),
    "BridgedTaikoToken": ("layer2", "BridgedTaikoToken.sol/BridgedTaikoToken.json"),
}
# The commit only: build timestamps differ between platforms' binaries, and release channels
# print different version lines for the same commit (`1.5.1-stable`, `1.5.1-v1.5.1`).
version = subprocess.check_output(["forge", "--version"], text=True)
exported = {"foundryCommit": version.split("Commit SHA: ")[1].split()[0]}
runtimes = {}
for name, (profile, relative) in artifacts.items():
    source = protocol / f"out/{profile}" / relative
    artifact = json.loads(source.read_text())
    metadata = json.loads(artifact["rawMetadata"])
    if metadata["compiler"]["version"] != "0.8.30+commit.73712a01":
        raise SystemExit(f"unexpected Solidity compiler for {name}")
    settings = metadata["settings"]
    if settings["evmVersion"] != "osaka" or settings["optimizer"] != {"enabled": True, "runs": 200}:
        raise SystemExit(f"unexpected compiler settings for {name}")
    for source_path, info in metadata["sources"].items():
        contents = (protocol / source_path).read_bytes()
        digest = subprocess.check_output(["cast", "keccak"], input="0x" + contents.hex(), text=True).strip()
        if digest.lower() != info["keccak256"].lower():
            raise SystemExit(f"stale compiled source: {source_path}")
    for bytecode in [artifact["bytecode"], artifact["deployedBytecode"]]:
        if bytecode.get("linkReferences"):
            raise SystemExit(f"unresolved library links in {name}")
    exported[name] = artifact["bytecode"]["object"]
    runtimes[name] = bytes.fromhex(artifact["deployedBytecode"]["object"].removeprefix("0x"))

# The devnet genesis predeploys must run this checkout's contracts, with their immutables filled in.
genesis = json.loads((client / "crates/test-harness/contracts/devnet-genesis.json").read_text())
alloc = {address.lower().removeprefix("0x"): account for address, account in genesis["alloc"].items()}
for address, name in {
    "1670010000000000000000000000000000000005": "ERC1967Proxy",
    "0167001000000000000000000000000000000005": "EtnaSignalService",
    "1670010000000000000000000000000000000007": "ERC1967Proxy",
    "0167001000000000000000000000000000000007": "BridgedTaikoToken",
    "1670010000000000000000000000000000010003": "ERC1967Proxy",
    "0167001000000000000000000000000000010003": "EtnaStaking",
}.items():
    code, compiled = bytes.fromhex(alloc[address]["code"].removeprefix("0x")), runtimes[name]
    if len(code) != len(compiled) or any(c and c != b for b, c in zip(code, compiled)):
        raise SystemExit(f"devnet-genesis.json at {address} does not run this checkout's {name}")
for name in ["EtnaStaking", "BridgedTaikoToken"]:
    del exported[name]
output.write_text(json.dumps(exported, indent=2) + "\n")
print(f"exported {len(exported) - 1} contracts' creation code")
PYTHON
