# Etna contracts

Section numbers refer to the [Etna specification][spec].

## Contracts

L1, in this directory:

- `iface/IEtnaInbox.sol`, `impl/EtnaInbox.sol`: `init` and the Etna start write (spec 10), `land`
  (6.1), governance `recover` (8, 8.3, 8.4), the DAO fallback key set and `minTotalStake` (4.3),
  the rules schedule (10.1) and Inbox slots 258–293 (appendix B).
- `iface/IUnzenProposeCutoff.sol`: the `proposeCutoff()` getter the upgraded Unzen Inbox exposes
  and `setOrigin` reads.
- `impl/EtnaInboxBootstrap.sol`: the Inbox proxy's first implementation; it only sets the owner, so
  the proxy address exists before the L2 `EtnaStaking` that fixes it (10 step 1).

L2 and shared, under `contracts/`:

- `layer2/etna/iface/IEtnaStaking.sol`, `layer2/etna/EtnaStaking.sol`: bonds, seats, the
  block-start call `onBlockStart`, double-sign slashing and DAO forfeiture (4.1, 4.2, 4.4), the
  owner's `minStake` setter, the registrar's consensus-key allowlist and the staking storage of
  appendix B. The interface has no imports, so clients can copy it.
- `layer2/etna/libs/LibCometVote.sol`: `chainDomain`, the 48-byte CometBFT `chain_id` and the
  CometBFT v0.40.1 vote sign bytes that double-sign evidence is checked against (3.1, 4.1,
  appendix A).
- `shared/signal/EtnaSignalService.sol`: the root-only SignalService that L1 and L2 share; the
  immutable `usesBeaconRoots` is false on L1 and true on L2.
- `shared/etna/LibEtnaKeys.sol`: 33-byte secp256k1 key decompression, `ckAddr` and 65-byte low-s
  signature recovery, for staking registration and double-sign checks and for the Inbox's fallback
  key checks (4.1, 4.3, appendix A).

## Choices the spec leaves open

- The Inbox proxy starts on `EtnaInboxBootstrap`, so its address exists before the `EtnaStaking`
  that fixes it. The owner then calls `upgradeToAndCall(EtnaInbox, init(...))`, and `init` also
  requires the owner. Slot 258 then reads 3.
- The stored fallback key list is a dynamic array at slot 275, which appendix B leaves unused, two
  words per key from keccak256(275). No anchor witness proves it, and clients do not read it as
  storage: they take the list from `FallbackKeysUpdated` or `getFallbackKeys()` and accept it only
  if its hash equals slot 278.
- The events: `FallbackKeysUpdated(bytes32 indexed fallbackKeysHash, FallbackKey[] keys)` and
  `MinTotalStakeUpdated(uint256 value)`, which `init` emits in that order, as the setters would;
  `Landed` carries `VERSION = 1`; `Recovered` carries the new generation, c, R's number and
  timestamp and the new origin's fallback key hash.
- Both setters require initialization, take the Inbox lock, ignore pause and are nonpayable.
- `originMultisig` is an Inbox immutable that the config hash does not commit, so a new Inbox
  implementation can replace it before the start write.
- U and the `EtnaStaking` address are Inbox immutables with views, so `init` computes the config
  hash from them instead of taking it as an input, and a value outside the spec bounds cannot be
  stored.
- The first three fields of a slot 290 origin record are each below 2^48.
- `onBlockStart` adds up the penalties of one call and sends them to `slashSink` in one transfer,
  made last. A failing transfer reverts the whole call. Each success updates the snapshot height.
  The first call of a generation and every 128th block also copy the live seats and stake. A failed
  refresh retries on the next successful call without shifting later boundaries.
- `withdrawalDelay ≥ U + 129 + the evidence window` is a deployment bound that no contract checks,
  since no single contract sees both U and the delay. The genesis generator checks it.
- Evidence votes have type 1 or 2, a height in [1, 2^63), a round below 2^31 and a 65-byte low-s
  signature with V in {0, 1}. Their timestamp seconds are an int64 and their nanoseconds an int32,
  each with any value and no range check, so double-sign evidence is accepted even at a timestamp
  stock CometBFT would not sign.
