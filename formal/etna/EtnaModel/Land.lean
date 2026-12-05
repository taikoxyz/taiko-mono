import EtnaModel.L2StakingProtocol
import EtnaModel.LandingSegment
import EtnaModel.Forced
import EtnaModel.Encoding

/-! The L1 `land` transition (6.1) on the Inbox slice of `L2StakingProtocol`, the calls that
reach an Inbox state from the start write, and the premises that say what a verified landing
statement means. Hashing, the statement encoding, the proof verifier and the L1 block-hash,
blob and state reads are adapters. -/
namespace Etna.Design.Land
open PerBlockCommittee PerBlockGuest LandingSegment L2StakingProtocol

/-- `LandInput`'s seven fields (LAND-6.1-13). -/
structure LandInput where
  parentHeight : Nat
  lastHeight : Nat
  lastBlockHash : Hash
  lastCometHash : Hash
  lastStateRoot : Hash
  l1ReferenceBlockNumber : Nat
  forcedInclusionHead : Nat
  deriving DecidableEq, Repr

/-- The words step 6's statement binds (appendix A). The deployment constants and configHash
are fixed per deployment and folded into `LandRules.statementHash`. -/
structure Statement where
  generation : Nat
  input : LandInput
  /-- p's slot 285 record, which gives parentHash, parentCometHash and headBefore. -/
  origin : Checkpoint
  referenceHash : Hash
  blobsHash : Hash
  cutHash : Hash
  deriving DecidableEq, Repr

/-- The deployment's hashing and verifier adapters and the `maxBatchBlocks` immutable. -/
structure LandRules where
  /-- `cutLeaf(x) = keccak256(abi.encode(x, blockHash, cometHash, forcedHead))`. -/
  cutLeaf : Nat → Hash → Hash → Nat → Hash
  /-- `keccak256(abi.encode("ETNA_LAND_CUTS_V1", generation, p, h, keccak256(leaves)))`. -/
  cutHash : Nat → Nat → Nat → List Hash → Hash
  /-- `keccak256(abi.encodePacked(blobs))`. -/
  blobsHash : List Hash → Hash
  statementHash : Statement → Hash
  /-- `verifier.verifyProof(0, st, proof)`: true exactly when both sub-proofs verify. -/
  verifyProof : Hash → List UInt8 → Bool
  maxBatchBlocks : Nat

/-- The L1 environment of one `land` transaction. -/
structure L1Env where
  blockNumber : Nat
  /-- `l1BlockHash`: blockhash or EIP-2935 history, 0 outside both windows. -/
  blockHash : Nat → Hash
  /-- The transaction's blob versioned hashes in index order. -/
  blobs : List Hash
  /-- Whether the configured SignalService permits the checkpoint write. -/
  signalServiceWriteOK : Bool

/-- Step 6's statement for a landing of `generation` from p's record `origin`. -/
def statement (rules : LandRules) (env : L1Env) (generation : Nat) (input : LandInput)
    (origin : Checkpoint) (leaves : List Hash) : Statement :=
  ⟨generation, input, origin, env.blockHash input.l1ReferenceBlockNumber,
    rules.blobsHash env.blobs, rules.cutHash generation input.parentHeight input.lastHeight leaves⟩

