import EtnaModel.L2StakingProtocol
import EtnaModel.LandingSegment
import EtnaModel.Encoding

/-! The L1 `land` transition (6.1) on the Inbox slice of `L2StakingProtocol`, the calls that
reach an Inbox state from the start write, and the premises that say what a verified landing
statement means. Hashing, the statement encoding, the proof verifier and the L1 block-hash,
blob and state reads are adapters. -/
namespace Etna.Design.Land
open PerBlockCommittee PerBlockGuest LandingSegment L2StakingProtocol

/-- `LandInput`'s six fields (LAND-6.1-13). -/
structure LandInput where
  parentHeight : Nat
  lastHeight : Nat
  lastBlockHash : Hash
  lastCometHash : Hash
  lastStateRoot : Hash
  l1ReferenceBlockNumber : Nat
  deriving DecidableEq, Repr

/-- The variable words of ENC-A-35. The tag, L1 chain ID, Inbox address and config hash are
fixed by `LandRules.statementHash`. The reference hash commits the number through its header. -/
structure Statement where
  generation : Nat
  parent : ProofCheckpoint
  terminal : ProofCheckpoint
  lastStateRoot : Hash
  referenceHash : Hash
  blobsHash : Hash
  cutHash : Hash
  deriving DecidableEq, Repr

/-- The deployment's hashing and verifier adapters and the `maxBatchBlocks` immutable. -/
structure LandRules where
  /-- `cutLeaf(x) = keccak256(abi.encode(x, blockHash, cometHash))`. -/
  cutLeaf : Nat → Hash → Hash → Hash
  /-- `keccak256(abi.encodePacked(leaves))`. -/
  cutHash : List Hash → Hash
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

/-- Step 5's statement for a landing of `generation` from p's record `origin`. -/
def statement (rules : LandRules) (env : L1Env) (generation : Nat) (input : LandInput)
    (origin : Checkpoint) (leaves : List Hash) : Statement :=
  ⟨generation, ⟨input.parentHeight, origin.elHash, origin.cometHash⟩,
    ⟨input.lastHeight, input.lastBlockHash, input.lastCometHash⟩, input.lastStateRoot,
    env.blockHash input.l1ReferenceBlockNumber, rules.blobsHash env.blobs, rules.cutHash leaves⟩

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
    if -- 1. Range.
        start ≤ p ∧ p ≤ c ∧ c < h ∧ h < limit48 ∧ h - p ≤ rules.maxBatchBlocks ∧
        -- 2. A written parent record.
        origin.elHash ≠ 0 ∧
        -- 3. The leaves of (p,h); the leaf at c matches c's record.
        leaves.length = h - p - 1 ∧
        (c ≤ p ∨ leaves[c - p - 1]? =
          some (rules.cutLeaf c current.elHash current.cometHash)) ∧
        -- 4. A past reference block with a readable hash, and 1 to 6 blobs.
        input.l1ReferenceBlockNumber < env.blockNumber ∧
        env.blockHash input.l1ReferenceBlockNumber ≠ 0 ∧
        1 ≤ env.blobs.length ∧ env.blobs.length ≤ 6 ∧
        -- 5. Both proofs verify the statement.
        rules.verifyProof (rules.statementHash (statement rules env generation input origin leaves))
          proof = true ∧
        -- 6. SignalService.saveCheckpoint must succeed for the atomic update to commit.
        input.lastStateRoot ≠ 0 ∧ env.signalServiceWriteOK = true then
      -- The record's parent is c, never p.
      some { inbox with
        checkpoint := h, checkpointHash := input.lastBlockHash,
        landings := ⟨h, input.lastBlockHash, input.lastCometHash, generation, c⟩ ::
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
  | scheduleRules {inbox : Inbox} {schedule : RulesSchedule}
      {caller expected ruleset time timestamp : Nat} :
      L2StakingProtocol.scheduleRules inbox caller expected ruleset time timestamp =
        some schedule → Step rules inbox { inbox with schedule }
  | scheduleStop {inbox : Inbox} {schedule : RulesSchedule}
      {caller expected time timestamp : Nat} :
      L2StakingProtocol.scheduleStop inbox caller expected time timestamp = some schedule →
      Step rules inbox { inbox with schedule }

/-- Any sequence of modeled calls after a recovery authorization was issued. -/
inductive Steps (rules : LandRules) (initial : Inbox) : Inbox → Prop
  | refl : Steps rules initial initial
  | step {inbox next : Inbox} :
      Steps rules initial inbox → Step rules inbox next → Steps rules initial next

/-- The Inbox states that the start write at S = `genesisHeight` with the start's hash
`startHash`, then any sequence of modeled calls, reach. The start can inherit a rules
schedule and an invalidated recovery nonce (START-10.1-5c, RECOV-8.3-9). -/
inductive Reachable (rules : LandRules) (genesisHeight startHash : Nat) : Inbox → Prop
  | start {owner : Nat} {settings : FallbackSettings} {timing : GenerationTiming}
      {schedule : RulesSchedule} {nonce l1Block timestamp : Nat} {inbox : Inbox} :
      L2StakingProtocol.start { owner, settings, timing, schedule, recoveryNonce := nonce }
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
  leaves[inbox.checkpoint - input.parentHeight - 1]? =
    some (rules.cutLeaf inbox.checkpoint tip.elHash tip.cometHash)

/-! ### What a verified statement means -/

/-- The guest's adapters: the landing segment's, the generation's chain_id (appendix A;
`Encoding.ChainIdsFrom` states its derivation) and the slot 258 origin record of a generation
under the L1 block with a given hash (PROOF-6.2-11, PROOF-6.2-14). -/
structure GuestRules where
  boundary : BoundaryRules
  verifyVote : VerifyVote
  chainId : Nat → String
  openOrigin : Hash → Nat → Option GenerationOrigin