- The staking storage that appendix B does not name (bond records, the key-to-bond lookup, the bond
  count, the seat table, the miss counts, the occupancy bitmap, the last generation, the last full
  store height, the forfeiture flags, `minStake` at T + 400, `cleanSeats` at T + 401, the key
  allowlist at T + 402 and its epoch at T + 403) follows the named words in the same namespace.
- `cleanSeats` marks the snapshot records that still match their live seats, and a full store
  rewrites only the others. A seat or stake change clears that seat's bit, and `_authorizeUpgrade`
  clears every bit, so the first due full store after an upgrade refreshes every power. An upgrade
  that lowers `nMax` needs a migration for any seats and records outside the new range.
- `maxBatchBlocks` is in [1, 12,953]. A landing of B blocks carries B − 1 leaves, and 12,953 is the
  largest B whose calldata, with a 4 KiB proof and every byte priced at today's EIP-7623 floor of 40
  gas, fits EIP-7825's 2^24 per-transaction gas cap. The cap is an immutable while the calldata
  price is not: a higher floor fits fewer blocks, so leave headroom; a landing of one block carries
  no leaves and always fits.

## Deployment

### New network

`script/layer1/etna/DeployEtnaDevnet.s.sol` deploys a new network in the owner-initialized order: the
Inbox proxy on its bootstrap with the L1 `EtnaSignalService` (`usesBeaconRoots` false), then the L2
genesis with `EtnaStaking` fixing that proxy, then the owner's `upgradeToAndCall` with `init`. The
Inbox has zero `unzenInbox`, `etnaForkTime` and `originMultisig`; its NatSpec lists every
environment variable. Run from `packages/protocol`:

```bash
export FOUNDRY_PROFILE=layer1 S=script/layer1/etna/DeployEtnaDevnet.s.sol:DeployEtnaDevnet
# REMOTE_SIGNAL_SERVICE is the L2 SignalService predeploy, which must be the generator's address
# for L2_CHAIN_ID; L1_CHAIN_ID must be this L1. Export INBOX_PROXY and SIGNAL_SERVICE.
forge script $S --sig 'deployInboxProxy()' --rpc-url "$L1_RPC" --broadcast
# Build the L2 genesis (below) and compute block 0's hash and state root with the EL. Export
# ETNA_STAKING, the generator's EtnaStaking proxy for L2_CHAIN_ID, the fallback keys and
# minTotalStake, and ETNA_UNSETTLED_LIMIT, the U the genesis used.
forge script $S --sig 'deployInbox()' --rpc-url "$L1_RPC" --broadcast
```

`FOUNDRY_PROFILE=layer1 forge test --match-path test/layer1/etna/DeployEtnaDevnet.t.sol` runs the
script end to end.

The L2 genesis of a new network needs the Etna L2 predeploys:

- `EtnaStaking` and its token are genesis predeploys: the staking proxy at
  `getConstantAddress(chainId, 10003)` and its implementation at
  `getConstantAddress("0" + chainId, 10003)`, the bridged TAIKO proxy and implementation at
  `getConstantAddress(chainId, 7)` and `getConstantAddress("0" + chainId, 7)`. On chain 167001 these
  are `0x1670010000000000000000000000000000010003`, `0x0167001000000000000000000000000000010003`,
  `0x1670010000000000000000000000000000000007` and `0x0167001000000000000000000000000000000007`.
  The EL, the nodes and both guests build in the staking proxy address for the L2 chain id, and the
  Inbox's config hash commits it. A switching network deploys `EtnaStaking` instead.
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