/-- `land(input, leaves, proof)`: the reference Solidity's checks in order, all before the
atomic update (LAND-6.1-6, LAND-6.1-11). It takes no caller or value (LAND-6.1-1). A missing
record at c is rejected where the Solidity reads zeros; every reachable c has a record. The
reentrancy lock and the event are outside the model. -/
def land (rules : LandRules) (env : L1Env) (inbox : Inbox) (input : LandInput)
    (leaves : List Hash) (proof : List UInt8) : Option Inbox :=
  match inbox.generation, inbox.generationStartHeight, inbox.landingAt input.parentHeight,
      inbox.landingAt inbox.checkpoint with
  | some generation, some start, some origin, some current =>
    let p := input.parentHeight
    let h := input.lastHeight
    let c := inbox.checkpoint
    let headAfter := input.forcedInclusionHead
    if -- 1. Range.
        start ≤ p ∧ p ≤ c ∧ c < h ∧ h < limit48 ∧ h - p ≤ rules.maxBatchBlocks ∧
        -- 2. A written origin record in the current generation, or the generation's start.
        origin.elHash ≠ 0 ∧ (origin.generation = generation ∨ p = start) ∧
        -- 3. The leaves of (p,h); the leaf at c and c's FI cursor match c's record.
        leaves.length = h - p - 1 ∧ current.cursor = inbox.fiHead ∧
        (c ≤ p ∨ leaves[c - p - 1]? =
          some (rules.cutLeaf c current.elHash current.cometHash current.cursor)) ∧
        -- 4. The FI head advances by at most h - c, never past the tail.
        inbox.fiHead ≤ headAfter ∧ headAfter ≤ inbox.fiTail ∧ headAfter - inbox.fiHead ≤ h - c ∧
        -- 5. A past reference block with a readable hash, and 1 to 6 blobs.
        input.l1ReferenceBlockNumber < env.blockNumber ∧
        env.blockHash input.l1ReferenceBlockNumber ≠ 0 ∧
        1 ≤ env.blobs.length ∧ env.blobs.length ≤ 6 ∧
        -- 6. Both proofs verify the statement.
        rules.verifyProof (rules.statementHash (statement rules env generation input origin leaves))
          proof = true ∧
        -- 7. SignalService.saveCheckpoint must succeed for the atomic update to commit.
        input.lastStateRoot ≠ 0 ∧ env.signalServiceWriteOK = true then
      -- The record's parent is c, never p.
      some { inbox with
        checkpoint := h, checkpointHash := input.lastBlockHash, fiHead := headAfter,
        landings := ⟨h, input.lastBlockHash, input.lastCometHash, headAfter, generation, c⟩ ::
          inbox.landings,
        signals := ⟨h, input.lastBlockHash, input.lastStateRoot⟩ :: inbox.signals }
    else none
  | _, _, _, _ => none

/-- One modeled Inbox call after the start write. `rules` is the deployment's; every other
input is arbitrary. -/
inductive Step (rules : LandRules) : Inbox → Inbox → Prop
  | landed {inbox next : Inbox} {env : L1Env} {input : LandInput} {leaves : List Hash}
      {proof : List UInt8} :
      Land.land rules env inbox input leaves proof = some next → Step rules inbox next
  | recover {inbox next : Inbox} {caller l1Block timestamp : Nat}
      {authorization : RecoveryAuthorization} :
      L2StakingProtocol.recover inbox caller l1Block timestamp authorization = some next →
      Step rules inbox next
  | setMinTotalStake {inbox : Inbox} {settings : FallbackSettings} {caller value : Nat} :
      L2StakingProtocol.setMinTotalStake inbox.owner caller inbox.settings value = some settings →
      Step rules inbox { inbox with settings }
  | setFallbackKeys {inbox : Inbox} {settings : FallbackSettings} {committee : Rules}
      {caller : Nat} {keys : List Hash} :
      L2StakingProtocol.setFallbackKeys committee inbox.owner caller inbox.settings keys =
        some settings → Step rules inbox { inbox with settings }
  | invalidateRecoveryNonce {inbox next : Inbox} {caller expected : Nat} :
      L2StakingProtocol.invalidateRecoveryNonce inbox caller expected = some next →
      Step rules inbox next
  | saveForcedInclusion {inbox next : Inbox} :
      L2StakingProtocol.saveForcedInclusion inbox = some next → Step rules inbox next

/-- The Inbox states that the start write at S = `genesisHeight` with the start's hash
`startHash`, then any sequence of modeled calls, reach. Before the start only owner settings,
slot 282 and the nonce can change, so the start applies to an Inbox whose other storage is
empty. -/
inductive Reachable (rules : LandRules) (genesisHeight startHash : Nat) : Inbox → Prop
  | start {owner : Nat} {settings : FallbackSettings} {timing : GenerationTiming}
      {nonce l1Block timestamp : Nat} {inbox : Inbox} :
      L2StakingProtocol.start { owner, settings, timing, recoveryNonce := nonce }
        genesisHeight l1Block timestamp startHash = some inbox →
      Reachable rules genesisHeight startHash inbox
  | step {inbox next : Inbox} : Reachable rules genesisHeight startHash inbox →
      Step rules inbox next → Reachable rules genesisHeight startHash next

