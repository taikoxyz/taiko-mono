# Block Derivation in Taiko

This document specifies block derivation from on-chain proposals in Taiko's Shasta and Unzen forks and records Etna's header commitments (see [Forks](#forks)).

The proposal and manifest derivation flow below describes Shasta/Unzen. Etna block production, metadata validation and recovery follow [the Etna PoS + ZK specification](./etna/SPEC.md). Remaining proposal-based Etna descriptions await a separate rewrite and do not define Etna PoS derivation; its header encoding is recorded in [Pre-Execution Block Header](#pre-execution-block-header).

## Terminology

The Shasta fork introduces refined terminology to better reflect the system's architecture:

- **Proposal**: Replaces the term _Batch_ to denote the unit of on-chain submission for block construction data
- **Finalization**: Replaces _Verification_ to describe the state where a proposal's post-state is confirmed as final

## Forks

| Fork                 | Activation         | Changes to derivation                                                                                                                                     |
| -------------------- | ------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Shasta               | `SHASTA_FORK_TIME` | Baseline of this document                                                                                                                                 |
| Unzen                | `UNZEN_FORK_TIME`  | Osaka execution rules with the Cancun and Prague header fields; zk gas, recorded in `difficulty`; a larger per-source block limit                         |
| Etna (not scheduled) | `ETNA_FORK_TIME`   | No anchor transaction; L1 anchor state root in `parentBeaconBlockRoot` and number in `extraData` (see [Etna](#etna-blocks-without-an-anchor-transaction)) |

In the proposal-based Shasta/Unzen flow, each L2 block follows the fork active at its own timestamp, so one proposal can contain both Shasta and Unzen blocks. Only the per-source block limit picks its fork by the proposal's L1 timestamp. The Unzen Inbox accepts no proposal from shortly before `ETNA_FORK_TIME` ([the Etna switch](./etna/SWITCH.md)), so no proposal contains Etna blocks.

## Metadata Architecture

Block construction requires a comprehensive collection of metadata, organized into three distinct categories:

- **Proposal-level metadata**: Shared across all blocks and sources within a proposal
- **Derivation source-level metadata**: Specific to each derivation source within a proposal
- **Block-level metadata**: Unique to each individual block

Throughout this document, metadata references follow the notation `metadata.fieldName`.

### Proposal-level Metadata

| **Metadata Component**             | **Description**                                                                                       |
| ---------------------------------- | ----------------------------------------------------------------------------------------------------- |
| **id**                             | A unique, sequential identifier for the proposal                                                      |
| **proposer**                       | The address that proposed the proposal                                                                |
| **timestamp**                      | The timestamp when the proposal was accepted on L1                                                    |
| **endOfSubmissionWindowTimestamp** | The last slot timestamp where the current preconfer can propose. `0` for whitelisted preconfirmations |
| **parentProposalHash**             | The hash of the parent proposal                                                                       |
| **originBlockNumber**              | The L1 block number from **one block before** the proposal was accepted                               |
| **originBlockHash**                | The hash of `originBlockNumber` block                                                                 |
| **basefeeSharingPctg**             | The percentage of base fee paid to coinbase                                                           |

### Derivation Source-level Metadata

| **Metadata Component** | **Description**                                    |
| ---------------------- | -------------------------------------------------- |
| **isForcedInclusion**  | Flags whether this source is from forced inclusion |
| **numBlocks**          | The number of blocks in this derivation source     |

### Block-level Metadata

| **Metadata Component** | **Description**                                       |
| ---------------------- | ----------------------------------------------------- |
| **number**             | The block number                                      |
| **difficulty**         | A random number seed                                  |
| **index**              | The zero-based index of the block within the proposal |
| **timestamp**          | The timestamp of the block                            |
| **coinbase**           | The coinbase address for the block                    |
| **gasLimit**           | The block's gas limit                                 |
| **transactions**       | The list of raw transactions included in the block    |
| **anchorBlockNumber**  | The L1 block number to which this block anchors       |
| **anchorBlockHash**    | The block hash for the block at anchorBlockNumber     |
| **anchorStateRoot**    | The state root for the block at anchorBlockNumber     |
| **generation**         | The authenticated recovery generation (Etna only)     |

## Metadata Preparation

The metadata preparation process initiates with a subscription to the inbox's `Proposed` event (see
[`IInbox.Proposed`](../contracts/layer1/core/iface/IInbox.sol#L174-L188)).

The other fields can be derived by querying the L1:

- `timestamp` comes from the L1 block that emitted the log; `originBlockHash/Number` come from its parent block (event block - 1).

The following metadata fields are extracted directly from the event payload:

**Proposal-level assignments:**

| Metadata Field                            | Value Assignment                                                        |
| ----------------------------------------- | ----------------------------------------------------------------------- |
| `metadata.id`                             | `payload.id`                                                            |
| `metadata.proposer`                       | `payload.proposer`                                                      |
| `metadata.parentProposalHash`             | `payload.parentProposalHash`                                            |
| `metadata.endOfSubmissionWindowTimestamp` | `payload.endOfSubmissionWindowTimestamp`                                |
| `metadata.basefeeSharingPctg`             | `payload.basefeeSharingPctg` (before Etna); fixed at `100` from Etna on |

**Derivation source-level assignments (for source `i`):**

| Metadata Field               | Value Assignment                       |
| ---------------------------- | -------------------------------------- |
| `metadata.isForcedInclusion` | `payload.sources[i].isForcedInclusion` |

The `sources` array in the `Proposed` event (`payload.sources`) contains `DerivationSource` objects (see
[`IInbox.DerivationSource`](../contracts/layer1/core/iface/IInbox.sol#L47-L53)). Each source includes a `blobSlice` field that serves as the primary mechanism for locating and validating proposal metadata. Responsibilities are split as follows:

- **Forced inclusion submitters** publish blob data for a `DerivationSourceManifest` and call `Inbox.saveForcedInclusion(blobReference)`; the inbox stores the resulting `blobSlice` in a queue.
- **The proposer** publishes blob data for their own `DerivationSourceManifest` and calls `Inbox.propose(...)` with a `blobReference` to it plus `numForcedInclusions`. The inbox dequeues up to `min(numForcedInclusions, MAX_FORCED_INCLUSIONS_PER_PROPOSAL)` forced inclusions (FIFO, currently 10) and appends the proposer's source **last**. If forced inclusions are due, the proposer must request at least `min(numDue, MAX_FORCED_INCLUSIONS_PER_PROPOSAL)` forced inclusions.

The manifest data structures are defined as follows:

```solidity
/// @notice Represents a proposal manifest containing proposal-level metadata and all sources
/// @dev The ProposalManifest aggregates all DerivationSources' blob data for a proposal.
/// The ProposalManifest is conceptual and used at derivation time only (i.e. it is not posted in blobs).
struct ProposalManifest {
  /// @notice Array of derivation source manifests (one per derivation source).
  DerivationSourceManifest[] sources;
}

/// @notice Represents a derivation source manifest containing blocks for one source
/// @dev Each proposal can have multiple DerivationSourceManifests (one per DerivationSource).
struct DerivationSourceManifest {
  /// @notice The blocks for this derivation source.
  BlockManifest[] blocks;
}

/// @notice Represents a block manifest
struct BlockManifest {
  /// @notice The timestamp of the block.
  uint48 timestamp;
  /// @notice The coinbase of the block.
  address coinbase;
  /// @notice The anchor block number. If set to zero, it will use the parent's anchor.
  uint48 anchorBlockNumber;
  /// @notice The block's gas limit.
  uint48 gasLimit;
  /// @notice The transactions for this block.
  SignedTransaction[] transactions;
}

/// @notice Represents a signed Ethereum transaction
/// @dev Follows EIP-2718 typed transaction format with EIP-1559 support
struct SignedTransaction {
  uint8 txType;
  uint64 chainId;
  uint64 nonce;
  uint256 maxPriorityFeePerGas;
  uint256 maxFeePerGas;
  uint64 gasLimit;
  address to;
  uint256 value;
  bytes data;
  bytes accessList;
  uint8 v;
  bytes32 r;
  bytes32 s;
}
```

### Proposer Bond Validation

The proposer must maintain at least the minimum bond on L1 in the `Inbox` contract. This minimum bond should be enough to cover the range of proposals from the proposer during a given period, ensuring enough bond is at stake.
Proposals from accounts below the minimum (or that have requested withdrawal) are rejected by the contract. Bonds remain optimistic: proposing only checks balances and does not debit them. Balances only change when slashing occurs.

### Manifest Extraction

The `BlobSlice` struct is defined in [`LibBlobs.BlobSlice`](../contracts/layer1/core/libs/LibBlobs.sol#L19-L28).

The `BlobSlice` struct represents binary data distributed across multiple blobs. `DerivationSource` entries are processed sequentially—forced inclusions first, followed by the proposer’s source—to reassemble the final manifest and cross-check data integrity.

#### Per-Source Manifest Extraction

For each `DerivationSource[i]`, the validator performs:

1. **Blob Validation**: Verify `blobSlice.blobHashes.length > 0`
   - Let `BLOB_BYTES = 4096 * 32 = 131072` (bytes per blob as defined by EIP-4844)
2. **Offset Validation**: Verify `blobSlice.offset <= BLOB_BYTES - 64`
3. **Version Extraction**: Extract version from bytes `[offset, offset+32)` and verify it equals `0x1`
4. **Size Extraction**: Extract data size from bytes `[offset+32, offset+64)`
5. **Decompression**: Apply ZLIB decompression to bytes `[offset+64, offset+64+size)`
6. **Decoding**: RLP decode the decompressed data
7. **Block Count Validation**: Verify `manifest.blocks.length` is at least 1 and does not exceed the per-source limit selected by the landed L1 block timestamp of the proposal:
   - Before Unzen: `DERIVATION_SOURCE_MAX_BLOCKS = 192`
   - At/after Unzen: `UNZEN_DERIVATION_SOURCE_MAX_BLOCKS = 768`
8. **Forced Inclusion Block Count Enforcement**: If `derivation.sources[i].isForcedInclusion` is true and `manifest.blocks.length != 1`, replace the entire source with the default source manifest

If any validation step fails for source `i`, that source is replaced with a **default source manifest** (single block with only an anchor transaction, or with no transactions from Etna on). Other sources are unaffected.

In particular, an empty `blocks` list fails step 7 and is replaced with a single default block, for both proposer-supplied and forced-inclusion sources; step 8 therefore adds only the case of a forced-inclusion source with more than one block. [`Inbox.propose`](../contracts/layer1/core/impl/Inbox.sol) always appends the proposer's source, so every proposal it accepts has a nonempty source list, derives at least one L2 block and advances the proposal's last L2 block height; an empty list never makes such a proposal a no-op. The activation proposal 0, which `activate` emits, carries no sources and derives no blocks. The [metadata-stage conformance vectors](../../../testdata/derivation_vectors/README.md#metadata-stage-conformance-vectors) cover this fallback separately from payload decoding.

#### Default Source Manifest

A default source manifest is used when validation fails for a specific source:

```solidity
DerivationSourceManifest memory defaultSource;
defaultSource.blocks = new BlockManifest[](1);  // Single block
```

| Field               | Value                                                                                                                                     |
| ------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| `timestamp`         | Protocol applies the timestamp validation lower bound afterward (see [`timestamp` validation](#timestamp-validation) for the exact rule). |
| `coinbase`          | Protocol substitutes `proposal.proposer`                                                                                                  |
| `anchorBlockNumber` | Protocol inherits from the parent block                                                                                                   |
| `gasLimit`          | Protocol inherits from the parent block                                                                                                   |
| `transactions`      | Empty list (only includes the anchor transaction before Etna)                                                                             |

#### ProposalManifest Construction

After processing all sources, the `ProposalManifest` is constructed:

```solidity
ProposalManifest memory manifest;
manifest.sources = [sourceManifest0, sourceManifest1, ...];  // With defaults for failed sources
```

**Censorship Resistance**: This per-source validation design prevents a malicious proposer from invalidating valid forced inclusions by including invalid data in other sources. Each source is isolated: failures only affect that specific source, not the entire proposal.

#### Forced Inclusion Submission Requirements

Users submit forced inclusion transactions directly to L1 by posting blob data containing a `DerivationSourceManifest` struct. To ensure valid forced inclusions that pass validation, the following `BlockManifest` rules are applied:

| Field               | Value                                                                                                                                               |
| ------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- |
| `timestamp`         | Ignored; metadata application overwrites it with the computed lower bound (see [`timestamp` validation](#timestamp-validation) for the exact rule). |
| `coinbase`          | Protocol substitutes `proposal.proposer`                                                                                                            |
| `anchorBlockNumber` | Protocol inherits from the parent block                                                                                                             |
| `gasLimit`          | Protocol inherits from the parent block                                                                                                             |
| `transactions`      | User-provided list of L2 transactions to force-include                                                                                              |

This design ensures forced inclusions integrate properly with the chain's metadata while allowing users to specify only their transactions without requiring knowledge of chain state parameters.

Any non-zero `gasLimit`, `coinbase`, `anchorBlockNumber`, or `timestamp` is overwritten during metadata application with inherited proposer/parent values, keeping the source valid and avoiding a fallback to the default source manifest.

### Metadata Validation and Computation

With the extracted `ProposalManifest`, metadata computation proceeds using both the proposal manifest data and the parent block's metadata (`parent.metadata`). Each `DerivationSourceManifest` within the `ProposalManifest.sources[]` array is processed sequentially, with validation applied to each source's blocks. The following sections detail the validation rules for each metadata component:

#### `timestamp` Validation

Timestamp validation is performed collectively across all blocks:

1. **Upper bound**: `proposal.timestamp`
2. **Lower bound**: `lowerBound = max(parent.metadata.timestamp + 1, proposal.timestamp - TIMESTAMP_MAX_OFFSET, SHASTA_FORK_TIME)`
3. **Out-of-bounds handling**: If any block's `manifest.blocks[i].timestamp` is outside `[lowerBound, proposal.timestamp]`, the entire derivation source is replaced with the default source manifest.

#### `anchorBlockNumber` Validation

Anchor block validation ensures proper L1 state synchronization and may trigger manifest replacement:

**Invalidation conditions** (replace the derivation source with the default source manifest):

- **Non-monotonic progression**: `manifest.blocks[i].anchorBlockNumber < parent.metadata.anchorBlockNumber`
- **Future reference**: `manifest.blocks[i].anchorBlockNumber > proposal.originBlockNumber`
- **Excessive lag**: `manifest.blocks[i].anchorBlockNumber < proposal.originBlockNumber - MAX_ANCHOR_OFFSET`

**Forced inclusion protection**: Only proposer-supplied sources are penalized for stagnant anchors. Forced inclusions (`derivationSource.isForcedInclusion == true`) blocks intentionally inherit the parent anchor as mentioned above and never get replaced with the default source manifest even when the anchor number does not advance.

Recover `parent.metadata.anchorBlockNumber` from `Anchor.getBlockState().anchorBlockNumber`, or `0` for genesis. Within proposal derivation, proposals carry only pre-Etna blocks, so a parent here is never an Etna block.

#### `anchorBlockHash` and `anchorStateRoot` Validation

The anchor hash and state root must always correspond to the actual L1 block referenced by `anchorBlockNumber`. The Taiko node/driver enforces that both `anchorBlockHash` and `anchorStateRoot` accurately reflect the L1 state for that block.

#### `coinbase` Assignment

The L2 coinbase address determination follows a hierarchical priority system:

1. **Forced inclusions**: Always use `proposal.proposer`
2. **Regular proposals**: Use `orderedBlocks[i].coinbase`

#### `gasLimit` Validation

Gas limit adjustments are constrained by `BLOCK_GAS_LIMIT_MAX_CHANGE` parts per million (units of 1/1,000,000) per block to ensure economic stability. With the default value of 200, this allows ±200 millionths (±0.02%) change per block. Additionally, block gas limit must never fall below `MIN_BLOCK_GAS_LIMIT`:

**Validation process**:

1. **Define bounds**:

   - `upperBound = min(parent.metadata.gasLimit * (1_000_000 + BLOCK_GAS_LIMIT_MAX_CHANGE) / 1_000_000, MAX_BLOCK_GAS_LIMIT)`
   - `lowerBound = min(max(parent.metadata.gasLimit * (1_000_000 - BLOCK_GAS_LIMIT_MAX_CHANGE) / 1_000_000, MIN_BLOCK_GAS_LIMIT), upperBound)`

2. **Source validation**:
   - If `manifest.blocks[i].gasLimit` falls outside `[lowerBound, upperBound]`: Replace the entire derivation source with the default source manifest.

Before Etna, after all calculations above, an additional `1_000_000` gas units will be added to the final gas limit value, reserving headroom for the mandatory `Anchor.anchorV4` transaction. Accordingly, `parent.metadata.gasLimit` is the parent header's `gasLimit` minus `1_000_000` for a non-genesis parent before Etna, and the parent header's `gasLimit` otherwise.

### Additional Metadata Fields

The remaining metadata fields follow straightforward assignment patterns:

**Block-level assignments:**

| Metadata Field          | Value Assignment                                                  |
| ----------------------- | ----------------------------------------------------------------- |
| `metadata.index`        | `parent.metadata.index + 1` (abbreviated as `i`)                  |
| `metadata.number`       | `parent.metadata.number + 1`                                      |
| `metadata.difficulty`   | `keccak256(abi.encode(parentHeader.difficulty, metadata.number))` |
| `metadata.transactions` | `sourceManifest.blocks[i].transactions` (from current source)     |

**Derivation source-level assignments:**

| Metadata Field       | Value Assignment                                                                  |
| -------------------- | --------------------------------------------------------------------------------- |
| `metadata.numBlocks` | Total blocks from current source `sourceManifest.blocks.length` (post-validation) |

**Important**: The `numBlocks` field must be assigned only after timestamp and anchor block validation completes, as these validations may reduce the effective block count within that source.

## Metadata Application

The validated metadata serves three critical functions in block construction:

1. **Pre-execution block header field determination**
2. **L2 anchor transaction construction** (before Etna)
3. **L2 world state modification**

### Pre-Execution Block Header

Metadata encoding into L2 block header fields facilitates efficient peer validation:

| Metadata Component   | Type    | Header Field                                           |
| -------------------- | ------- | ------------------------------------------------------ |
| `number`             | uint256 | `number`                                               |
| `timestamp`          | uint256 | `timestamp`                                            |
| `difficulty`         | uint256 | `mixHash`                                              |
| `gasLimit`           | uint256 | `gasLimit`                                             |
| `basefeeSharingPctg` | uint8   | First byte in `extraData`; fixed at `100` from Etna on |
| `proposalId`         | uint48  | Bytes 1..6 in `extraData` (before Etna)                |
| `generation`         | uint48  | Bytes 1..6 in `extraData` (Etna only)                  |
| `anchorBlockNumber`  | uint48  | Bytes 7..12 in `extraData` (Etna only)                 |
| `missBitmap`         | uint128 | Bytes 13..28 in `extraData` (Etna only)                |

For non-genesis blocks, Shasta/Unzen use 7-byte `extraData`; Etna uses exactly 29 bytes as specified in [the Etna PoS + ZK spec, 3.2](./etna/SPEC.md#32-block-header): `[basefeeSharingPctg(1) | generation(6) | anchorBlockNumber(6) | missBitmap(16)]`, with `basefeeSharingPctg` always 100. Offsets are zero-based and inclusive. Every `uint48` field and the `uint128` `missBitmap` are big-endian and must fit without truncation. Encode the final derived `anchorBlockNumber` after validation and inheritance. `missBitmap` is not proposal metadata: it is the value [SPEC.md 3.4](./etna/SPEC.md#34-block-validity) rule 6 gives, which considers only the validators of the set that signed the parent. For each of them that has no precommit for the parent block in the block's LastCommit, it sets the bit of the seat its key holds in the L2 staking contract's live key-to-seat mapping in the parent's post-state, if any, with seat s at bit s ([appendix A](./etna/SPEC.md#appendix-a-encodings)); every other bit is 0.

For Etna, `metadata.generation` is the authenticated recovery generation of the current CometBFT chain. The anchor witness proves the Inbox's `recoveryGeneration` under [SPEC.md 3.3](./etna/SPEC.md#33-anchor); an inherited anchor retains its authenticated state. [SPEC.md 3.4](./etna/SPEC.md#34-block-validity) checks the header's generation against both that state and the CometBFT `chain_id`. Governance recovery establishes a new chain generation under [SPEC.md 8.4](./etna/SPEC.md#84-fixed-origin-and-genesis-of-a-new-generation), rather than inheriting the old generation from the parent header. This field does not come from `proposalId` or a `Proposed` payload.

#### Additional Pre-Execution Block Header Fields

The following block header fields are also set before transaction execution but are not derived from metadata:

| Header Field | Value                                                                                           |
| ------------ | ----------------------------------------------------------------------------------------------- |
| `parentHash` | Hash of the previous L2 block                                                                   |
| `baseFee`    | Calculated using EIP-4396 from parent and current block timestamps before transaction execution |

Note: Fields like `stateRoot`, `transactionsRoot`, `receiptsRoot`, `logsBloom`, and `gasUsed` are populated after transaction execution.

#### Fork-Dependent Header Fields

| Header Field                   | Before Unzen | Unzen                    | Etna                                                          |
| ------------------------------ | ------------ | ------------------------ | ------------------------------------------------------------- |
| `parentBeaconBlockRoot`        | Absent       | `0x0`                    | `metadata.anchorStateRoot`, never zero for non-genesis blocks |
| `blobGasUsed`, `excessBlobGas` | Absent       | `0`                      | `0`                                                           |
| `requestsHash`                 | Absent       | `sha256("")`             | `sha256("")`                                                  |
| `difficulty` (after execution) | `0`          | zk gas used by the block | `0`                                                           |

### zk Gas

In Unzen, execution meters zk gas as specified in [the zk gas spec](./zk_gas_spec.md), and the header's `difficulty` records the zk gas used. A transaction that would exceed `BLOCK_ZK_GAS_LIMIT` is not included in the block: derivation aborts it and skips every later transaction of the list, and the anchor transaction is metered but never aborted. Etna does not meter zk gas: the EL executes every listed transaction under the EVM gas limit, and `difficulty` is zero in every Etna block (the Etna PoS + ZK spec, [3.1](./etna/SPEC.md#31-consensus-engine) and [3.2](./etna/SPEC.md#32-block-header)).

### Anchor Transaction

This section applies only to blocks before Etna.

The anchor transaction serves as a privileged system transaction responsible for L1 state synchronization. It invokes the `anchorV4` function on the `Anchor` contract with the L1 checkpoint fields:

| Parameter         | Type    | Description                                     |
| ----------------- | ------- | ----------------------------------------------- |
| anchorBlockNumber | uint48  | L1 block number to anchor (0 to skip anchoring) |
| anchorBlockHash   | bytes32 | L1 block hash at anchorBlockNumber              |
| anchorStateRoot   | bytes32 | L1 state root at anchorBlockNumber              |

#### Transaction Execution Flow

The anchor transaction executes a carefully orchestrated sequence of operations:

1. **Block validation and duplicate prevention**

   - Verifies the incoming anchor parameters are valid relative to the latest stored anchor state
   - Tracks parent block hash to prevent inconsistent or duplicate `anchorV4` processing within the same block

2. **L1 state anchoring** (when anchorBlockNumber > previous anchorBlockNumber)
   - Persists L1 block data via `checkpointStore.saveCheckpoint`
   - Updates anchor state atomically with the latest anchor block metadata

**Execution constraints**:

- Gas limit: Exactly 1,000,000 gas (enforced by the Taiko node software)
- Caller restriction: Golden touch address (system account) only

## Etna: Blocks Without an Anchor Transaction

Etna replaces the anchor transaction with header commitments to the L1 anchor block's number and execution state root. EIP-4788 records the root. Etna block production and metadata validation follow [SPEC.md section 3](./etna/SPEC.md#3-consensus-and-blocks); the proposal-based validation flow above is not an Etna rule. The contract changes and the activation order are in [the Etna anchorless design](./etna/ANCHORLESS.md). The remaining proposal-based descriptions below await the separate rewrite noted at the start of this document.

- From the first Etna block, the Amsterdam header sets `slotNumber` to the absolute L2 block number and commits to the EIP-7928 block access list in `blockAccessListHash`. Derive the list by execution, including the block-start system calls at index 0. The parent at the fork keeps its original header.
- A block's transactions come from `metadata.transactions` as before, but nothing is prepended and no position is reserved, so the first transaction is treated like every other one. A default source manifest yields a block without transactions.
- Transactions from the golden touch address are ordinary transactions, with ordinary balance, fee and refund handling.
- In non-genesis blocks, `parentBeaconBlockRoot` is the nonzero `metadata.anchorStateRoot` of the L1 block at the final `anchorBlockNumber`; bytes 7..12 of `extraData` encode that number. The execution engine checks the nonzero root and 29-byte layout.
- A block that keeps its parent's anchor carries the parent's number and root. The first Etna block always carries an anchor witness ([the Etna PoS + ZK spec, 3.3](./etna/SPEC.md#33-anchor)), so no Etna block inherits an anchor from an Unzen parent; on a new network the L2 genesis header keeps a zero `parentBeaconBlockRoot` and performs no EIP-4788 call.

## L1 Proof and Liveness Bond Settlement

Late-proof handling on L1 may trigger at most one liveness-bond settlement for the first proven proposal. The Inbox applies the settlement inside `prove` on L1 (best-effort), crediting 50% of the debited bond to the actual prover and burning the remainder.

## Base Fee Calculation

The calculation of block base fee shall follow [EIP-4396](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-4396.md#specification). It uses the parent header's `gasLimit` and `gasUsed` as recorded, without subtracting the anchor reserve, including for the parent of the first Etna block. Etna blocks use a block time target of 4 seconds in place of `BLOCK_TIME_TARGET` (appendix A of the [Etna specification](etna/SPEC.md)).

The consensus engine pins the base fee at `INITIAL_BASE_FEE` for the very first block when the Shasta fork starts from genesis, because the parent block time (`parent.timestamp - parent.parent.timestamp`) needed for calculation is unavailable. If the fork activates later or once the block height exceeds `1`, base fee computation should follow [EIP-4396](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-4396.md#specification), and the calculated value must be clamped within a chain-specific lower bound and `MAX_BASE_FEE`.

The minimum clamp is selected by chain ID:

- `MAINNET_MIN_BASE_FEE` (`0.01 gwei`) on Taiko mainnet
- `MIN_BASE_FEE` (`0.005 gwei`) on non-mainnet chains

## Constants

The following constants govern the block derivation process:

| Constant                               | Value                                                  | Description                                                                                                            |
| -------------------------------------- | ------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------- |
| **DERIVATION_SOURCE_MAX_BLOCKS**       | `192`                                                  | The pre-Unzen per-derivation-source block limit.                                                                       |
| **UNZEN_DERIVATION_SOURCE_MAX_BLOCKS** | `768`                                                  | The per-derivation-source block limit for proposals whose landed L1 block timestamp is at or after Unzen.              |
| **MAX_ANCHOR_OFFSET**                  | Hoodi: `128`, Mainnet: `512`                           | The maximum anchor block number offset from the proposal origin block number.                                          |
| **TIMESTAMP_MAX_OFFSET**               | Hoodi: `1536` (12 \* 128), Mainnet: `6144` (12 \* 512) | The maximum timestamp offset from the proposal origin timestamp.                                                       |
| **BLOCK_GAS_LIMIT_MAX_CHANGE**         | `200`                                                  | The maximum block gas limit change per block, in millionths (1/1,000,000). For example, 200 = 200 / 1,000,000 = 0.02%. |
| **MIN_BLOCK_GAS_LIMIT**                | `10,000,000`                                           | The minimum block gas limit. This ensures block gas limit never drops below a critical threshold.                      |
| **MAX_BLOCK_GAS_LIMIT**                | `45,000,000`                                           | The maximum block gas limit. This ensures block gas limit never goes above a critical threshold.                       |
| **INITIAL_BASE_FEE**                   | `0.025 gwei` (25,000,000 wei)                          | The initial base fee for the first Shasta block when the Shasta fork activated from genesis.                           |
| **MIN_BASE_FEE**                       | `0.005 gwei` (5,000,000 wei)                           | The default minimum base fee (inclusive) after Shasta fork for non-mainnet chains.                                     |
| **MAINNET_MIN_BASE_FEE**               | `0.01 gwei` (10,000,000 wei)                           | The minimum base fee (inclusive) after Shasta fork on Taiko mainnet.                                                   |
| **MAX_BASE_FEE**                       | `1 gwei` (1,000,000,000 wei)                           | The maximum base fee (inclusive) after Shasta fork.                                                                    |
| **BLOCK_TIME_TARGET**                  | `2 seconds`                                            | The block time target.                                                                                                 |
| **SHASTA_FORK_TIME**                   | Hoodi: `1770296400`, Mainnet: `1775135700`             | The timestamp that determines when the fork should occur.                                                              |
| **UNZEN_FORK_TIME**                    | Hoodi: `1781787600`, Mainnet: `1786021200`             | The timestamp that determines when the Unzen fork occurs.                                                              |
| **ETNA_FORK_TIME**                     | Hoodi/Mainnet: not scheduled                           | The timestamp that determines when the Etna fork occurs.                                                               |
