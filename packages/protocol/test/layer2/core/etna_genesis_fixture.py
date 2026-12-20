"""Synthetic inputs for the Etna genesis builder tests (stdlib only).

The predeploys are stand-in ERC-1967 proxies and implementations at the addresses of a new Etna
devnet's configuration. Run as a script, it writes the inputs to a temporary directory and runs the
builder CLI, so the Solidity test exercises the same path as an operator.
"""
import argparse
import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path

PROTOCOL = Path(__file__).resolve().parents[3]
SCRIPT = PROTOCOL / "script/layer2/build_etna_genesis.py"
CHAIN_ID = 167001
L1_CHAIN_ID = 3151908
L1_SIGNAL_SERVICE = "0x00000000000000000000000000000000000100aa"
L1_INBOX = "0x00000000000000000000000000000000000100bb"
L1_TAIKO_TOKEN = "0x00000000000000000000000000000000000100cc"
OWNER = "0x00000000000000000000000000000000000a11ce"
STAKING_OWNER = "0x0000000000000000000000000000000000000da0"
ERC20_VAULT_IMPL = "0x0167001000000000000000000000000000000002"
IMPLEMENTATION_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"
PROXY_CODE = "0x363d3d373d3d3d363d00"
IMPLEMENTATION_CODE = "0x00"
ADDRESSES = {
    "TaikoAnchor": "0x1670010000000000000000000000000000010001",
    "TaikoAnchorImpl": "0x0167001000000000000000000000000000010001",
    "SignalService": "0x1670010000000000000000000000000000000005",
    "SignalServiceImpl": "0x0167001000000000000000000000000000000005",
    "SharedResolver": "0x1670010000000000000000000000000000000006",
    "ERC20Vault": "0x1670010000000000000000000000000000000002",
    "BridgedTaikoToken": "0x1670010000000000000000000000000000000007",
    "BridgedTaikoTokenImpl": "0x0167001000000000000000000000000000000007",
    "EtnaStaking": "0x1670010000000000000000000000000000010003",
    "EtnaStakingImpl": "0x0167001000000000000000000000000000010003",
}


def word(value):
    """A 32-byte word holding the integer `value`."""
    return "0x" + format(value, "064x")


def address_word(value):
    """A 20-byte address left-padded to a 32-byte word."""
    return "0x" + value.removeprefix("0x").lower().rjust(64, "0")


def proxy(implementation, owner=OWNER):
    """A stand-in ERC-1967 proxy pointing at `implementation`: initialized, with `owner`."""
    return {"balance": "0x0", "code": PROXY_CODE, "storage": {
        word(0): word(1),
        word(51): address_word(owner),
        IMPLEMENTATION_SLOT: address_word(implementation),
    }}


def predeploys():
    """The nine predeploys of a new Etna devnet: five proxies and the implementations of four, the
    ERC20Vault's being outside the alloc."""
    implementation = {"balance": "0x0", "code": IMPLEMENTATION_CODE}
    accounts = {ADDRESSES["ERC20Vault"]: proxy(ERC20_VAULT_IMPL)}
    for name, owner in (("TaikoAnchor", OWNER), ("SignalService", OWNER),
                        ("EtnaStaking", STAKING_OWNER), ("BridgedTaikoToken", OWNER)):
        accounts[ADDRESSES[name]] = proxy(ADDRESSES[name + "Impl"], owner)
        accounts[ADDRESSES[name + "Impl"]] = dict(implementation)
    return accounts


def config():
    """The generator configuration of the same run, an Etna devnet."""
    return {
        "contractOwner": OWNER,
        "allocSha256": hashlib.sha256(json.dumps(predeploys()).encode()).hexdigest(),
        "chainId": CHAIN_ID,
        "l1ChainId": L1_CHAIN_ID,
        "usesBeaconRoots": True,
        "remoteSignalService": L1_SIGNAL_SERVICE,
        "contractAddresses": dict(ADDRESSES),
        "etna": {
            "inbox": L1_INBOX,
            "l1TaikoToken": L1_TAIKO_TOKEN,
            "stakingOwner": STAKING_OWNER,
            "devnet": True,
        },
    }


def main():
    """Write the inputs to a temporary directory and run the builder CLI on them."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        inputs = Path(directory)
        (inputs / "base.json").write_text(
            json.dumps({"config": {"chainId": CHAIN_ID}, "timestamp": "0x0", "alloc": {}}))
        (inputs / "predeploys.json").write_text(json.dumps(predeploys()))
        (inputs / "config.json").write_text(json.dumps(config()))
        subprocess.run([sys.executable, str(SCRIPT), "--base", str(inputs / "base.json"),
                        "--predeploys", str(inputs / "predeploys.json"),
                        "--predeploy-config", str(inputs / "config.json"),
                        "--l1-signal-service", L1_SIGNAL_SERVICE,
                        "--l1-inbox", L1_INBOX,
                        "--l1-taiko-token", L1_TAIKO_TOKEN,
                        "--output", str(args.output)], check=True)


if __name__ == "__main__":
    main()
