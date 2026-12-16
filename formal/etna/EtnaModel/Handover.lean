import EtnaModel.L2StakingProtocol
import EtnaModel.PerBlockGuest

/-! DAO checks before lowering minTotalStake (RECOV-8-20a, RECOV-8-21).
These checks govern the operator. They do not change the contract or committee selection. -/
namespace Etna.Design.Handover
open PerBlockCommittee
open PerBlockGuest (votingPower)

/-- The adapter supplies the latest stored snapshot and verified information for each key.
`lastRelease` is the height of the latest forfeiture or seat-releasing `setMinStake`, if any.
`pending` holds while any `forfeit` or `setMinStake` message is outstanding, including a
delayed or retriable one. The model assumes the DAO pauses both messages during handover.
Ready means online, synced to this generation and able to sign through a guarded signer.
An unverifiable observation is represented by none at the call site. -/
structure Observation where
  snapshot : L2Staking.Snapshot
  lastRelease : Option Nat
  pending : Bool
  ready : Hash → Bool
  controller : Hash → Nat

def powerChecks (members : List Member) (ready : Hash → Bool) (controller : Hash → Nat) : Bool :=
  let total := votingPower members
  let available := votingPower (members.filter fun m ↦ ready m.key)
  decide (2 * total < 3 * available) && members.all fun m ↦
    let controlled := members.filter fun n ↦ controller n.key == controller m.key
    decide (3 * votingPower controlled < total)

/-- The full store precedes any `forfeit` or `setMinStake` transaction in its block. -/
def check (rules : Rules) (originHeight : Nat) (observation : Option Observation) : Bool :=
  observation.any fun o ↦
    let store := o.snapshot.lastFullStoreHeight
    !o.pending && decide (originHeight < store) && o.lastRelease.all (fun h ↦ decide (h < store)) &&
      (candidateMembers rules (L2StakingProtocol.snapshotWords o.snapshot).seats).any
        (fun members ↦ powerChecks members o.ready o.controller)

def mayLowerThreshold (rules : Rules) (originHeight : Nat)
    (scheduling execution : Option Observation) : Bool :=
  check rules originHeight scheduling && check rules originHeight execution

end Etna.Design.Handover
