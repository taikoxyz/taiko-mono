import EtnaModel.LandingSegment
import EtnaModel.L2StakingProtocol

/-! Accountable finality (section 1, "Finality" and "Slashing scope"). Who answers for two
conflicting commits depends on who signs. A candidate's members held seats at the last
full store. A same-round double sign can cost them their remaining principal even after exit. The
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
ids. The height and the round lie in the rule's ranges. -/
def DoubleSign (verify : VerifyVote) (chainId : String) (key : Hash) (a b : Vote) : Prop :=
  a.key = key ∧ b.key = key ∧ (a.voteType = 1 ∨ a.voteType = 2) ∧ a.voteType = b.voteType ∧
    a.height = b.height ∧ a.round = b.round ∧ 0 < a.height ∧ a.height < 2^63 ∧ a.round < 2^31 ∧
    a.blockId ≠ b.blockId ∧ verify chainId a = true ∧ verify chainId b = true

/-- Two lists of landed blocks hold different blocks, by Comet hash, at `height`. Equal Comet hashes
give equal EL hashes only by the execution check of PROOF-6.2-20, which is outside this model. -/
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

/-- Registration premise (STAKE-4.1-6, STAKE-4.1-8, STAKE-4.1-10): the adapter accepts only a
canonical compressed key, whose prefix fits the snapshot record's prefix byte and whose ckAddr is
the address of that key. `address` is the derivation the vote recovery uses too. -/
def CanonicalRegistration (adapters : L2Staking.Adapters) (address : Hash → Nat) : Prop :=
  ∀ caller key pop, adapters.registerOK caller key pop = true →
    key.ckPrefix < 2^8 ∧ key.ckAddr = address (compressedKey key.ckPrefix key.ckX)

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
    (address : Hash → Nat) (recover : Nat → L2Staking.Vote → Hash → Option Nat)
    (report : Vote → Report) : Prop :=
  (∀ vote, verify chainId vote = true →
    (report vote).vote.kind = vote.voteType ∧ (report vote).vote.height = vote.height ∧
      (report vote).vote.round = vote.round ∧
      recover generation (report vote).vote (report vote).signature = some (address vote.key)) ∧
  ∀ a b, verify chainId a = true → verify chainId b = true →
    (report a).vote.blockId = (report b).vote.blockId → a.blockId = b.blockId

/-- `started` is the staking ledger after the block start of `height`. One history of calls in
height order leads to it from the empty contract of a deployment valid for U = `unsettled` and the
evidence window. A governance recovery at c voids the calls above c (RECOV-8-59), so the ledger of
the new generation does not continue a history that passes c. -/
def LedgerAt (adapters : L2Staking.Adapters) (unsettled evidenceWindow height : Nat)
    (started : L2Staking.State) : Prop :=
  ∃ config calls parent generation missBitmap result,
    parent = L2Staking.runCalls adapters (L2Staking.State.empty config) calls ∧
    calls.Pairwise (fun a b ↦ a.1 ≤ b.1) ∧ (∀ call ∈ calls, call.1 ≤ height) ∧
    parent.config.valid unsettled evidenceWindow = true ∧
    L2Staking.blockStartTransition parent height L2Staking.systemCaller generation missBitmap
      true = some result ∧ result.state = started

/-- `action` takes the whole principal `amount` of bond `id`. The contract accepts the call, and if
the token makes the transfers that this call orders, the call succeeds, leaves the bond no principal
and pays out `amount`. -/
def TakesAll (adapters : L2Staking.Adapters) (ledger : L2Staking.State) (ctx : L2Staking.Context)
    (action : L2Staking.Action) (id amount : Nat) : Prop :=
  ∃ ordered, L2Staking.transact ledger adapters ctx action = some ordered ∧
    (adapters.transfersOK ordered.transfers = true →
      ∃ result, L2Staking.execute ledger adapters ctx action = some result ∧
        (L2Staking.bondAt result.state id).map L2Staking.Bond.effStake = some 0 ∧
        L2Staking.paidOut result.transfers = amount)

/-- The bond registered to `signer` is not withdrawn, and `slashDoubleSign` on the reports `a` and
`b` takes all the principal it still holds. -/
def TakesPrincipal (adapters : L2Staking.Adapters) (ledger : L2Staking.State)
    (ctx : L2Staking.Context) (generation signer : Nat) (a b : Report) : Prop :=
  ∃ id held, L2Staking.bondForKey ledger signer = some id ∧
    L2Staking.bondAt ledger id = some held ∧ held.withdrawn = false ∧
    (0 < held.effStake → TakesAll adapters ledger ctx
      (.slashDoubleSign generation a.vote b.vote a.signature b.signature) id held.effStake)

end Etna.Design.Accountability
