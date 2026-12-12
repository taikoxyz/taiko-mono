# Taiko Protocol

This repository contains the Taiko Based Contestable Rollup (BCR) protocol and supporting tools. The project is managed using `pnpm` and `foundry`.

## Prerequisites

Before compiling the smart contracts, ensure the following are installed and up to date:

- [Foundry](https://book.getfoundry.sh/)
- [pnpm](https://pnpm.io/)

To install dependencies:

```bash
pnpm install
```
Foundryup will automatically update during the post-installation script to the version specified in `.tool-versions`.

## Compilation

Taiko’s protocol is split between Layer 1 (L1) and Layer 2 (L2). The smart contracts need to be compiled and tested separately for each layer:

To compile and generate the storage layout for L1:

```bash
pnpm compile:l1
pnpm layout:l1
```

Similarly, for L2:

```bash
pnpm compile:l2
pnpm layout:l2
```

To compile and generate the storage layout for both layers:

```bash
pnpm compile
pnpm layout
```

## Token authorization during the frame transaction rollout

The L1 `TaikoToken` always enforces the signature restriction. For bridged tokens,
choose the policy at deployment. The flag is immutable and uses no proxy storage.

| Deployment | Constructor arguments | `restrictECDSA()` |
| --- | --- | --- |
| Ethereum TAIKO | `TaikoToken()` | `true` |
| Ethereum bridged ERC20 | `BridgedERC20V2(l1VaultProxy, true)` | `true` |
| Bridged TAIKO on Taiko | `BridgedTaikoToken(l2VaultProxy, false)` | `false` |
| Taiko bridged ERC20 | `BridgedERC20V2(l2VaultProxy, false)` | `false` |

When enabled, `permit` and TAIKO's `delegateBySig` reject signers with code, including
EIP-7702 delegations. A delegated account may have retired its original ECDSA key.
Direct `approve` and `delegate` calls still work. The check uses the signer's code at
execution time. It leaves existing allowances, nonces and third-party tokens unchanged.

To enable the policy later on L2, deploy new implementations with `true` and upgrade
the relevant proxies. Tokens following the ERC20 vault beacon inherit its selected
implementation. Independently managed token proxies need their own upgrade. Verify
`restrictECDSA()` through each proxy after the upgrade.

A wallet can batch an exact vault approval and `ERC20Vault.sendToken` using
[atomic execution](https://eips.ethereum.org/EIPS/eip-5792). For
[frame transactions](https://eips.ethereum.org/EIPS/eip-8141), the wallet must place
both calls in the same atomic group of `SENDER` frames. The vault continues to pull
tokens from `msg.sender`.

## Contract Size Checks

Compile-time contract size warnings are disabled in `foundry.toml`, because large test and script
contracts are never deployed. Deployable contracts must still fit the EIP-170 (24,576-byte runtime)
and EIP-3860 (49,152-byte initcode) limits. Check them with:

```bash
pnpm size:check     # shared, L1 and L2 contracts; also runs in CI
pnpm size:check:l1o # Automata DCAP attestation contracts (via_ir build, slow)
```

Each command prints a size table for the deployable contracts only and fails if any of them exceeds
a limit. Run it before every testnet or mainnet deployment. Run `pnpm size:check:l1o` before
deploying with `DeployAutomataDcapAttestation`.

## Testing

```bash
pnpm test:l1
pnpm test:l2
pnpm test
```

## Layer 2 Genesis Block

### Generating a Dummy Genesis Block

To generate dummy data for the L2 genesis block, create a configuration file at `./test/genesis/data/genesis_config.js` with the following content:

```javascript
module.exports = {
  contractOwner: "0xDf08F82De32B8d460adbE8D72043E3a7e25A3B39",
  chainId: 167,
  seedAccounts: [
    { "0xDf08F82De32B8d460adbE8D72043E3a7e25A3B39": 1024 },
    { "0x79fcdef22feed20eddacbb2587640e45491b757f": 1024 },
  ],
  l1ChainId: 31337,
  ownerSecurityCouncil: "0xDf08F82De32B8d460adbE8D72043E3a7e25A3B39",
  ownerTimelockController: "0xDf08F82De32B8d460adbE8D72043E3a7e25A3B39",
  param1559: {
    gasExcess: 1,
  },
  predeployERC20: true,
};
```

Then compile the L2 contracts and generate the genesis block:

```bash
pnpm compile:l2
pnpm genesis:gen
```

This generates the following JSON files in `./test/genesis/data/`:

- `l2_genesis_alloc.json`: Contains the `alloc` field for the L2 genesis block. Use this in a `geth` or `taiko-geth` genesis block following [this guide](https://geth.ethereum.org/docs/fundamentals/private-network#creating-genesis-block).
- `l2_genesis_storage_layout.json`: Displays the storage layout of the pre-deployed contracts.

To validate the genesis data:

```bash
pnpm genesis:test
```

This runs tests using Docker and `taiko-geth` to simulate the L2 genesis block deployment, and generates a `genesis.json` file in `./test/genesis/data/`.

### Generating an Actual Genesis Block

To generate the actual L2 genesis block, create a `genesis.json` file based on `l2_genesis_alloc.json`, following [this guide](https://geth.ethereum.org/docs/fundamentals/private-network#creating-genesis-block).

Next, initialize `taiko-geth` with the generated `genesis.json`:

```bash
geth --datadir ~/taiko-l2-network/node init test/layer2/genesis/data/genesis.json
geth --datadir ~/taiko-l2-network/node --networkid 167 --http --http.addr 127.0.0.1 --http.port 8552 --http.corsdomain "*"
```

You can retrieve the genesis block hash by attaching to the `geth` instance:

```bash
geth attach ~/taiko-l2-network/node/geth.ipc
```

Then run:

```bash
eth.getBlock(0)
```

Copy the genesis block hash and replace the `L2_GENESIS_HASH` variable in `deploy_protocol_on_l1.sh` with this value.

### Deploying Taiko BCR on Layer 1

To deploy Taiko BCR on L1, start a local L1 network:

```bash
anvil --hardfork cancun
```

Make sure you have sufficient ether for transactions, then deploy the contracts:

```bash
pnpm test:deploy:l1
```

This command runs the deployment script located at `script/deploy_protocol_on_l1.sh`, assuming L1 is accessible at `http://localhost:8545`.

## Style Guide

Refer to [CONTRIBUTING.md](../../CONTRIBUTING.md) for code style guidelines.

Before committing code, format and lint it using:

```bash
pnpm fmt:sol
```
