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

end Etna.Design.Statements
