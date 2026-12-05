import EtnaModel.LandingSegment
import EtnaModel.L2StakingProtocol

/-! Accountable finality (section 1, "Finality" and "Slashing scope"). Who answers for two
conflicting commits depends on who signs. A candidate's members are seated bonds, which
`slashDoubleSign` can take for a same-round double sign while the evidence window lasts. The
fallback key set's keys have power 1 and no stake: a double sign by one of them reverts unless
a bond is registered to the same key (COMM-4.3-8c, LIMIT-12-23). Vote and signature encodings,
address derivation and token transfers are the adapters' of `PerBlockGuest` and `L2Staking`. -/
namespace Etna.Design.Accountability
open PerBlockCommittee PerBlockGuest LandingSegment

/-- The members of `members` with counted precommits in both commits. -/
def commonSigners (verify : VerifyVote) (chainId : String) (members : List Member)
    (first second : Commit) : List Member :=
  signingMembers verify chainId (signingMembers verify chainId members first) second

/-- STAKE-4.1-32's vote pair as the guest decodes it: two votes of `key` that verify under one
chain id, which carries the generation, of one type, height and round, with different block
ids. -/
def DoubleSign (verify : VerifyVote) (chainId : String) (key : Hash) (a b : Vote) : Prop :=
  a.key = key ∧ b.key = key ∧ (a.voteType = 1 ∨ a.voteType = 2) ∧ a.voteType = b.voteType ∧
    a.height = b.height ∧ a.round = b.round ∧ a.blockId ≠ b.blockId ∧
    verify chainId a = true ∧ verify chainId b = true

/-- Two lists of landed blocks hold different blocks, by Comet hash, at `height`. -/
def ConflictAt (first second : List SegmentBlock) (height : Nat) : Prop :=
  ∃ x ∈ first, ∃ y ∈ second, x.header.height = height ∧ y.header.height = height ∧
    x.cometHash ≠ y.cometHash

/-- `height` is the lowest height at which the two lists conflict, and `x` and `y` are their
blocks there. -/
def ForkAt (first second : List SegmentBlock) (height : Nat) (x y : SegmentBlock) : Prop :=
  x ∈ first ∧ y ∈ second ∧ x.header.height = height ∧ y.header.height = height ∧
    x.cometHash ≠ y.cometHash ∧ ∀ lower < height, ¬ ConflictAt first second lower

/-- `commit` is the commit of a block of `blocks` at or above `blk` that opens at its hash,
descends from `blk` through last-block hashes and passes `validCommit` for `members`. -/
def Certifies (rules : BoundaryRules) (verify : VerifyVote) (chainId : String)
    (members : List Member) (blocks : List SegmentBlock) (blk : SegmentBlock) (commit : Commit) :
    Prop :=
  ∃ signed ∈ blocks, blk.header.height ≤ signed.header.height ∧
    rules.openCometHeader signed.cometHash = some signed.header ∧ signed.commit = some commit ∧
    validCommit rules.committee verify chainId signed.header.height signed.cometHash members
      commit = true ∧
    followLinks rules signed.header (signed.header.height - blk.header.height) = some blk.header

/-- One call to the L2 staking contract at an L2 height: the block start, or a transaction. -/
inductive StakingCall where
  | blockStart (generation missBitmap : Nat) (systemSucceeded : Bool)
  | transaction (timestamp caller : Nat) (action : L2Staking.Action)
  deriving DecidableEq, Repr

/-- The staking state after one call. A transaction that reverts leaves the state as it was. -/
def applyCall (adapters : L2Staking.Adapters) (s : L2Staking.State) :
    Nat × StakingCall → L2Staking.State
  | (height, .blockStart generation missBitmap systemSucceeded) =>
    L2Staking.onBlockStart s height L2Staking.systemCaller generation missBitmap systemSucceeded
  | (height, .transaction timestamp caller action) =>
    ((L2Staking.execute s adapters ⟨height, timestamp, caller, false⟩ action).map
      L2Staking.Result.state).getD s

def runCalls (adapters : L2Staking.Adapters) (s : L2Staking.State)
    (calls : List (Nat × StakingCall)) : L2Staking.State :=
  calls.foldl (applyCall adapters) s

/-- The states the staking contract reaches from its empty ledger, by calls at any heights. -/
def StakingReachable (adapters : L2Staking.Adapters) (s : L2Staking.State) : Prop :=
  ∃ config calls, s = runCalls adapters (L2Staking.State.empty config) calls

/-- Registration premise (STAKE-4.1-4): the adapter accepts only a canonical compressed key,
whose prefix fits the snapshot record's prefix byte and whose ckAddr is the address of that key.
`address` is the derivation the vote recovery uses too. -/
def CanonicalRegistration (adapters : L2Staking.Adapters) (address : Hash → Nat) : Prop :=
  ∀ caller key pop, adapters.registerOK caller key pop = true →
    key.ckPrefix < 2^8 ∧ key.ckAddr = address (compressedKey key.ckPrefix key.ckX)

/-- Token premise: every list of payments the staking contract makes from the principal it
holds succeeds. -/
def PaysOut (adapters : L2Staking.Adapters) : Prop :=
  ∀ transfers : List L2Staking.Transfer,
    (∀ transfer ∈ transfers, ∃ to amount, transfer = .pay to amount) →
      adapters.transfersOK transfers = true

/-- The tokens a list of transfers pays out. -/
def paidOut : List L2Staking.Transfer → Nat
  | [] => 0
  | .pay _ amount :: rest => amount + paidOut rest
  | .receive _ _ :: rest => paidOut rest

/-- A guest vote as the reporter submits it to `slashDoubleSign`: decoded fields and signature. -/
structure Report where
  vote : L2Staking.Vote
  signature : Hash
  deriving DecidableEq, Repr

/-- Encoding premise (appendix A, STAKE-4.1-31, STAKE-4.1-33): a vote that verifies under
`chainId`, the chain id of `generation`, is reported with its type, height and round, that
generation and a block identity that keeps distinct ids distinct, and the staking contract
recovers the address of the vote's key from the reported signature. -/
def ReportsVotes (verify : VerifyVote) (chainId : String) (generation : Nat)
    (address : Hash → Nat) (recover : L2Staking.Vote → Hash → Option Nat)
    (report : Vote → Report) : Prop :=
  (∀ vote, verify chainId vote = true →
    (report vote).vote.kind = vote.voteType ∧ (report vote).vote.height = vote.height ∧
      (report vote).vote.round = vote.round ∧ (report vote).vote.generation = generation ∧
      recover (report vote).vote (report vote).signature = some (address vote.key)) ∧
  ∀ a b, verify chainId a = true → verify chainId b = true →
    (report a).vote.blockId = (report b).vote.blockId → a.blockId = b.blockId

end Etna.Design.Accountability
