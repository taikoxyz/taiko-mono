import EtnaModel.L2StakingProtocol

namespace Etna.Design.Statements
open L2StakingProtocol

/-- Within a generation, a block's ruleset depends only on its timestamp and its planned stop only
on its parent's, not on which anchor the proposer picked (section 10.1). `before` and `after` are
the Inbox at two anchors that are both fresh for the block (CONS-3.4-8), with any calls of the
generation between them. The parent's timestamp is not after the block's. An owner call between the
anchors comes less than `maxAnchorAge` before the block's timestamp, so the value it sets does not
apply to the block yet. A pending value that already applied stays, because `scheduleRules` promotes
it to `activeRules`. -/
def FreshAnchorsAgreeOnSchedule : Prop :=
  ∀ {before after : Inbox} {origin : PerBlockCommittee.GenerationOrigin}
      {generation firstTime lastTime blockTime parentTime : Nat},
    before.generation = some generation →
    before.originAt generation = some origin →
    anchorFresh origin blockTime firstTime = true →
    anchorFresh origin blockTime lastTime = true →
    parentTime ≤ blockTime →
    CallsBetween firstTime lastTime before after →
    after.schedule.rulesetAt blockTime = before.schedule.rulesetAt blockTime ∧
      after.schedule.stopsAfter parentTime = before.schedule.stopsAfter parentTime

/-- The staking ledger's snapshot always forms a valid committee within the TAIKO supply
(STAKE-4.1-14e, COMM-4.3-3, COMM-4.3-4, COMM-4.3-7, COMM-4.3-8). Take a reachable ledger of a valid
deployment whose recorded total stake is at most 10^27 base units and whose snapshot lists a
member. 4.3's decoding then accepts the snapshot's words, and the members are exactly the occupied
records in seat order: their keys are valid and distinct, and each power is at least 1. Their sum is
at most CometBFT's limit because `Config.valid` has vp_unit ≥ 867,361,738, which is 10^27 divided by
that limit, rounded up. So the candidate is usable at the snapshot's height for every
`minTotalStake` that the total meets. The sentinel 2^256 − 1 is above the supply, so the total never
meets it. Key validity and distinctness come from `ValidRegistration`, and that L2 holds no more
TAIKO than the supply is a premise about the token. -/
def SnapshotFormsCommittee : Prop :=
  ∀ {adapters : L2Staking.Adapters} {rules : PerBlockCommittee.Rules} {address : Hash → Nat}
      {s : L2Staking.State} {unsettled evidenceWindow : Nat},
    ValidRegistration rules adapters address →
    L2Staking.Reachable adapters s →
    s.config.valid unsettled evidenceWindow = true →
    s.snapshot.totalStake ≤ taikoSupply →
    s.snapshot.members ≠ [] →
    PerBlockCommittee.candidateMembers rules (snapshotWords s.snapshot).seats =
      some (snapshotMembers s.snapshot) ∧
    ∀ threshold ≤ s.snapshot.totalStake,
      PerBlockCommittee.usableCandidate rules s.snapshot.height threshold
        (snapshotWords s.snapshot) = some (snapshotMembers s.snapshot)

end Etna.Design.Statements
