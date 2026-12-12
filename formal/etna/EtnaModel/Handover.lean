import EtnaModel.L2StakingProtocol
import EtnaModel.PerBlockGuest

/-! DAO checks before lowering minTotalStake (RECOV-8-20a, RECOV-8-21).
These checks govern the operator. They do not change the contract or committee selection. -/
namespace Etna.Design.Handover
open PerBlockCommittee
open PerBlockGuest (votingPower)

/-- The adapter supplies the latest stored snapshot and verified information for each key.
Ready means online, synced to this generation and able to sign through a guarded signer.
An unverifiable observation is represented by none at the call site. -/
structure Observation where
  snapshot : L2Staking.Snapshot
  ready : Hash → Bool
  controller : Hash → Nat

def powerChecks (members : List Member) (ready : Hash → Bool) (controller : Hash → Nat) : Bool :=
  let total := votingPower members
  let available := votingPower (members.filter fun m ↦ ready m.key)
  decide (2 * total < 3 * available) && members.all fun m ↦
    let controlled := members.filter fun n ↦ controller n.key == controller m.key
    decide (3 * votingPower controlled < total)

/-- A forfeiture is a transaction, so a full store in its own block precedes it. -/
def check (rules : Rules) (lastForfeiture : Nat) (observation : Option Observation) : Bool :=
  observation.any fun o ↦
    decide (lastForfeiture < o.snapshot.lastFullStoreHeight) &&
      (candidateMembers rules (L2StakingProtocol.snapshotWords o.snapshot).seats).any
        (fun members ↦ powerChecks members o.ready o.controller)

def mayLowerThreshold (rules : Rules) (lastForfeiture : Nat)
    (scheduling execution : Option Observation) : Bool :=
  check rules lastForfeiture scheduling && check rules lastForfeiture execution

end Etna.Design.Handover