/-- The DAO's two recovery paths: `setMinTotalStake(2^256 − 1)` then `recover` (RECOV-8-21),
or `setFallbackKeys(keys)` then `recover` (RECOV-8-22), by the owner. -/
inductive Recovery (committee : Rules) (inbox : Inbox) (l1Block timestamp : Nat)
    (authorization : RecoveryAuthorization) : Inbox → Prop
  | withFallback {next : Inbox} :
      recoverWithFallback inbox inbox.owner l1Block timestamp authorization = some next →
      Recovery committee inbox l1Block timestamp authorization next
  | newKeys {keys : List Hash} {settings : FallbackSettings} {next : Inbox} :
      setFallbackKeys committee inbox.owner inbox.owner inbox.settings keys = some settings →
      recover { inbox with settings } inbox.owner l1Block timestamp authorization = some next →
      Recovery committee inbox l1Block timestamp authorization next

/-- The checks against the actual frontier that can change while the same proof is in flight. -/
def MatchesLandingCut (rules : LandRules) (inbox : Inbox) (input : LandInput)
    (leaves : List Hash) (tip : Checkpoint) : Prop :=
  inbox.landingAt inbox.checkpoint = some tip ∧
  input.parentHeight < inbox.checkpoint ∧ inbox.checkpoint < input.lastHeight ∧
  tip.cursor = inbox.fiHead ∧
  leaves[inbox.checkpoint - input.parentHeight - 1]? =
    some (rules.cutLeaf inbox.checkpoint tip.elHash tip.cometHash tip.cursor) ∧
  inbox.fiHead ≤ input.forcedInclusionHead ∧ input.forcedInclusionHead ≤ inbox.fiTail ∧
  input.forcedInclusionHead - inbox.fiHead ≤ input.lastHeight - inbox.checkpoint

/-! ### What a verified statement means -/

/-- The guest's adapters: the landing segment's, the generation's chain_id (appendix A;
`Encoding.ChainIdsFrom` states its derivation) and the slot 290 origin record of a generation
under the L1 block with a given hash (PROOF-6.2-11, PROOF-6.2-14). -/
structure GuestRules where
  boundary : BoundaryRules
  verifyVote : VerifyVote
  chainId : Nat → String
  openOrigin : Hash → Nat → Option GenerationOrigin

/-- Execution validity of a landing over its statement, segment and per-block FI cursors,
kept abstract: EL execution from parentHash to lastBlockHash and lastStateRoot, envelopes,
zk gas, anchors under the reference block, FI consumption from headBefore and the blob
binding (PROOF-6.2-20 to PROOF-6.2-45). -/
abbrev ExecutionValid := Statement → Segment → List Nat → Prop

/-- The FI refinement obligation on the execution adapter. The decoder supplies each certified
block's queue witness, anchor and singleton result. The cursor trace must come from `Forced.run`
starting at the proof-origin record's FI cursor. -/
def ExecutionChecksFI (guest : GuestRules) (valid : ExecutionValid)
    (forcedInput : Statement → SegmentBlock → Forced.Block) : Prop :=
  ∀ st segment cursors origin, guest.openOrigin st.referenceHash st.generation = some origin →
    valid st segment cursors →
    Forced.run origin st.origin.cursor (segment.blocks.map (forcedInput st)) = some cursors

/-- Correspondence between the cut hash adapters and the Solidity ABI bytes. -/
def CutEncodingMatches (rules : LandRules) (keccak : Encoding.Keccak256) : Prop :=
  rules.cutLeaf = Encoding.hashCutLeaf keccak ∧ rules.cutHash = Encoding.hashCut keccak

/-- No collision is used in this transaction's three comparisons: the frontier leaf, the
outer cut commitment, and the packed inner array. Candidates are ABI encodings of decoded cuts. -/
def CutKeccakBinding (keccak : Encoding.Keccak256) (generation : Nat) (input : LandInput)
    (c : Nat) (leaves : List Hash) (tip : Checkpoint) : Prop :=
  let packed := Encoding.packedCutLeaves leaves
  let outer := Encoding.cutHashPreimage generation input.parentHeight input.lastHeight
  (∀ other, (∀ leaf ∈ other, leaf < limit256) →
    let candidate := Encoding.packedCutLeaves other
    Encoding.KeccakBinds keccak (outer (keccak packed)) (outer (keccak candidate)) ∧
    Encoding.KeccakBinds keccak packed candidate) ∧
  (∀ elHash cometHash cursor, elHash < limit256 → cometHash < limit256 → cursor < limit256 →
      Encoding.KeccakBinds keccak
        (Encoding.cutLeafPreimage c tip.elHash tip.cometHash tip.cursor)
        (Encoding.cutLeafPreimage c elHash cometHash cursor))

