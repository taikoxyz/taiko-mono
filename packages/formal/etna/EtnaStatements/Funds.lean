import EtnaModel.Funds

namespace Etna.Design.Statements
open Land L2StakingProtocol SignalService Funds

/-- Checkpoints only grow. From every reachable Inbox state, each modeled call keeps or raises c,
leaves the slot 257 record at every height at or below c as it was (none is overwritten,
removed or added there), and keeps the state root of every SignalService checkpoint a landing saved
readable at its height. A `Signal` also names the block hash that the landing supplied, which the
SignalService emits and does not store. The modeled calls include no upgrade: the spec's single
exception, the settlement rollback a DAO upgrade executes after verifier failure (RECOV-8-27),
is `Settlement.rollback`. -/
def CheckpointsOnlyGrow : Prop :=
  ∀ {rules : LandRules} {genesisHeight startHash : Nat} {inbox next : Inbox},
    Reachable rules genesisHeight startHash inbox →
    Step rules inbox next →
    inbox.checkpoint ≤ next.checkpoint ∧
    (∀ height ≤ inbox.checkpoint, next.landingAt height = inbox.landingAt height) ∧
    (∀ height signal, inbox.signalAt height = some signal → next.signalAt height = some signal)

end Etna.Design.Statements