/-- The execution adapter checks EL execution from parentHash to lastBlockHash and lastStateRoot,
the decision words of the blocks in between (PROOF-6.2-12), envelopes, anchors under the reference
block, and blob binding (PROOF-6.2-20 to PROOF-6.2-45). -/
abbrev ExecutionValid := Statement → Segment → Prop

/-- Correspondence between the cut hash adapters and the Solidity ABI bytes. -/
def CutEncodingMatches (rules : LandRules) (keccak : Encoding.Keccak256) : Prop :=
  rules.cutLeaf = Encoding.hashCutLeaf keccak ∧ rules.cutHash = Encoding.hashCut keccak

/-- The packed array and the frontier leaf bind the compared preimages. -/
def CutKeccakBinding (keccak : Encoding.Keccak256) (c : Nat) (leaves : List Hash)
    (tip : Checkpoint) : Prop :=
  (∀ other, (∀ leaf ∈ other, leaf < limit256) →
    Encoding.KeccakBinds keccak (Encoding.packedCutLeaves leaves)
      (Encoding.packedCutLeaves other)) ∧
  (∀ elHash cometHash, elHash < limit256 → cometHash < limit256 →
      Encoding.KeccakBinds keccak
        (Encoding.cutLeafPreimage c tip.elHash tip.cometHash)
        (Encoding.cutLeafPreimage c elHash cometHash))

/-- The guest decodes bytes32 block hashes and computes bytes32 cut leaves. -/
def GuestCutWidths (rules : LandRules) (valid : ExecutionValid) : Prop :=
  (∀ height elHash cometHash, rules.cutLeaf height elHash cometHash < limit256) ∧
  ∀ st segment, valid st segment →
    ∀ block ∈ segment.blocks, block.elHash < limit256 ∧ block.cometHash < limit256

/-- Binding for this transaction's decoded cut vector and actual frontier leaf. The candidate
values come from bytes32 digests and uint fields, so the same bytes cannot be read as wider Nats. -/
def LandingCutBinding (rules : LandRules) (c : Nat) (leaves : List Hash)
    (tip : Checkpoint) : Prop :=
  (∀ other, (∀ leaf ∈ other, leaf < limit256) →
      rules.cutHash leaves = rules.cutHash other → leaves = other) ∧
  (∀ elHash cometHash, elHash < limit256 → cometHash < limit256 →
      rules.cutLeaf c tip.elHash tip.cometHash =
      rules.cutLeaf c elHash cometHash →
      elHash = tip.elHash ∧ cometHash = tip.cometHash)

/-- The cut leaves of the heights strictly inside (p,h): every block's but the last. -/
def interiorLeaves (rules : LandRules) (seg : Segment) : List Hash :=
  seg.blocks.dropLast.map fun blk ↦
    rules.cutLeaf blk.header.height blk.elHash blk.cometHash

/-- A particular segment satisfies the guest's certified statement. -/
def CertifiesSegment (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (origin : GenerationOrigin) (st : Statement) (originKeys : List Hash)
    (seg : Segment) : Prop :=
  acceptSegment guest.boundary guest.verifyVote (guest.chainId st.generation) origin originKeys
    seg = true ∧
  seg.checkpoint = st.parent ∧
  terminalCheckpoint seg = some st.terminal ∧
  st.cutHash = rules.cutHash (interiorLeaves rules seg) ∧
  valid st seg

/-- A certified statement: some segment that `acceptSegment` accepts under the generation's
origin leads from p's record to (h, lastBlockHash, lastCometHash), with interior leaves
that hash to cutHash and valid execution. -/
def Certified (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (origin : GenerationOrigin) (st : Statement) : Prop :=
  ∃ originKeys seg, CertifiesSegment rules guest valid origin st originKeys seg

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
  ∀ st proof, rules.verifyProof (rules.statementHash st) proof = true → st.terminal.elHash ≠ 0

/-- Block c + 1 of a recovered generation with the inputs of its landing. -/
structure NextBlock where
  block : SegmentBlock
  stateRoot : Hash
  reference : Nat
  deriving DecidableEq, Repr

/-- The landing of `next` alone, from c. -/
def NextBlock.input (next : NextBlock) (c : Nat) : LandInput :=
  ⟨c, c + 1, next.block.elHash, next.block.cometHash, next.stateRoot, next.reference⟩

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

/-- The L2 execution layer and proposers supply a valid block c + 1 whose state root is nonzero.
Its execution starts at c's record and satisfies this environment's statement. -/
def ExecutionLive (rules : LandRules) (valid : ExecutionValid) (env : L1Env) (inbox : Inbox)
    (generation : Nat) (next : NextBlock) : Prop :=
  ∃ record, inbox.landingAt inbox.checkpoint = some record ∧
    valid (statement rules env generation (next.input inbox.checkpoint) record [])
      (next.segment record) ∧ next.stateRoot ≠ 0

/-- L1 liveness, discharged by L1 and the lander: the reference block is past and readable,
its state holds the generation's origin record, and the transaction carries 1 to 6 blobs. -/
def L1Live (guest : GuestRules) (env : L1Env) (inbox : Inbox) (generation reference : Nat) :
    Prop :=
  reference < env.blockNumber ∧ env.blockHash reference ≠ 0 ∧
    guest.openOrigin (env.blockHash reference) generation = inbox.originAt generation ∧
    1 ≤ env.blobs.length ∧ env.blobs.length ≤ 6 ∧ env.signalServiceWriteOK = true

end Etna.Design.Land
