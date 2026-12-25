#!/usr/bin/env python3
"""Build an Etna genesis for a new network.

Overlays the `pnpm genesis:gen` predeploys and the EIP-4788 and EIP-2935 system contracts on the
base genesis and drops its stateRoot. Moves the devnet genesis to another chain id without 167001's
predeploys. Refuses inputs that disagree with each other, or an L2 SignalService without
`usesBeaconRoots`; `pnpm genesis:gen` checks the rest.
"""

import argparse
import copy
import hashlib
import json
from pathlib import Path
import re
import sys

ROOTS = "0x000f3df6d732807ef1319fb7b8bb8522d0beac02"
HISTORY = "0x0000f90827f1c53a10cb7a02335b175320002935"
# Canonical runtimes copied from taikoxyz/alethia-reth at
# 1e25b4849259320fca1123de362bc38b0b090ece:crates/node/tests/fixtures/etna-genesis.json.
ROOTS_RUNTIME = "0x3373fffffffffffffffffffffffffffffffffffffffe14604d57602036146024575f5ffd5b5f35801560495762001fff810690815414603c575f5ffd5b62001fff01545f5260205ff35b5f5ffd5b62001fff42064281555f359062001fff015500"
HISTORY_RUNTIME = "0x3373fffffffffffffffffffffffffffffffffffffffe14604657602036036042575f35600143038111604257611fff81430311604257611fff9006545f5260205ff35b5f5ffd5b5f35611fff60014303065500"
# alethia-reth rejects any other genesis account key.
ACCOUNT_FIELDS = ("balance", "nonce", "code", "storage")
GENERATOR_FIELDS = ("contractName",)
DEVNET_CHAIN_ID = 167001


def address(value):
    if not isinstance(value, str):
        raise ValueError("address must be a string")
    value = value.lower().removeprefix("0x")
    if not re.fullmatch(r"[0-9a-f]{40}", value):
        raise ValueError("alloc addresses must contain exactly 20 hex bytes")
    return "0x" + value


def word(value, label):
    if not isinstance(value, str) or not re.fullmatch(r"0x[0-9a-fA-F]{1,64}", value):
        raise ValueError(label + " must be a 0x-prefixed hex string of at most 32 bytes")
    return "0x" + value[2:].lower().rjust(64, "0")


def genesis_account(account, label):
    if not isinstance(account, dict):
        raise ValueError(label + " must be an object")
    unknown = sorted(set(account) - set(ACCOUNT_FIELDS) - set(GENERATOR_FIELDS))
    if unknown:
        raise ValueError(label + " has unknown fields: " + ", ".join(unknown))
    if "balance" not in account:
        raise ValueError(label + " has no balance")
    result = {key: account[key] for key in ACCOUNT_FIELDS if key in account}
    if "code" in result:
        code = result["code"]
        if not isinstance(code, str) or not re.fullmatch(r"0x(?:[0-9a-fA-F]{2})*", code):
            raise ValueError(label + " code must be 0x-prefixed hex bytes")
        result["code"] = code.lower()
    if "storage" in result:
        storage = {}
        for key, value in result["storage"].items():
            slot = word(key, label + " storage key")
            storage[slot] = word(value, label + " storage value")
        result["storage"] = storage
    return result


def normalized_alloc(alloc):
    result = {}
    for key, account in alloc.items():
        normalized = address(key)
        result[normalized] = account
    return result


def relabel_devnet(genesis, chain_id):
    if genesis.get("config", {}).get("chainId") != DEVNET_CHAIN_ID or chain_id == DEVNET_CHAIN_ID:
        return
    genesis["config"]["chainId"] = chain_id
    devnet_predeploy = re.compile(f"0x0?{DEVNET_CHAIN_ID}0{{20}}")
    genesis["alloc"] = {
        key: account for key, account in genesis.get("alloc", {}).items()
        if not devnet_predeploy.match(address(key))
    }


