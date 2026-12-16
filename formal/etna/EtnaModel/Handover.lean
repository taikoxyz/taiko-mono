import EtnaModel.L2StakingProtocol
import EtnaModel.PerBlockGuest

/-! DAO checks for minimum stake changes and handover (STAKE-4.1-40a, RECOV-8-20a, RECOV-8-21).
These checks govern the operator. They do not change the contract or committee selection. -/
namespace Etna.Design.Handover
open PerBlockCommittee
open PerBlockGuest (votingPower)

inductive Kind where
  | setMinStake
  | forfeit
  deriving DecidableEq

/-- Each message on each route needs finalized evidence of execution or permanent
invalidation. A timeout, failed delivery or replayable execution discarded by recovery
leaves the message outstanding (STAKE-4.1-40a). -/
inductive Status where
  | outstanding
  | landed (height : Nat) (releasedSeat : Bool)
  | impossible
  deriving DecidableEq

structure Authorization where
  kind : Kind
  routes : List Status
  dispatchRuledOut : Bool

/-- Even with no messages in flight the authorization may still permit a fresh dispatch. -/
def Authorization.resolved (a : Authorization) : Bool :=
  a.dispatchRuledOut && !a.routes.contains .outstanding

/-- Full stores precede transactions. Every forfeiture requires a later store, even
a forfeiture of a bond that no longer held a seat. -/
def Authorization.reflected (store : Nat) (a : Authorization) : Bool :=
  a.resolved && a.routes.all fun
    | .landed h released => (a.kind == .setMinStake && !released) || decide (h < store)
    | _ => true

/-- The adapter supplies staking state at one committed L2 block, the authorization history
across all delivery routes (including execution ID zero) and verified information for each key.
Ready means online, synced to this generation and able to sign through a guarded signer.
An unverifiable observation is represented by none at the call site. -/
structure Observation where
  state : L2Staking.State
  authorizations : List Authorization
  ready : Hash → Bool
  controller : Hash → Nat

def powerChecks (members : List Member) (ready : Hash → Bool) (controller : Hash → Nat) : Bool :=
  let total := votingPower members
  let available := votingPower (members.filter fun m ↦ ready m.key)
  decide (2 * total < 3 * available) && members.all fun m ↦
    let controlled := members.filter fun n ↦ controller n.key == controller m.key
    decide (3 * votingPower controlled < total)

def passes (rules : Rules) (o : Observation) (snapshot : L2Staking.Snapshot) : Bool :=
  (candidateMembers rules (L2StakingProtocol.snapshotWords snapshot).seats).any
    (fun members ↦ powerChecks members o.ready o.controller)

def check (rules : Rules) (originHeight : Nat) (observation : Option Observation) : Bool :=
  observation.any fun o ↦
    let stored := o.state.snapshot
    let live := L2Staking.buildSnapshot o.state stored.height
    decide (originHeight < stored.lastFullStoreHeight) &&
      o.authorizations.all (Authorization.reflected stored.lastFullStoreHeight) &&
      [stored, live].all (passes rules o)

inductive Phase where
  | idle
  | scheduled
  | lowered
  deriving DecidableEq

inductive Request where
  | forfeit
  | setMinStake (value : Nat) (o : Observation) (maximumInEffect fallbackSigning : Bool)

def afterMinimum (o : Observation) (value : Nat) : L2Staking.Snapshot :=
  L2Staking.buildSnapshot (L2Staking.applyMinimum o.state value).state o.state.snapshot.height

def Request.allowed (rules : Rules) : Request → Bool
  | .forfeit => true
  | .setMinStake value o maximum fallback =>
      (o.authorizations.all fun a ↦ a.kind != .setMinStake || a.resolved) &&
        (decide (value ≤ o.state.minStake) || (maximum && fallback) ||
          passes rules o (afterMinimum o value))

inductive Action where
  | schedule (observation : Option Observation)
  | execute (observation : Option Observation)
  | issue (request : Request)
  | candidateCommit
  | abandon (reductionRuledOut maximumInEffect fallbackSigning : Bool)

/-- At authorization, dispatch or retry, the observation lists earlier authorizations,
excluding the request itself. A rejected action leaves the phase unchanged. -/
def advance (rules : Rules) (originHeight : Nat) (phase : Phase) : Action → Option Phase
  | .schedule o =>
      if phase == .idle && check rules originHeight o then some .scheduled else none
  | .execute o =>
      if phase == .scheduled && check rules originHeight o then some .lowered else none
  | .issue request =>
      if phase == .idle && request.allowed rules then some .idle else none
  | .candidateCommit => if phase == .lowered then some .idle else none
  | .abandon clear maximum fallback =>
      if phase != .idle && clear && maximum && fallback then some .idle else none

def mayLowerThreshold (rules : Rules) (originHeight : Nat)
    (scheduling execution : Option Observation) : Bool :=
  let step := advance rules originHeight
  ((step .idle (.schedule scheduling)).bind fun phase ↦ step phase (.execute execution)).isSome

end Etna.Design.Handover
