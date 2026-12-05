# Etna contracts

Etna is a proof-of-stake validity rollup. TAIKO stakers bonded on L2, or a DAO fallback key set when
their stake cannot sign, order and finalize L2 blocks with stock CometBFT; anyone can land a proven
batch on L1, and L1 recognizes only landed checkpoints. These are its L1 Inbox, its L2 staking
contract `EtnaStaking` and the other L2 changes listed under
[Anchorless L2 contracts](#anchorless-l2-contracts). Section numbers refer to the
[Etna PoS + ZK design specification][spec]; appendix A is its encodings and appendix B its storage
layout.

## Contracts

L1, in this directory:

- `iface/IEtnaInbox.sol`, `impl/EtnaInbox.sol`: `init` and the Etna start write (spec 10), `land`
  (6.1), the forced inclusion queue and the protocol fee sweep (7.1), governance `recover` (8, 8.3,
  8.4), the DAO fallback key set and `minTotalStake` (4.3), the rules schedule (10.1) and Inbox
  slots 258–293 (appendix B).
- `iface/IUnzenProposeCutoff.sol`: the `proposeCutoff()` getter the upgraded Unzen Inbox
  (`layer1/core/impl/InboxWithEtnaCutoffs.sol`) exposes and `setOrigin` reads.
- `impl/EtnaInboxBootstrap.sol`: the Inbox proxy's first implementation; it only sets the owner, so
  the proxy address exists before the L2 `EtnaStaking` that fixes it (10 step 1).
- `libs/LibEtnaForcedInclusion.sol`: the forced inclusion queue storage and fee (7.1).
- `switch/EtnaSwitchGuard.sol`: the reverting checks the switch proposals call (SWITCH.md sections
  3 and 7).

L2 and shared, under `contracts/`:

- `layer2/etna/iface/IEtnaStaking.sol`, `layer2/etna/EtnaStaking.sol`: bonds, seats, the
  block-start call `onBlockStart`, double-sign slashing and DAO forfeiture (4.1, 4.2, 4.4) and the
  staking storage of appendix B. The interface has no imports, so clients can copy it.
- `layer2/etna/EtnaStakingDeployer.sol`: a constructor-only contract whose creation through a CREATE2
  factory deploys the `EtnaStaking` implementation and its initialized proxy in one transaction (10
  step 1).
- `layer2/etna/libs/LibCometVote.sol`: `chainDomain`, the 48-byte CometBFT `chain_id` and the
  CometBFT v0.40.0 vote sign bytes that double-sign evidence is checked against (3.1, 4.1,
  appendix A).
- `shared/signal/EtnaSignalService.sol`: the root-only SignalService that L1 and L2 share (see
  [Anchorless L2 contracts](#anchorless-l2-contracts)).
- `shared/etna/LibEtnaKeys.sol`: 33-byte secp256k1 key decompression, `ckAddr` and 65-byte low-s
  signature recovery, for staking registration and double-sign checks and for the Inbox's fallback
  key checks (4.1, 4.3, appendix A).

## EtnaInbox

- `init(params)`: owner only, sent through `upgradeToAndCall` from the bootstrap implementation.
  Its checks are no proof that every historic mapping key is empty; bootstrap creation and
  privileged upgrade history must also be checked.
- `land(input, leaves, proof)`: the spec 6.1 reference Solidity, check for check. The reference's
  `isValidLanding(p)` is the written-record check: these contracts have no verifier-failure
  rollback, so no written record is voided.

`land`, `recover`, `invalidateRecoveryNonce`, `setOrigin`, `scheduleRules`, `scheduleStop`,
`setFallbackKeys`, `setMinTotalStake`, `saveForcedInclusion` and `sweepProtocolFees` share one
reentrancy lock. Pause affects none of the Inbox's entry points (spec 1 requires this for `land` and
`saveForcedInclusion`). Only `saveForcedInclusion` accepts ETH; `upgradeToAndCall` rejects it too.
If a landing changes `c` after recovery is authorized, recheck the recovery conditions and seek
fresh authorization for the current tuple. Maintain an accepted proof combination covering the
required rulesets throughout.

## EtnaStaking

`EtnaStaking` is an upgradeable L2 proxy whose owner is the DAO's execution address on L2. Its stake
is bridged TAIKO, the immutable `token`. Every parameter is an immutable that the constructor
checks: the L1 chain id and `inbox`, the Etna Inbox proxy, which the double-sign chain domain binds;
`vpUnit` at least 867,361,738 and `minStake` at least `vpUnit`; `nMax` in [1, 128];
1 ≤ `missLimit` ≤ `missReleaseLimit` ≤ 65,535; `missSlashBps` and `forfeitBps` in [1, 10,000];
`slashBountyBps` below 10,000; `withdrawalDelay` in [1, 2^48) L2 blocks; and a non-zero `slashSink`
other than `token` (`SlashSinkIsToken`), since a bridged token may refuse transfers to its own
address, which would make every slash, forfeiture and penalty revert.

- No entry point is affected by pause, `onBlockStart` included.
- On a new network both `EtnaStaking` and its token are genesis predeploys: the staking proxy at
  `getConstantAddress(chainId, 10003)` and its implementation at
  `getConstantAddress("0" + chainId, 10003)`, the bridged TAIKO proxy and implementation at
  `getConstantAddress(chainId, 7)` and `getConstantAddress("0" + chainId, 7)`. On chain 167001 these
  are `0x1670010000000000000000000000000000010003`, `0x0167001000000000000000000000000000010003`,
  `0x1670010000000000000000000000000000000007` and `0x0167001000000000000000000000000000000007`.
  The EL, the nodes and both guests build in the staking proxy address for the L2 chain id, and the
  Inbox's config hash commits it. A switching network deploys `EtnaStaking` with `DeployEtnaStaking`
  instead.
- The bridged TAIKO predeploy is `BridgedTaikoToken`, which the L2 ERC20Vault maps to the L1 TAIKO
  token given to the genesis builder. Its `canonical()` is a constant that reports mainnet TAIKO
  (`0x10dea67478c5F8C5E2D90e5E9B26dBe60c54d800` on chain 1) on every chain, devnets included; on a
  devnet, read the ERC20Vault's mapping for the L1 token.
- A devnet genesis may premint bridged TAIKO to test stakers. That TAIKO is unbacked, since no L1
  TAIKO is locked for it, and the staking contract counts it at face value. The generator writes a
  premint only with `etna.devnet` set, refuses that flag on chains 167000, 167009 and 167013, and
  caps the premint at TAIKO's 10^27 supply.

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
  timestamp, the new origin's fallback key hash and the blanked indices.
- Both setters require initialization, take the Inbox lock, ignore pause and are nonpayable.
- `originMultisig` is an Inbox immutable that the config hash does not commit, so a new Inbox
  implementation can replace it before the start write.
- U and the `EtnaStaking` address are Inbox immutables with views, so `init` computes the config
  hash from them instead of taking it as an input, and a value outside the spec bounds cannot be
  stored.
- The first three fields of a slot 290 origin record are each below 2^48.
- `onBlockStart` adds up the penalties of one call and sends them to `slashSink` in one transfer,
  made last. A failing transfer reverts the whole call, which is the spec's failure path.
- `withdrawalDelay ≥ U + 2 + the evidence window` is a deployment bound that no contract checks,
  since no single contract sees both U and the delay: `DeployEtnaStaking`, the readiness builder and
  the genesis generator and builder check it, from U and an explicit evidence window in L2 blocks.
- Evidence votes have type 1 or 2, a height in [1, 2^63), a round below 2^31 and a 65-byte low-s
  signature with V in {0, 1}. Their timestamp seconds are an int64 and their nanoseconds an int32,
  each with any value and no range check, so double-sign evidence is accepted even at a timestamp
  stock CometBFT would not sign.
- The staking storage that appendix B does not name (bond records, the key-to-bond lookup, the bond
  count, the seat table, the miss counts, the occupancy bitmap, the last generation and the
  forfeiture flags) follows the named words in the same namespace.
- `maxBatchBlocks` is in [1, 12,952]. A landing of B blocks carries B − 1 leaves, and 12,952 is the
  largest B whose calldata, with a 4 KiB proof and every byte priced at today's EIP-7623 floor of 40
  gas, fits EIP-7825's 2^24 per-transaction gas cap. The cap is an immutable while the calldata
  price is not: a higher floor fits fewer blocks, so leave headroom; a landing of one block carries
  no leaves and always fits.

## Storage

- Inbox: appendix B exactly. The named slots are 258, 268–274, 278–282, 285, 290, 292 and 293;
  reserved slots 283, 284, 286–289 and 291 are never read or written, slot 275 holds the fallback
  key list, and slots 251–257, 259–267, 276 and 277 are unused padding. Each slot-285 mapping value
  has three words: the packed parent/generation/head, the EL hash and the Comet hash. The record's
  `head` is the forced-inclusion cursor at that height (the spec's "FI cursor"); the Inbox queue
  head (slot 281) equals it once that height is the checkpoint. Each slot-290 origin has five words:
  the start height, the L1 block, its timestamp, the fallback key hash and the slot 282 word as it
  was when the record was written, packed the same way: `forcedInclusionDelay` in bits 0–47 and
  `maxAnchorAge` in bits 48–95. Nodes and guests take a generation's two values from that word,
  never from slot 282, which only an Inbox upgrade rewrites and which reaches blocks only through
  the next origin record written.
- EtnaStaking: the ERC-7201 namespace `taiko.etna.staking` with base T =
  `0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19e00`. Nodes and guests read only
  `snapshotHeight`, the whole word at T; `snapshotTotalStake` at T + 1; the key-to-seat mapping at
  T + 2, whose element for a key is at `keccak256(abi.encode(ckAddr, T + 2))` and packs [holdsSeat,
  seat]; and the 128 snapshot seat records, record s at T + 3 + 2s (`ckX`) and T + 4 + 2s
  ([ckPrefix, power]) whatever `nMax` is. On a switching network they also check the proxy's
  EIP-1967 implementation slot at S. The rest of the namespace, from T + 259 on, is the contract's
  own.
- Packed words lay out their fields from the least-significant bit. Every field of an Inbox packed
  word takes 48 bits. Of the `EtnaStaking` words above, the key-to-seat element packs `holdsSeat`
  and `seat` in 8 bits each and record word 2 packs `ckPrefix` in 8 bits and `power` in 64. A value
  too wide for one of these fields reverts. `EtnaStaking`'s own state, from T + 259 on, uses other
  widths.
- The machine-readable layout is the `layout` section of `testdata/etna_vectors/vectors.json` for
  the Inbox (every slot, mapping derivation and packing table) and its `staking_layout` section for
  `EtnaStaking`; `EtnaVectors.t.sol` and `EtnaStakingVectors.t.sol` check the contracts against
  them. `impl/EtnaInbox_Layout.sol` and `layer2/etna/EtnaStaking_Layout.sol` are generated by
  `pnpm layout:l1` and `pnpm layout:l2`.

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

The L2 genesis of a new network needs the Etna L2 predeploys. Start from
`test/genesis/data/genesis_config_etna.js`, the example for chain 167001: set `chainId` to the L2
chain id, `l1ChainId`, `usesBeaconRoots` to `true` (an `etna` block makes the L2 SignalService the
`EtnaSignalService`; every block after genesis is an Etna block with a nonzero EIP-4788 root, so it
then accepts no checkpoint; the golden touch key is public, and `false` would keep the checkpoint
store open and never read EIP-4788),
`remoteSignalService` to SIGNAL_SERVICE, and the `etna` block. It holds INBOX_PROXY as `inbox`, the
L1 TAIKO token as `l1TaikoToken`, the staking owner (the DAO's execution address on L2), the slash
sink, every staking parameter as a decimal string, `unsettledLimit` (U) and `evidenceWindowBlocks`.
The example uses the reference values `minStake` 1,000,000 TAIKO (10^24 base units), `vpUnit` 10^9
and `nMax` 128, `slashBountyBps` and `forfeitBps` 1,000, U 151,200, a 151,200-block evidence
window and `withdrawalDelay` 302,402 L2 blocks, U + 2 + the window. Its `missLimit` 3,600,
`missSlashBps` 1,000 and `missReleaseLimit` 10,800, which the shared vectors also use, are not the
specification's references, 21,600 (about one day at 4 s blocks), 100 and 64,800 (about three days);
`DeployEtnaStaking` defaults to those. The generator refuses a `withdrawalDelay` below
`unsettledLimit + 2 + evidenceWindowBlocks` and everything the `EtnaStaking` constructor would
refuse. Then run `GENESIS_CONFIG=<config> pnpm genesis:gen` and build the genesis from the base
JSON:

```bash
python3 script/layer2/build_etna_genesis.py --base <genesis.json> \
  --predeploys test/genesis/data/genesis_alloc.json \
  --predeploy-config test/genesis/data/genesis_config.json \
  --l1-signal-service "$SIGNAL_SERVICE" --l1-inbox "$INBOX_PROXY" \
  --l1-taiko-token "$L1_TAIKO_TOKEN" --output <file>
```

`pnpm genesis:test` (CI's genesis job) runs the builder on real generator output; its docstring
(`--help`) lists what it checks. After booting the EL on the genesis, also check the
SignalService proxy (`contractAddresses.SignalService` in the generated config) and the
`EtnaStaking` proxy at block 0:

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
it, and the withdrawal bound depends on it. No contract checks two spec 11 bounds. The tooling
checks that `withdrawalDelay` is at least U + 2 + the evidence window it is given, but the operator
must choose a window that covers getting a double-sign report included through forced inclusion and
detecting a bad landing and executing its rollback (suggested no less than seven days). The
operator must also set `MAX_ANCHOR_AGE` above the L1 finality delay. That delay is the age
the newest finalized L1 block reaches just before the next finalization while L1 finalizes on
schedule (three epochs, 1152 s, on Ethereum), plus the deployment's allowance for slots missed at an
epoch boundary and for nodes' delay in importing that finalization; `init` checks only the 1152 s
floor, and on Ethereum 1152 s itself is too low. So that proposers can keep an anchor until the
next multiple of 1,024 (CONS-3.3-4), a deployment also adds the time 1,024 blocks take (4,096 s at
4-second blocks), with an allowance for slower blocks and for a proposer that picks an earlier
finalized block (spec 11, PARAM-11-5); a value without this addition is valid, and anchors then move
sooner, when they age out. `forfeitBps` is an explicit deployment input in [1,
10,000], with no production default. The deployment manifest must also pin independent `C_CAP_MIN`
and a conservative per-TAIKO `P_REF` in the same currency, with its source, haircut, expiry, review
frequency and responsible owner, from which the DAO chooses `minTotalStake`. These are launch
acceptance checks, not a price oracle or a consensus or signing gate; see SPEC 4.3, 4.4 and 11 and
ACCEPTANCE 4.

### Switching network

On a network that switches from Unzen, `script/layer2/etna/DeployEtnaStaking.s.sol` deploys
`EtnaStaking` on L2 before `ETNA_FORK_TIME`, in one transaction to the CREATE2 factory: it creates
an `EtnaStakingDeployer`, whose constructor creates the implementation and the proxy and initializes
the proxy with CONTRACT_OWNER, the DAO's execution address on L2, so no one else can initialize it.
`predict` gives the three addresses in advance. The EL, the nodes and both guests build in the proxy
and implementation addresses, so take them from the build that is released: any byte change to
`EtnaStakingDeployer`, `EtnaStaking` or `ERC1967Proxy`, metadata included, moves both. The script
reads the configuration through `LibEtnaStakingEnv`, defaults `minStake` to 1,000,000 TAIKO and
refuses a `withdrawalDelay` below U + 2 + EVIDENCE_WINDOW_BLOCKS.
[The switch scripts](#switching-from-unzen) list its inputs and the readiness builder's checks of
the deployment.

## Anchorless L2 contracts

These implement [ANCHORLESS.md][anchorless] sections 4 and 8.

- `shared/signal/EtnaSignalService.sol`: one implementation for L1 and L2, extending
  `SignalService` through its checkpoint hooks, with one syncer each and the immutable
  `usesBeaconRoots`, false on L1 and true on L2. `SignalService` itself keeps the Unzen behaviour
  for the networks that do not switch.
- `layer2/core/Anchor.sol` needs no Etna change (ANCHORLESS.md section 8).
- `layer2/etna/EtnaSignalServiceUpgradeGuard.sol`: the read-only helper the readiness L2 message
  calls (SWITCH.md section 3). `checkBeforeUpgrade(proxy, preEtnaImpl)` requires the pre-Etna
  implementation, the canonical EIP-4788 runtime (code hash `0xf57acd40…f4b02c`) and a zero root at
  the current timestamp. `checkAfterUpgrade(proxy, expectedImpl, expectedCodeHash)` requires the
  expected `EtnaSignalService` implementation, its code hash and `usesBeaconRoots()` true. Each
  check reverts rather than returning false, because the `DelegateController` checks only call
  success.
- `script/layer2/DeployShastaL2Contracts.s.sol` (with the mainnet and Hoodi entry points) deploys,
  without upgrading the proxy, the switching L2 `EtnaSignalService` implementation (syncer the
  `Anchor` proxy, `usesBeaconRoots` true, the existing pauser) and the guard. It takes no fork time.
- `script/layer2/etna/BuildEtnaReadinessL2Message.s.sol`: `LibEtnaReadinessL2Message.buildActions`
  returns `[guard.checkBeforeUpgrade, signalService.upgradeTo(etnaImpl), guard.checkAfterUpgrade]`.
  There is no deadline or fork time; use execution ID 0. A failed check reverts the batch and leaves
  the message retriable with the proxy unchanged.

## Tests

Run from `packages/protocol`:

```bash
pnpm test:l1 --match-contract 'Etna'
FOUNDRY_INVARIANT_RUNS=256 pnpm test:l1 --match-contract 'Etna.*Invariant'
pnpm test:l2 --match-contract 'Etna|LibCometVote|DeployShastaL2Config'
FOUNDRY_INVARIANT_RUNS=256 pnpm test:l2 --match-contract 'EtnaStaking.*Invariant'
pnpm test:shared --match-contract 'SignalService|LibEtnaKeys'
FOUNDRY_PROFILE=layer1o forge build
python3 -m unittest discover -s test/layer2/core -p 'test_etna_genesis.py'
```

The gas suites write `snapshots/*.json` with `FORGE_SNAPSHOT_EMIT=true`, and `pnpm snapshot:l1`
writes `gas-reports/layer1-contracts.txt`. `EtnaStakingGas.t.sol` measures each staking transaction
with all 128 seats held and the block-start call with every seat penalized, released or both, which
must stay below the call's 30,000,000 gas; it records call-frame gas before refunds with the test
token `TestERC20`, not the production `BridgedTaikoToken`. It also checks that the `EtnaStaking`
implementation fits EIP-170. `EtnaInboxGas.t.sol` measures the Inbox's entry points; the recovery
that sets 128 fallback keys and `init` with 128 keys must fit EIP-7825's 2^24 with `DAO_PATH_EXTRA`
(7,250,000) added for the DAO path.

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

## Switching from Unzen

[The switch preparation scripts](../../../script/layer1/etna/README.md) retain the existing L1
SignalService and deploy the Etna bootstrap, `EtnaStaking` on L2, dedicated verifier instances and
replacement implementations without upgrading live proxies, and emit the action lists of the
readiness and scheduling proposals and of a postponement, around reverting [guard calls](switch/EtnaSwitchGuard.sol) (SWITCH.md
sections 3 and 7). `InboxWithEtnaCutoffs` preserves Unzen's configuration and storage while applying
immutable proposal and FI cutoffs and exposes `proposeCutoff()`, the timestamp from which its
`propose` reverts; its `signalService` names the Etna Inbox proxy, so Unzen `prove` saves its
checkpoints through `EtnaInbox.saveCheckpoint` until the start write closes it. `setOrigin` reads the
real six-word Unzen CoreState ABI, and the scheduling batch's final guard check pins the EtnaInbox's
`originMultisig`.

## Out of scope

- The verifier-failure rollback (spec 8); it comes with the Inbox upgrade replacing the verifier,
  in one DAO upgrade that also upgrades the L1 SignalService and the L1 Bridge. After it no voided
  checkpoint can be read through the SignalService or proven against, while every other checkpoint
  stays usable, and every Bridge message left `RETRIABLE` at or after the L1 block of the first bad
  landing is unusable until its signal is proven again against a checkpoint the SignalService holds
  after the rollback (RECOV-8-27a). The SignalService needs no such step: it keeps no cache, so
  every proof is checked against a root it holds.
- DAO proposal submission: the scripts emit the actions and the guards revert on chain, but
  assembling, authorizing and executing the proposals is governance tooling.
- Snapshot verification and checkpoint import are client work. Missing-data retry rules, R₀
  finality and the checks of S's timestamp and L2 SignalService implementation (SYNC-9-5a,
  PROOF-6.2-46a) belong to clients and guests; the contract enforces its observable gates.
- Real proving guests. Tests use mock verifiers, so they show contract behaviour, not proof
  soundness; production needs a verifier that requires two proofs, at least one ZK (6.2).

The Inbox, the L1 SignalService, the L1 Bridge and the L2 `EtnaStaking` are upgradeable proxies
whose owner should be the DAO (on L2, its execution address) behind a timelock; an upgrade can
bypass any rule here (spec 1).

[spec]: ../../../docs/etna/SPEC.md
[anchorless]: ../../../docs/etna/ANCHORLESS.md