/-- Guest decoders supply bytes32 block hashes and uint cursors. The cut hashes also fit bytes32. -/
def GuestCutWidths (rules : LandRules) (valid : ExecutionValid) : Prop :=
  (∀ height elHash cometHash cursor, rules.cutLeaf height elHash cometHash cursor < limit256) ∧
  ∀ st segment cursors, valid st segment cursors →
    (∀ block ∈ segment.blocks, block.elHash < limit256 ∧ block.cometHash < limit256) ∧
    (∀ cursor ∈ cursors, cursor < limit256)

/-- Binding for this transaction's decoded cut vector and actual frontier leaf. The candidate
values come from bytes32 digests and uint fields, so the same bytes cannot be read as wider Nats. -/
def LandingCutBinding (rules : LandRules) (generation : Nat) (input : LandInput)
    (c : Nat) (leaves : List Hash) (tip : Checkpoint) : Prop :=
  (∀ other, (∀ leaf ∈ other, leaf < limit256) →
      rules.cutHash generation input.parentHeight input.lastHeight leaves =
      rules.cutHash generation input.parentHeight input.lastHeight other → leaves = other) ∧
  (∀ elHash cometHash cursor, elHash < limit256 → cometHash < limit256 → cursor < limit256 →
      rules.cutLeaf c tip.elHash tip.cometHash tip.cursor =
      rules.cutLeaf c elHash cometHash cursor →
      elHash = tip.elHash ∧ cometHash = tip.cometHash ∧ cursor = tip.cursor)

/-- The cut leaves of the heights strictly inside (p,h): every block's but the last. -/
def interiorLeaves (rules : LandRules) (seg : Segment) (cursors : List Nat) : List Hash :=
  ((seg.blocks.zip cursors).dropLast).map fun (blk, cursor) ↦
    rules.cutLeaf blk.header.height blk.elHash blk.cometHash cursor

