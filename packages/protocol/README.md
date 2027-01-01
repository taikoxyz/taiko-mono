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

To compile the shared, L1, L2, and optimized L1 profiles:

```bash
pnpm compile
```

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

To compile the contracts and generate dummy data for the L2 genesis block from `./test/genesis/data/genesis_config.js` (or from the file that `GENESIS_CONFIG` names):

```bash
pnpm genesis:gen
```

This generates the following JSON files in `./test/genesis/data/`:

- `genesis_alloc.json`: Contains the `alloc` field for the L2 genesis block. Use this in a `geth` or `taiko-geth` genesis block following [this guide](https://geth.ethereum.org/docs/fundamentals/private-network#creating-genesis-block).
- `genesis_storage_layout.json`: Displays the storage layout of the pre-deployed contracts.
- `genesis_config.json`: The configuration that was used, as JSON. The command overwrites the committed file.

To validate the genesis data:

```bash
pnpm genesis:test
```

This runs tests using Docker and `geth` to simulate the L2 genesis block deployment, and generates a `genesis.json` file in `./test/genesis/data/`.

### Generating an Actual Genesis Block

To generate the actual L2 genesis block, create a `genesis.json` file based on `genesis_alloc.json`, following [this guide](https://geth.ethereum.org/docs/fundamentals/private-network#creating-genesis-block).

Next, initialize `taiko-geth` with the generated `genesis.json`:

```bash
geth --datadir ~/taiko-l2-network/node init test/genesis/data/genesis.json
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

This command runs the deployment script located at `script/layer1/core/deploy_protocol_on_l1.sh`, assuming L1 is accessible at `http://localhost:8545`.

## Style Guide

Refer to [CONTRIBUTING.md](../../CONTRIBUTING.md) for code style guidelines.

Before committing code, format and lint it using:

```bash
pnpm fmt:sol
```
