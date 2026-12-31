# Etna contracts

These contracts implement the [Etna specification][spec], except for keys and signatures.
Validator and fallback keys are 40-byte leanSPHINCS keys, and `EtnaStaking` checks signatures through
L2 frame transactions ([EIP-8141](https://eips.ethereum.org/EIPS/eip-8141)). The specification still
has secp256k1 keys. It changes when CometBFT, the L2 execution layer and the guests switch too.

## Choices the spec leaves open

- The Inbox proxy is deployed on `EtnaInbox` with `init(owner)`, as the Unzen Inbox is, so its
  address exists before the `EtnaStaking` that fixes it. `init` sets only the owner. Inbox
  initialization is `activate`, which only the owner can call and which makes the config hash in
  slot 252 nonzero. Until then, besides `activate` and the owner's upgrade, ownership and pause
  calls, only the checkpoint forwarder, which accepts only the Unzen Inbox, can change state. A
  switching network's proxy exists before `ETNA_FORK_TIME` is set, so the scheduling proposal
  calls `upgradeToAndCall(EtnaInbox, activate(...))` with the implementation that holds it.
- The stored fallback key list is a dynamic array at slot 261, after the slots the layout names,
  two words per key from keccak256(261). No anchor witness proves it, and clients do not read it
  as storage: they take the list from `FallbackKeysUpdated` or `getFallbackKeys()` and accept it
  only if its hash equals slot 255.
- `Recovered` carries the new generation and c.
- `setFallbackKeys` and `setMinTotalStake` require initialization and are nonpayable.
- The Inbox and `EtnaStaking` inherit `pause()`, which only their owner can call and which blocks none
  of their operations.
- `genesisSetter` is an Inbox immutable that the config hash does not commit, so a new Inbox
  implementation can replace it before the start write.
- U and the `EtnaStaking` address are Inbox immutables with views, so `activate` computes the config
  hash from them instead of taking it as an input, and a value outside their bounds cannot be
  stored.
- `EtnaStaking` takes no signatures. A caller proves the registration or the two votes in `PROOF`
  frames of the same transaction, so `register` and `slashDoubleSign` fail in every other
  transaction type. `LibEtnaKeys.signedMessage` turns the signed data into the 40-byte message that
  leanSPHINCS signs. CometBFT must use the same function.
- solc has no HASCLAIM, so `EtnaStaking` calls it through `HasClaim`, a Yul contract at a fixed
  address. It goes away once solc supports the instruction.
- `onBlockStart` adds up the penalties of one call and sends them to `slashSink` in one transfer,
  made last. A failing transfer reverts the whole call. Each success updates the snapshot height.
  The first call of a generation and every 128th block also copy the live seats and stake. A failed
  refresh retries on the next successful call without shifting later boundaries.
- The staking storage that the fixed layout does not name (bond records, the key-to-bond lookup,
  the bond count, the seat table, the miss counts, the occupancy bitmap, the last generation, the
  last full store height, the forfeiture flags, `minStake` at T + 400 and the key allowlist at
  T + 401) follows the named words in the same namespace. The last full store height, which the DAO
  compares in RECOV-8-21, has no view: read bits 176 to 223 of the word at T + 398. An upgrade that
  lowers `nMax` needs a migration for any seats and records outside the new range.
- `maxBatchBlocks` is in [1, 8,044]. A landing of B blocks carries B − 1 leaves, and 8,044 is the
  largest B whose calldata, with a 4 KiB proof and every byte priced at Glamsterdam's EIP-7976 floor
  of 64 gas, fits EIP-7825's 2^24 per-transaction gas cap. The cap is an immutable while the calldata
  price is not: a higher floor fits fewer blocks, so leave headroom; a landing of one block carries
  no leaves and always fits.

## Deployment

### Switch from Unzen

For the [switch proposal](../../../docs/etna/SWITCH.md), read the Unzen proxy's `getConfig()`
and set `config.signalService` to the EtnaInbox proxy so the last proofs forward their checkpoints.
Deploy the Unzen implementation with `new Inbox(config, ETNA_FORK_TIME)`. The cutoff is an
immutable L1 timestamp. Verify it through `proposeCutoff()` on the upgraded proxy. The switch
assumes that forced inclusion is already disabled on the Unzen Inbox and that its queue is empty.
The default mainnet and devnet deployments pass zero to keep proposals open.

On L2, `EtnaStaking` needs `HasClaim` at a fixed address, and rejects every registration and every
slash while that address has no code. Compile it with the default settings, send the init code in
`out/layer2/HasClaim.yul/HasClaim.json` to the deterministic deployment proxy
`0x4e59b44847b379578588920cA78FbF26c0B4956C` with a zero salt, then check the result:

```bash
# Must print 0x36601f19018060205f375f8035b45f5260205ff3.
cast code --rpc-url "$L2_RPC" 0xd5b43CaA86dc62a3eA56960E19F8A74fc73d5d32
```

### New network

`script/layer1/etna/DeployEtnaDevnet.s.sol` deploys a new network in the owner-activated order: the
L1 `EtnaSignalService` (`usesBeaconRoots` false) and the Inbox proxy on `EtnaInbox`, then the L2
genesis with `EtnaStaking` fixing that proxy, then the owner's `activate`. As in
`DeployProtocolOnL1`, the SignalService authorizes the deployer until the Inbox proxy exists. The
Inbox has zero `unzenInbox`, `etnaForkTime` and `genesisSetter`; its NatSpec lists every
environment variable. Run from `packages/protocol`:

```bash
export FOUNDRY_PROFILE=layer1 S=script/layer1/etna/DeployEtnaDevnet.s.sol:DeployEtnaDevnet
# REMOTE_SIGNAL_SERVICE is the L2 SignalService predeploy, which must be the generator's address
# for L2_CHAIN_ID; L1_CHAIN_ID must be this L1. ETNA_STAKING is the generator's EtnaStaking proxy
# for L2_CHAIN_ID and ETNA_UNSETTLED_LIMIT the U the genesis will use. Export INBOX_PROXY and
# SIGNAL_SERVICE.
forge script $S --sig 'deployInboxProxy()' --rpc-url "$L1_RPC" --broadcast
# Build the L2 genesis (below) and compute block 0's hash and state root with the EL. Export them,
# the fallback keys and minTotalStake.
forge script $S --sig 'activateInbox()' --rpc-url "$L1_RPC" --broadcast
```

The L2 genesis of a new network needs the Etna L2 predeploys:

- `EtnaStaking` and its token are genesis predeploys: the staking proxy at
  `getConstantAddress(chainId, 10003)` and its implementation at
  `getConstantAddress("0" + chainId, 10003)`, the bridged TAIKO proxy and implementation at
  `getConstantAddress(chainId, 7)` and `getConstantAddress("0" + chainId, 7)`. On chain 167001 these
  are `0x1670010000000000000000000000000000010003`, `0x0167001000000000000000000000000000010003`,
  `0x1670010000000000000000000000000000000007` and `0x0167001000000000000000000000000000000007`.
  The EL, the nodes and both guests build in the staking proxy address for the L2 chain id, and the
  Inbox's config hash commits it. A switching network deploys `EtnaStaking` instead.
- `HasClaim` is a genesis predeploy at `0xd5b43CaA86dc62a3eA56960E19F8A74fc73d5d32`.
- The bridged TAIKO predeploy is `BridgedTaikoToken`, which the L2 ERC20Vault maps to the L1 TAIKO
  token given to the genesis builder. Its `canonical()` is a constant that reports mainnet TAIKO
  (`0x10dea67478c5F8C5E2D90e5E9B26dBe60c54d800` on chain 1) on every chain, devnets included; on a
  devnet, read the ERC20Vault's mapping for the L1 token.
- A devnet genesis (`etna.devnet`) may premint bridged TAIKO to test stakers. That TAIKO is
  unbacked, since no L1 TAIKO is locked for it, and the staking contract counts it at face value.

Start from `test/genesis/data/genesis_config_etna.js`, the example for chain 167001: set `chainId`
to the L2 chain id, `l1ChainId`, `usesBeaconRoots` to `true` (an `etna` block makes the L2
SignalService the `EtnaSignalService`; every block after genesis is an Etna block with a nonzero
EIP-4788 root, so it then accepts no checkpoint; the golden touch key is public, and `false` would
keep the checkpoint store open and never read EIP-4788), `remoteSignalService` to SIGNAL_SERVICE,
and the `etna` block. It holds INBOX_PROXY as `inbox`, the L1 TAIKO token as `l1TaikoToken`, the
staking owner (the DAO's execution address on L2), the slash sink, the registrar that admits
validator keys (a multisig on mainnet; the zero address leaves seat-taking open to every key), every
staking parameter as a decimal string, `unsettledLimit` (U) and `evidenceWindowBlocks`. The example
uses the reference values `minStake` 1,000,000 TAIKO (10^24 base units), `vpUnit` 10^9 and `nMax`
128, `slashBountyBps` and `forfeitBps` 1,000, U 151,200, a 151,200-block evidence window and
`withdrawalDelay` 302,529 L2 blocks, U + 129 + the window. Its `missLimit` 3,600, `missSlashBps`
1,000 and `missReleaseLimit` 10,800, which the shared vectors also use, are not the specification's
references, 21,600 (about one day at 4 s blocks), 100 and 64,800 (about three days). A predeploy
runs no constructor or `init`, so the generator patches the staking immutables into the
implementation's code and writes the owner and `minStake` into the proxy's storage; the DAO can
change `minStake` later with `setMinStake`.
Then run `GENESIS_CONFIG=<config> pnpm genesis:gen` and build the genesis from the base JSON:

```bash
python3 script/layer2/build_etna_genesis.py --base <genesis.json> \
  --predeploys test/genesis/data/genesis_alloc.json \
  --predeploy-config test/genesis/data/genesis_config.json \
  --l1-signal-service "$SIGNAL_SERVICE" --l1-inbox "$INBOX_PROXY" \
  --l1-taiko-token "$L1_TAIKO_TOKEN" --output <file>
```

After booting the EL on the genesis, check the SignalService proxy
(`contractAddresses.SignalService` in the generated config) and the `EtnaStaking` proxy at block 0:

```bash
# Must print true.
cast call --rpc-url "$L2_RPC" --block 0 "$L2_SIGNAL_SERVICE" 'usesBeaconRoots()(bool)'
# Must print INBOX_PROXY.
cast call --rpc-url "$L2_RPC" --block 0 "$ETNA_STAKING" 'inbox()(address)'
```

`deployInboxProxy()` deploys the `EtnaInbox` implementation with ETNA_STAKING and U
(ETNA_UNSETTLED_LIMIT). `activateInbox()` activates the proxy with the fallback keys
(ETNA_FALLBACK_KEYS) and ETNA_MIN_TOTAL_STAKE. Use the same U for the genesis and the Inbox: the
config hash commits it, and the withdrawal bound depends on it.

[spec]: ../../../docs/etna/SPEC.md
