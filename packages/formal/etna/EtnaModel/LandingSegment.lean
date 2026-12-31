import EtnaModel.PerBlockGuest

/-! A landing proof's block segment (p,h]. Each block carries its decoded CometBFT header, the
hash that opens it, its EL hash, the 4.3 decision words read from its post-state by the
execution the proof runs, and an optional commit. Header opening, set hashing, vote
verification and the post-state reads are adapters, as in `PerBlockGuest`. -/
namespace Etna.Design.LandingSegment
open PerBlockCommittee PerBlockGuest

structure SegmentBlock where
  cometHash : Hash
  elHash : Hash
  header : CometHeader
  /-- The staking words and anchor settings of this block's post-state. -/
  input : DecisionInput
  commit : Option Commit
  deriving DecidableEq, Repr

/-- A landing over (p,h]: the proof checkpoint p, the openings of the sets that sign p and
p + 1, and the blocks p + 1 through h in order. -/
structure Segment where
  checkpoint : ProofCheckpoint
  openings : ValidatorOpenings
  blocks : List SegmentBlock
  deriving DecidableEq, Repr

/-- The set that signs `height` in the landing: p + 1 and p + 2 come from the boundary
(PROOF-6.2-12a, PROOF-6.2-12b), every later height from the 4.3 decision at height − 2 over
that block's post-state (PROOF-6.2-12). -/
def segmentSet (rules : BoundaryRules) (origin : GenerationOrigin) (originKeys : List Hash)
    (seg : Segment) (height : Nat) : Option (List Member) := do
  let sets ← boundarySets rules origin originKeys seg.checkpoint seg.openings
  if height = seg.checkpoint.height + 1 then some sets.first
  else if height = seg.checkpoint.height + 2 then some sets.second
  else if seg.checkpoint.height + 2 < height then do
    let deciding ← seg.blocks[height - seg.checkpoint.height - 3]?
    decision rules.committee (height - 2) deciding.input.snapshot deciding.input.anchor
      deciding.input.fallbackKeys
  else none

/-- `members` is a set that one of `segments` supplies or its check derives: one of its two
openings, or the set that signs one of its heights or of the two heights after them. A segment from
the origin supplies openings that its check does not read. -/
def setsRead (rules : BoundaryRules) (origin : GenerationOrigin) (originKeys : List Hash)
    (segments : List Segment) (members : List Member) : Prop :=
  ∃ seg ∈ segments, members = seg.openings.current ∨ members = seg.openings.next ∨
    ∃ height, segmentSet rules origin originKeys seg height = some members

/-- The header reached from `header` by following `steps` last-block hashes, opening each. -/
def followLinks (rules : BoundaryRules) (header : CometHeader) : Nat → Option CometHeader
  | 0 => some header
  | steps + 1 => (followLinks rules header steps).bind fun reached ↦
      reached.lastBlockHash.bind rules.openCometHeader

/-- One block given the hash of the block before it. Its header opens at its hash and links
by last_block_id, which is empty only for the generation's first block (PROOF-6.2-15). Both
validator hashes commit the sets that sign it and its successor (PROOF-6.2-18). A commit is
required at the terminal block and wherever the successor's signing set differs, and is
checked against the set that signs this block (PROOF-6.2-16, PROOF-6.2-17). -/
def acceptBlock (rules : BoundaryRules) (verify : VerifyVote) (chainId : String)
    (origin : GenerationOrigin) (set : Nat → Option (List Member)) (previous : Hash)
    (terminal : Bool) (blk : SegmentBlock) : Bool :=
  rules.openCometHeader blk.cometHash == some blk.header &&
    blk.header.lastBlockHash ==
      (if blk.header.height = origin.height + 1 then none else some previous) &&
    match set blk.header.height, set (blk.header.height + 1) with
    | some current, some next =>
      blk.header.validatorsHash == rules.hashValidatorSet current &&
        blk.header.nextValidatorsHash == rules.hashValidatorSet next &&
        checkRequiredCommit rules.committee verify chainId blk.header.height blk.cometHash
          terminal current next blk.commit
    | _, _ => false

/-- Blocks at consecutive heights from `height`, the first after the block hashed `previous`;
only the last is terminal. -/
def acceptBlocks (rules : BoundaryRules) (verify : VerifyVote) (chainId : String)
    (origin : GenerationOrigin) (set : Nat → Option (List Member)) :
    Nat → Hash → List SegmentBlock → Bool
  | _, _, [] => true
  | height, previous, blk :: rest =>
    blk.header.height == height &&
      acceptBlock rules verify chainId origin set previous rest.isEmpty blk &&
      acceptBlocks rules verify chainId origin set (height + 1) blk.cometHash rest

/-- The guest's validator and commit checks over a nonempty landing (p,h]. -/
def acceptSegment (rules : BoundaryRules) (verify : VerifyVote) (chainId : String)
    (origin : GenerationOrigin) (originKeys : List Hash) (seg : Segment) : Bool :=
  !seg.blocks.isEmpty &&
    acceptBlocks rules verify chainId origin (segmentSet rules origin originKeys seg)
      (seg.checkpoint.height + 1) seg.checkpoint.cometHash seg.blocks

/-- The checkpoint a landing leaves at its terminal block h. -/
def terminalCheckpoint (seg : Segment) : Option ProofCheckpoint :=
  seg.blocks.getLast?.map fun last ↦ ⟨last.header.height, last.elHash, last.cometHash⟩

/-- Each landing starts at the checkpoint the one before it left. -/
def consecutive : List Segment → Bool
  | first :: second :: rest =>
    terminalCheckpoint first == some second.checkpoint && consecutive (second :: rest)
  | _ => true

/-- The post-state decision words of the landed block at `height`. -/
def landedInput (blocks : List SegmentBlock) (height : Nat) : Option DecisionInput :=
  (blocks.find? (·.header.height == height)).map (·.input)

/-- `blk`'s validator hashes commit the sets `set` gives it and its successor, and `blk` is an
ancestor through last-block hashes of a block of `blocks`, at or above it, whose commit passes
`validCommit` for the set that signs that block. Every height from `blk` to that block has the
same signing set: the same keys with the same powers. -/
def coveredByCommit (rules : BoundaryRules) (verify : VerifyVote) (chainId : String)
    (set : Nat → Option (List Member)) (blocks : List SegmentBlock) (blk : SegmentBlock) :
    Prop :=
  (∃ current next, set blk.header.height = some current ∧
    set (blk.header.height + 1) = some next ∧
    blk.header.validatorsHash = rules.hashValidatorSet current ∧
    blk.header.nextValidatorsHash = rules.hashValidatorSet next) ∧
  ∃ signed ∈ blocks, ∃ signers commit,
    blk.header.height ≤ signed.header.height ∧
    set signed.header.height = some signers ∧
    rules.openCometHeader signed.cometHash = some signed.header ∧
    signed.commit = some commit ∧
    validCommit rules.committee verify chainId signed.header.height signed.cometHash signers
      commit = true ∧
    (∀ height, blk.header.height ≤ height → height ≤ signed.header.height →
      ∃ members, set height = some members ∧ sameSigningSet members signers = true) ∧
    followLinks rules signed.header (signed.header.height - blk.header.height) = some blk.header

end Etna.Design.LandingSegment
