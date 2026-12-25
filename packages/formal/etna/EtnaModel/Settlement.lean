import EtnaModel.Funds

/-! The settlement claims that compose the landing, recovery, committee and Bridge rules, and the
rollback after verifier failure (section 8). They say which landings lead to a checkpoint the Inbox
holds, which 4.3 set signed it, and what the Bridge pays for. -/
namespace Etna.Design.Settlement
open PerBlockCommittee PerBlockGuest LandingSegment L2StakingProtocol Land Funds SignalService

/-- The Inbox, with the SignalService checkpoints its landings saved, and the L1 Bridge. -/
structure L1State where
  inbox : Inbox
  bridge : Bridge.Contracts

/-- `_getStateRoot` of the L1 SignalService, whose `usesBeaconRoots` is false (START-10-5).
`atStart` holds the checkpoints saved up to the start write. -/
def l1StateRoot (atStart : List Saved) (inbox : Inbox) : Nat → Option Hash :=
  checkpointStateRoot (checkpointStore atStart inbox)

/-- The statement that a `land` call proves is a certified landing. `VerifierSound` gives this for
every call that `land` accepts. -/
def LandsCertified (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid) (env : L1Env)
    (inbox : Inbox) (input : LandInput) (leaves : List Hash) : Prop :=
  ∀ generation parent, inbox.generation = some generation →
    inbox.landingAt input.parentHeight = some parent →
    CertifiedLanding rules guest valid (statement rules env generation input parent leaves)

/-- The Inbox half of the settlement rollback, which a DAO upgrade executes together with a new
verifier (RECOV-8-26). It restores lastCheckpoint from the record at `height`, voids every later
record and the SignalService checkpoints they wrote (RECOV-8-27), and increments the recovery
nonce (RECOV-8-31). The generation and slot 258 stay (RECOV-8-32). -/
def rollback (inbox : Inbox) (height : Nat) : Option Inbox := do
  let trusted ← inbox.landingAt height
  if inbox.recoveryNonce + 1 < limit256 then
    some { inbox with
      checkpoint := height, checkpointHash := trusted.elHash,
      landings := inbox.landings.filter (·.height ≤ height),
      signals := inbox.signals.filter (·.height ≤ height),
      recoveryNonce := inbox.recoveryNonce + 1 }
  else none

/-- The Bridge half (RECOV-8-27a). A message that became `RETRIABLE` since `trusted`, the state
before the first bad landing, becomes `NEW`, so its signal must be proven again. The upgrade may
revoke earlier `RETRIABLE` messages too. It changes no other status. The specification asks for
more: its upgrade revokes from the start of that landing's L1 block, which this allows. -/
def Revokes (trusted failed next : Bridge.Contracts) : Prop :=
  ∀ message, (failed.status message = .retriable ∧ next.status message = .new) ∨
    (next.status message = failed.status message ∧
      (failed.status message = .retriable → trusted.status message = .retriable))

