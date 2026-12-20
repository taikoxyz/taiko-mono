#!/usr/bin/env bash
# Reproduce the Etna contract fixtures from this checkout's `packages/protocol`.
# `just check-lander-artifacts` checks the result against the committed files.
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
import hashlib
import json
import pathlib
import subprocess
import sys

checkout, client = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
protocol = checkout / "packages/protocol"
output = client / "crates/lander/tests/fixtures/contracts"
output.mkdir(parents=True, exist_ok=True)

def write_fixture(path, data):
    path.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n")
    subprocess.run(["pnpm", "exec", "prettier", "--write", str(path)], cwd=checkout, check=True)

# Name -> (Foundry profile, artifact path under that profile's output).
artifacts = {
    "EtnaInbox": ("layer1", "EtnaInbox.sol/EtnaInbox.json"),
    # The root-only SignalService that L1 runs on an Etna network.
    "EtnaSignalService": ("layer1", "EtnaSignalService.sol/EtnaSignalService.json"),
    "MockLandProofVerifier": ("layer1", "EtnaInboxTestBase.sol/MockLandProofVerifier.json"),
    "MockUnzenInbox": ("layer1", "MockUnzenInbox.sol/MockUnzenInbox.json"),
    "EtnaStaking": ("layer2", "EtnaStaking.sol/EtnaStaking.json"),
    "ERC1967Proxy": ("layer2", "ERC1967Proxy.sol/ERC1967Proxy.json"),
    "BridgedTaikoToken": ("layer2", "BridgedTaikoToken.sol/BridgedTaikoToken.json"),
}
# An artifact the list no longer names is removed, so the committed set is exactly the list.
for stale in output.glob("*.json"):
    if stale.stem not in artifacts and stale.name != "manifest.json":
        stale.unlink()
manifest = {
    "generator": "script/gen_lander_artifacts.sh",
    # The commit only: build timestamps differ between platforms' binaries, and release channels
    # print different version lines for the same commit (`1.5.1-stable`, `1.5.1-v1.5.1`).
    "foundryVersion": [
        line
        for line in subprocess.check_output(["forge", "--version"], text=True).splitlines()
        if line.startswith("Commit SHA:")
    ],
    "artifacts": {},
}
for name, (profile, relative) in artifacts.items():
    source = protocol / f"out/{profile}" / relative
    artifact = json.loads(source.read_text())
    metadata = json.loads(artifact["rawMetadata"])
    if metadata["compiler"]["version"] != "0.8.30+commit.73712a01":
        raise SystemExit(f"unexpected Solidity compiler for {name}")
    settings = metadata["settings"]
    if settings["evmVersion"] != "osaka" or settings["optimizer"] != {"enabled": True, "runs": 200}:
        raise SystemExit(f"unexpected compiler settings for {name}")
    sources = {}
    for source_path, info in metadata["sources"].items():
        contents = (protocol / source_path).read_bytes()
        digest = subprocess.check_output(["cast", "keccak"], input="0x" + contents.hex(), text=True).strip()
        if digest.lower() != info["keccak256"].lower():
            raise SystemExit(f"stale compiled source: {source_path}")
        sources[source_path] = {"keccak256": digest, "sha256": hashlib.sha256(contents).hexdigest()}
    for bytecode in [artifact["bytecode"], artifact["deployedBytecode"]]:
        if bytecode.get("linkReferences"):
            raise SystemExit(f"unresolved library links in {name}")
    exported = {
        "contractName": name,
        "abi": artifact["abi"],
        "bytecode": {"object": artifact["bytecode"]["object"]},
        "deployedBytecode": {"object": artifact["deployedBytecode"]["object"]},
    }
    destination = output / f"{name}.json"
    write_fixture(destination, exported)
    manifest["artifacts"][name] = {
        "sourceArtifact": f"packages/protocol/out/{profile}/{relative}",
        "sha256": hashlib.sha256(destination.read_bytes()).hexdigest(),
        "compiler": metadata["compiler"],
        "settings": settings,
        "sources": sources,
    }
write_fixture(output / "manifest.json", manifest)
print(f"exported {len(artifacts)} artifacts")
PYTHON