def check_inputs(base, alloc, config, l1_signal_service, l1_inbox, l1_taiko_token):
    if base.get("config", {}).get("chainId") != config.get("chainId"):
        raise ValueError("predeploy config: chainId differs from the base genesis chain id")
    if config.get("usesBeaconRoots") is not True:
        raise ValueError("predeploy config: usesBeaconRoots must be true on a new Etna network; "
                         "set it in the Etna configuration and rerun `pnpm genesis:gen`")
    for name in ("EtnaStaking", "EtnaStakingImpl", "SignalService", "SignalServiceImpl",
                 "BridgedTaikoToken", "BridgedTaikoTokenImpl"):
        target = address(config.get("contractAddresses", {}).get(name))
        if alloc.get(target, {}).get("code", "0x") in ("", "0x"):
            raise ValueError(f"missing predeploy code for {name} at {target}")
    etna = config.get("etna", {})
    for flag, value, key, configured in (
        ("--l1-signal-service", l1_signal_service, "remoteSignalService",
         config.get("remoteSignalService")),
        ("--l1-inbox", l1_inbox, "etna.inbox", etna.get("inbox")),
        ("--l1-taiko-token", l1_taiko_token, "etna.l1TaikoToken", etna.get("l1TaikoToken")),
    ):
        if str(configured).lower() != value.lower():
            raise ValueError("predeploy config: " + key + " " + str(configured) + " is not the "
                             + flag + " " + value)
    owner = str(etna.get("stakingOwner")).lower()
    if etna.get("devnet") is not True and alloc.get(owner, {}).get("code", "0x") in ("", "0x"):
        raise ValueError("predeploy config: etna.stakingOwner " + owner + " holds no code in the "
                         "genesis; outside a devnet it must be the DAO's execution address on L2, "
                         "a contract")


def build(base, predeploys, predeploy_config, l1_signal_service, l1_inbox, l1_taiko_token):
    genesis = copy.deepcopy(base)
    genesis.pop("stateRoot", None)
    relabel_devnet(genesis, predeploy_config.get("chainId"))
    alloc = normalized_alloc(genesis.get("alloc", {}))
    alloc.update({
        key: genesis_account(account, "predeploy " + key)
        for key, account in normalized_alloc(copy.deepcopy(predeploys)).items()
    })
    for target, deployed in ((ROOTS, ROOTS_RUNTIME), (HISTORY, HISTORY_RUNTIME)):
        alloc[target] = {"balance": "0x0", "nonce": "0x1", "code": deployed}
    check_inputs(genesis, alloc, predeploy_config, l1_signal_service, l1_inbox, l1_taiko_token)
    genesis["alloc"] = alloc
    return genesis


def write(genesis, output):
    Path(output).write_text(json.dumps(genesis, sort_keys=True, indent=2) + "\n")


def load(path):
    return json.loads(Path(path).read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path, required=True, help="canonical devnet genesis JSON")
    parser.add_argument(
        "--predeploys", type=Path, required=True,
        help="test/genesis/data/genesis_alloc.json from `pnpm genesis:gen`",
    )
    parser.add_argument(
        "--predeploy-config", type=Path, required=True,
        help="test/genesis/data/genesis_config.json from the same `pnpm genesis:gen` run",
    )
    parser.add_argument(
        "--l1-signal-service", required=True,
        help="the deployed L1 SignalService proxy (SIGNAL_SERVICE from deployInboxProxy())",
    )
    parser.add_argument(
        "--l1-inbox", required=True,
        help="the deployed Etna Inbox proxy on L1 (INBOX_PROXY from deployInboxProxy()), which "
             "EtnaStaking's chain domain binds",
    )
    parser.add_argument(
        "--l1-taiko-token", required=True,
        help="the TAIKO token on L1, which the L2 ERC20Vault maps to the bridged TAIKO predeploy",
    )
    parser.add_argument(
        "--output", type=Path, required=True,
        help="the genesis to write; must differ from all inputs. An existing output is removed first",
    )
    args = parser.parse_args()
    try:
        inputs = (args.base, args.predeploys, args.predeploy_config)
        if args.output.exists() and any(args.output.samefile(path) for path in inputs):
            raise ValueError("--output must differ from all inputs")
        args.output.unlink(missing_ok=True)
        config = load(args.predeploy_config)
        alloc = args.predeploys.read_bytes()
        if hashlib.sha256(alloc).hexdigest() != config.get("allocSha256"):
            raise ValueError("alloc does not match predeploy config; rerun `pnpm genesis:gen`")
        genesis = build(
            load(args.base), json.loads(alloc), config,
            args.l1_signal_service, args.l1_inbox, args.l1_taiko_token,
        )
        write(genesis, args.output)
    except (OSError, ValueError) as error:
        sys.exit("build_etna_genesis.py: error: " + str(error))


if __name__ == "__main__":
    main()