/-- The L1 states since the start write, newest first. The first index is `none` while every
landing the Inbox holds is certified. Once the verifier accepts a landing that need not be, it is
the state before that landing, which holds the last trusted one (RECOV-8-28). Each landing names
its own verifier, since an upgrade can replace it. -/
inductive History (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (adapters : Bridge.Adapters) (atStart : List Saved) (genesisHeight startHash : Nat) :
    Option L1State → List L1State → Prop
  | start {owner : Nat} {settings : FallbackSettings} {timing : GenerationTiming}
      {schedule : RulesSchedule} {nonce l1Block timestamp : Nat} {inbox : Inbox}
      {bridge : Bridge.Contracts} :
      L2StakingProtocol.start { owner, settings, timing, schedule, recoveryNonce := nonce }
        genesisHeight l1Block timestamp startHash = some inbox →
      History rules guest valid adapters atStart genesisHeight startHash none [⟨inbox, bridge⟩]
  /-- A certified landing. Its reference block is an earlier block of the same L1 chain, so a slot
  258 record that the guest opens in it is one that a state in the list held (PROOF-6.2-11). -/
  | landed {l1 : L1State} {past : List L1State} {inbox : Inbox} {env : L1Env} {input : LandInput}
      {leaves : List Hash} {proof : List UInt8} {verifyProof : Hash → List UInt8 → Bool} :
      History rules guest valid adapters atStart genesisHeight startHash none (l1 :: past) →
      land { rules with verifyProof } env l1.inbox input leaves proof = some inbox →
      LandsCertified rules guest valid env l1.inbox input leaves →
      (∀ generation origin, guest.openOrigin (env.blockHash input.l1ReferenceBlockNumber)
        generation = some origin →
        ∃ earlier ∈ l1 :: past, earlier.inbox.originAt generation = some origin) →
      History rules guest valid adapters atStart genesisHeight startHash none
        (⟨inbox, l1.bridge⟩ :: l1 :: past)
  /-- A landing about which nothing is known, the first one or a later one. -/
  | failed {trusted : Option L1State} {l1 : L1State} {past : List L1State} {inbox : Inbox}
      {env : L1Env} {input : LandInput} {leaves : List Hash} {proof : List UInt8}
      {verifyProof : Hash → List UInt8 → Bool} :
      History rules guest valid adapters atStart genesisHeight startHash trusted (l1 :: past) →
      land { rules with verifyProof } env l1.inbox input leaves proof = some inbox →
      History rules guest valid adapters atStart genesisHeight startHash
        (some (trusted.getD l1)) (⟨inbox, l1.bridge⟩ :: l1 :: past)
  /-- Any other modeled Inbox call. -/
  | called {trusted : Option L1State} {l1 : L1State} {past : List L1State} {inbox : Inbox} :
      History rules guest valid adapters atStart genesisHeight startHash trusted (l1 :: past) →
      Step rules l1.inbox inbox → inbox.landings = l1.inbox.landings →
      History rules guest valid adapters atStart genesisHeight startHash trusted
        (⟨inbox, l1.bridge⟩ :: l1 :: past)
  | bridgeCalled {trusted : Option L1State} {l1 : L1State} {past : List L1State}
      {bridge : Bridge.Contracts} {call : Bridge.Call} :
      History rules guest valid adapters atStart genesisHeight startHash trusted (l1 :: past) →
      Bridge.step adapters (l1StateRoot atStart l1.inbox) l1.bridge call = some bridge →
      History rules guest valid adapters atStart genesisHeight startHash trusted
        (⟨l1.inbox, bridge⟩ :: l1 :: past)
  | rolledBack {trusted l1 : L1State} {past : List L1State} {inbox : Inbox}
      {bridge : Bridge.Contracts} :
      History rules guest valid adapters atStart genesisHeight startHash (some trusted)
        (l1 :: past) →
      rollback l1.inbox trusted.inbox.checkpoint = some inbox →
      Revokes trusted.bridge l1.bridge bridge →
      History rules guest valid adapters atStart genesisHeight startHash none
        (⟨inbox, bridge⟩ :: l1 :: past)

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

/-- No two different sets that `links` read collide: neither the fallback key sets their guests
opened for the origin's fallbackKeysHash (keccak256), nor the validator sets their segments read. -/
structure HashesBind (guest : GuestRules) (origin : GenerationOrigin) (links : List Link) :
    Prop where
  fallbackKeys : ∀ link ∈ links, ∀ other ∈ links, ∀ members otherMembers,
    fallback guest.boundary.committee origin.fallbackKeysHash link.originKeys = some members →
    fallback guest.boundary.committee origin.fallbackKeysHash other.originKeys =
      some otherMembers → members = otherMembers
  validatorSets : guest.boundary.SetHashBinds fun members ↦
    ∃ link ∈ links, setsRead guest.boundary origin link.originKeys [link.segment] members

/-- Consecutive certified landings lead to `record` and `signal`. Whichever landings do, the
committee signed `record`, unless two sets that those landings read have one hash. -/
def Settled (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid) (inbox : Inbox)
    (record : Checkpoint) (signal : Signal) : Prop :=
  (∃ origin links, Lands rules guest valid inbox origin links record signal) ∧
  ∀ origin links, Lands rules guest valid inbox origin links record signal →
    HashesBind guest origin links →
      ∃ originKeys, SignedByCommittee guest origin originKeys (landedBlocks links) record

/-- `message`'s signal has a Merkle proof against the state root of a checkpoint that the L1
SignalService holds: one from before the start, or one that a landing saved. -/
def Proven (adapters : Bridge.Adapters) (atStart : List Saved) (inbox : Inbox)
    (landed : Signal → Prop) (message : Hash) : Prop :=
  (∃ saved ∈ atStart, ∃ proof,
    adapters.verifyMerkle saved.root (adapters.signalSlot message) proof = true) ∨
  ∃ signal ∈ inbox.signals, landed signal ∧ ∃ proof,
    adapters.verifyMerkle signal.stateRoot (adapters.signalSlot message) proof = true

/-- Execution soundness at a landing's end: the decision words that a later landing opens at its
terminal block's height and EL hash are those its execution produced (PROOF-6.2-12b). -/
def ExecutionOpensPostState (guest : GuestRules) (valid : ExecutionValid) : Prop :=
  ∀ st segment, valid st segment → ∀ last ∈ segment.blocks.getLast?,
    guest.boundary.openParentDecision last.header.height last.elHash = some last.input

end Etna.Design.Settlement
