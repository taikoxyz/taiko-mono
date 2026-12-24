import EtnaModel.Funds

/-! The settlement claim that composes the landing, recovery and consensus rules: which landings
lead to a checkpoint the Inbox holds, and which 4.3 set signed it. -/
namespace Etna.Design.Settlement
open PerBlockCommittee PerBlockGuest LandingSegment L2StakingProtocol Land Funds

/-- An Inbox's states, newest first: the start write, then any sequence of modeled calls. A
landing's reference block is an earlier block of the same L1 chain, so a slot 258 record that the
guest opens in it is one that a state in the list held (PROOF-6.2-11). -/
inductive History (rules : LandRules) (guest : GuestRules) (genesisHeight startHash : Nat) :
    List Inbox → Prop
  | start {owner : Nat} {settings : FallbackSettings} {timing : GenerationTiming}
      {schedule : RulesSchedule} {nonce l1Block timestamp : Nat} {inbox : Inbox} :
      L2StakingProtocol.start { owner, settings, timing, schedule, recoveryNonce := nonce }
        genesisHeight l1Block timestamp startHash = some inbox →
      History rules guest genesisHeight startHash [inbox]
  | landed {inbox next : Inbox} {past : List Inbox} {env : L1Env} {input : LandInput}
      {leaves : List Hash} {proof : List UInt8} :
      History rules guest genesisHeight startHash (inbox :: past) →
      land rules env inbox input leaves proof = some next →
      (∀ generation origin, guest.openOrigin (env.blockHash input.l1ReferenceBlockNumber)
        generation = some origin →
        ∃ earlier ∈ inbox :: past, earlier.originAt generation = some origin) →
      History rules guest genesisHeight startHash (next :: inbox :: past)
  | called {inbox next : Inbox} {past : List Inbox} :
      History rules guest genesisHeight startHash (inbox :: past) → Step rules inbox next →
      next.landings = inbox.landings →
      History rules guest genesisHeight startHash (next :: inbox :: past)

/-- One landing: its statement, with the fallback key list and the segment its guest opened. -/
structure Link where
  statement : Statement
  originKeys : List Hash
  segment : Segment
  deriving DecidableEq, Repr

/-- `links` are consecutive certified landings of `record`'s generation. The first starts at the
slot 257 record the Inbox holds at the generation's start height, and the last one left `record`
and saved `signal`. -/
structure Lands (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid) (inbox : Inbox)
    (origin : GenerationOrigin) (links : List Link) (record : Checkpoint) (signal : Signal) :
    Prop where
  recorded : inbox.originAt record.generation = some origin
  first : ∃ base ∈ inbox.landings, base.height = origin.height ∧
    links.head?.map (·.segment.checkpoint) = some ⟨base.height, base.elHash, base.cometHash⟩
  chained : consecutive (links.map Link.segment) = true
  certified : ∀ link ∈ links, link.statement.generation = record.generation ∧
    CertifiesSegment rules guest valid origin link.statement link.originKeys link.segment
  last : ∃ link, links.getLast? = some link ∧
    record = landedRecord link.statement record.parent ∧ signal = savedSignal link.statement

/-- The blocks of `links` in height order. -/
def landedBlocks (links : List Link) : List SegmentBlock :=
  (links.map Link.segment).flatMap Segment.blocks

/-- The last of `blocks` is `record`'s block, and its commit carries more than two-thirds of the
voting power of the set that `signingSet` gives `record`'s height from the origin's fallback keys
and the blocks' own post-states. Every block is covered by such a commit at or above it. -/
structure SignedByCommittee (guest : GuestRules) (origin : GenerationOrigin)
    (originKeys : List Hash) (blocks : List SegmentBlock) (record : Checkpoint) : Prop where
  terminal : ∃ last members commit, blocks.getLast? = some last ∧
    last.header.height = record.height ∧ last.elHash = record.elHash ∧
    last.cometHash = record.cometHash ∧
    signingSet guest.boundary.committee origin originKeys (landedInput blocks) record.height =
      some members ∧
    last.commit = some commit ∧
    validCommit guest.boundary.committee guest.verifyVote (guest.chainId record.generation)
      record.height record.cometHash members commit = true
  covered : ∀ blk ∈ blocks, coveredByCommit guest.boundary guest.verifyVote
    (guest.chainId record.generation)
    (signingSet guest.boundary.committee origin originKeys (landedInput blocks)) blocks blk

/-- `record` and `signal` come from one landing that the committee signed. -/
def Settled (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid) (inbox : Inbox)
    (record : Checkpoint) (signal : Signal) : Prop :=
  ∃ origin originKeys links, Lands rules guest valid inbox origin links record signal ∧
    SignedByCommittee guest origin originKeys (landedBlocks links) record

/-- Execution soundness at a landing's end: the decision words that a later landing opens at its
terminal block's height and EL hash are those its execution produced (PROOF-6.2-12b). -/
def ExecutionOpensPostState (guest : GuestRules) (valid : ExecutionValid) : Prop :=
  ∀ st segment, valid st segment → ∀ last ∈ segment.blocks.getLast?,
    guest.boundary.openParentDecision last.header.height last.elHash = some last.input

/-- A fallbackKeysHash opens to one set. This takes keccak256 as ideal, like `SetHashBinds`;
`PerBlockCommittee.fallback_opening_unique` derives it from a collision-free hash. -/
def FallbackHashBinds (guest : GuestRules) : Prop :=
  ∀ expected keys others members otherMembers,
    fallback guest.boundary.committee expected keys = some members →
    fallback guest.boundary.committee expected others = some otherMembers →
    members = otherMembers

end Etna.Design.Settlement