`deployInbox()` deploys the `EtnaInbox` implementation over SIGNAL_SERVICE with ETNA_STAKING and U
(ETNA_UNSETTLED_LIMIT, 151,200 if unset, empty or zero), then upgrades and initializes the proxy
with the fallback keys (ETNA_FALLBACK_KEYS) and ETNA_MIN_TOTAL_STAKE if the deployer owns it, or
logs that call for the owner. Use the same U for the genesis and the Inbox: the config hash commits
it, and the withdrawal bound depends on it. No contract checks two spec 11 bounds. The operator must
set `withdrawalDelay` to at least U + 129 + an evidence window that covers getting a double-sign
report included, detecting a bad landing and executing its rollback (suggested no less than seven
days). The operator must also set `MAX_ANCHOR_AGE` above the L1 finality delay. That delay is the
age the newest finalized L1 block reaches just before the next finalization while L1 finalizes on
schedule (three epochs, 1152 s, on Ethereum), plus the deployment's allowance for slots missed at
an epoch boundary and for nodes' delay in importing that finalization.
`init` checks only the 1152 s floor, and on Ethereum 1152 s itself is too low. So that
proposers can keep an anchor until the next multiple of 64 (CONS-3.3-4), a deployment also adds
the time 64 blocks take (256 s at 4-second blocks), with an allowance for slower blocks and for
a proposer that picks an earlier finalized block (spec 11, PARAM-11-5); a value without this
addition is valid, and anchors then move sooner, when they age out. `forfeitBps` is an explicit
deployment input in [1, 10,000], with no production default. The deployment manifest must also pin
independent `C_CAP_MIN` and a conservative per-TAIKO `P_REF` in the same currency, with its source,
haircut, expiry, review frequency and responsible owner, from which the DAO chooses `minTotalStake`.
These are launch acceptance checks, not a price oracle or a consensus or signing gate; see SPEC 4.3,
4.4 and 11 and ACCEPTANCE 4.

## Tests

Run from `packages/protocol`:

```bash
pnpm test:l1 --match-contract 'Etna'
FOUNDRY_INVARIANT_RUNS=256 pnpm test:l1 --match-contract 'Etna.*Invariant'
pnpm test:l2 --match-contract 'Etna|LibCometVote'
FOUNDRY_INVARIANT_RUNS=256 pnpm test:l2 --match-contract 'EtnaStaking.*Invariant'
pnpm test:shared --match-contract 'SignalService|LibEtnaKeys'
FOUNDRY_PROFILE=layer1o forge build
python3 -m unittest discover -s test/layer2/core -p 'test_etna_genesis.py'
```

The gas suites write `snapshots/*.json` with `FORGE_SNAPSHOT_EMIT=true`, and `pnpm snapshot:l1`
writes `gas-reports/layer1-contracts.txt`. `EtnaStakingGas.t.sol` measures each staking transaction
with all 128 seats held, `setMinStake` releasing all 128, and the block-start call with every seat
penalized, released or both. The proxy gets 40,000,000 gas. CI runs the same Osaka bytecode on
Amsterdam to cover the cost of writing a full snapshot into empty storage. The cold-call regression
limits are 8,000,000 gas on Osaka and 33,000,000 on Amsterdam, before refunds with `TestERC20`.
Measure the deployed `BridgedTaikoToken` and both proof guests separately.

The suite also checks that the `EtnaStaking` implementation fits EIP-170, bounds the proxy's
distinct storage slots by 14 fixed words plus at most 7 per seat and counts the token's slots
separately. `EtnaInboxGas.t.sol` measures landings of 300 and 3,600 blocks, `recover`,
`setFallbackKeys` and `init`. Recovery with 128 fallback keys and `init` with 128 keys must fit
EIP-7825's 2^24 with `DAO_PATH_EXTRA` (7,250,000) added for the DAO path.

The DAO path tests skip without an L1 archive RPC and run only by hand. With one, they send the
recovery that sets 128 fallback keys through the live Aragon DAO, its optimistic token voting plugin
and the Standard and Emergency Multisigs on a mainnet fork, require each transaction to fit 2^24
and require each step to add at most `DAO_PATH_EXTRA` to the controller-only transaction. Re-run
them when the recovery payload, the fork block or the DAO stack changes:

```bash
L1_FORK_URL=<l1 archive rpc> FOUNDRY_PROFILE=layer1 \
  forge test --match-path test/layer1/etna/EtnaRecoveryDaoPathGas.t.sol -vv
```

`testdata/etna_vectors/README.md` explains how to regenerate the vectors.

[spec]: ../../../docs/etna/SPEC.md