/-- A particular segment and FI trace satisfy the guest's certified statement. -/
def CertifiesSegment (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (origin : GenerationOrigin) (st : Statement) (originKeys : List Hash)
    (seg : Segment) (cursors : List Nat) : Prop :=
  acceptSegment guest.boundary guest.verifyVote (guest.chainId st.generation) origin originKeys
    seg = true ∧
  seg.checkpoint = ⟨st.input.parentHeight, st.origin.elHash, st.origin.cometHash⟩ ∧
  terminalCheckpoint seg =
    some ⟨st.input.lastHeight, st.input.lastBlockHash, st.input.lastCometHash⟩ ∧
  cursors.length = seg.blocks.length ∧ cursors.getLast? = some st.input.forcedInclusionHead ∧
  st.cutHash = rules.cutHash st.generation st.input.parentHeight st.input.lastHeight
    (interiorLeaves rules seg cursors) ∧
  valid st seg cursors

/-- A certified statement: some segment that `acceptSegment` accepts under the generation's
origin leads from p's record to (h, lastBlockHash, lastCometHash), with one FI cursor per block
ending at forcedInclusionHead, interior leaves that hash to cutHash, and valid execution. -/
def Certified (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (origin : GenerationOrigin) (st : Statement) : Prop :=
  ∃ originKeys seg cursors, CertifiesSegment rules guest valid origin st originKeys seg cursors

/-- A certified landing: the statement is `Certified` under the generation origin record its
reference block holds. -/
def CertifiedLanding (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (st : Statement) : Prop :=
  ∃ origin, guest.openOrigin st.referenceHash st.generation = some origin ∧
    Certified rules guest valid origin st

/-- Verifier soundness, discharged by the soundness of both proof systems and their guests and
the collision resistance of the statement encoding: a statement both proofs verify is a
certified landing. -/
def VerifierSound (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid) : Prop :=
  ∀ st proof, rules.verifyProof (rules.statementHash st) proof = true →
    CertifiedLanding rules guest valid st

/-- Proof completeness (MODEL-1-1, MODEL-1-2), discharged by the guests, the provers and the
pinned verifier: every certified statement has a proof that both sub-verifiers accept. -/
def ProofComplete (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid) : Prop :=
  ∀ st origin, guest.openOrigin st.referenceHash st.generation = some origin →
    Certified rules guest valid origin st → ∃ proof, rules.verifyProof (rules.statementHash st) proof = true

/-- The verifier accepts no statement whose terminal EL hash is 0. `land` does not check it,
and step 2 rejects an origin record with EL hash 0. Discharged by `VerifierSound` with
keccak256 preimage resistance: a certified terminal hash is an EL header's keccak256. -/
def LandedHashNonzero (rules : LandRules) : Prop :=
  ∀ st proof, rules.verifyProof (rules.statementHash st) proof = true → st.input.lastBlockHash ≠ 0

/-- Block c + 1 of a recovered generation with the inputs of its landing. -/
structure NextBlock where
  block : SegmentBlock
  stateRoot : Hash
  /-- The FI head after the block. -/
  cursor : Nat
  reference : Nat
  deriving DecidableEq, Repr

/-- The landing of `next` alone, from c. -/
def NextBlock.input (next : NextBlock) (c : Nat) : LandInput :=
  ⟨c, c + 1, next.block.elHash, next.block.cometHash, next.stateRoot, next.reference, next.cursor⟩

/-- The segment (c, c + 1] from c's record. At the origin no earlier set is opened. -/
def NextBlock.segment (next : NextBlock) (record : Checkpoint) : Segment :=
  ⟨⟨record.height, record.elHash, record.cometHash⟩, ⟨[], []⟩, [next.block]⟩

/-- Consensus liveness, discharged by the holders of the origin's fallback keys running stock
CometBFT from the generation's genesis (RECOV-8.4-9): block c + 1's header opens at its Comet
hash, has an empty last_block_id, commits the fallback key set for c + 1 and c + 2, and has a
commit from more than 2/3 of those keys. -/
def FallbackSigns (guest : GuestRules) (inbox : Inbox) (generation : Nat)
    (originKeys : List Hash) (blk : SegmentBlock) : Prop :=
  ∃ origin members commit,
    inbox.originAt generation = some origin ∧
    fallback guest.boundary.committee origin.fallbackKeysHash originKeys = some members ∧
    guest.boundary.openCometHeader blk.cometHash = some blk.header ∧
    blk.header = ⟨origin.height + 1, none, guest.boundary.hashValidatorSet members,
      guest.boundary.hashValidatorSet members⟩ ∧
    blk.commit = some commit ∧
    validCommit guest.boundary.committee guest.verifyVote (guest.chainId generation)
      (origin.height + 1) blk.cometHash members commit = true

/-- Execution liveness, abstract and discharged by the L2 execution layer and proposers: block
c + 1 consumes at most the next queued FI entry, and its landing from c's record is valid
execution for the statement this environment gives it. -/
def ExecutionLive (rules : LandRules) (valid : ExecutionValid) (env : L1Env) (inbox : Inbox)
    (generation : Nat) (next : NextBlock) : Prop :=
  ∃ record, inbox.landingAt inbox.checkpoint = some record ∧
    inbox.fiHead ≤ next.cursor ∧ next.cursor ≤ inbox.fiTail ∧ next.cursor ≤ inbox.fiHead + 1 ∧
    valid (statement rules env generation (next.input inbox.checkpoint) record [])
      (next.segment record) [next.cursor] ∧ next.stateRoot ≠ 0

/-- L1 liveness, discharged by L1 and the lander: the reference block is past and readable,
its state holds the generation's origin record, and the transaction carries 1 to 6 blobs. -/
def L1Live (guest : GuestRules) (env : L1Env) (inbox : Inbox) (generation reference : Nat) :
    Prop :=
  reference < env.blockNumber ∧ env.blockHash reference ≠ 0 ∧
    guest.openOrigin (env.blockHash reference) generation = inbox.originAt generation ∧
    1 ≤ env.blobs.length ∧ env.blobs.length ≤ 6 ∧ env.signalServiceWriteOK = true

end Etna.Design.Land
