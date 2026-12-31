import EtnaModel.L2Staking

namespace Etna.Design.Statements
open L2Staking

/-- The live seat lookups of a reachable ledger agree. Seat `seat` holds bond `id` exactly when
bond `id` holds seat `seat`, every held seat is below `n_max`, and no bond holds two seats
(STAKE-4.1-13b, STAKE-4.1-14d). -/
def ReachableSeatBijection : Prop :=
  ∀ {adapters : Adapters} {s : State},
    Reachable adapters s →
    (∀ seat id, bondInSeat s seat = some id ↔ seatOfBond s id = some seat) ∧
    (∀ id seat, seatOfBond s id = some seat → seat < s.config.nMax) ∧
    ∀ first second id, bondInSeat s first = some id → bondInSeat s second = some id →
      first = second

/-- A bond that holds a seat in a reachable ledger is issued, unwithdrawn and has no exit, and it
holds at least `minStake` (STAKE-4.1-13b, STAKE-4.1-14c). -/
def ReachableSeatedEligible : Prop :=
  ∀ {adapters : Adapters} {s : State} {id seat : Nat} {bond : Bond},
    Reachable adapters s →
    seatOfBond s id = some seat →
    bondAt s id = some bond →
    bond.withdrawn = false ∧ bond.exitHeight = noExit ∧ s.minStake ≤ bond.effStake

/-- After a successful block start on a reachable ledger, no occupied seat's miss count reaches
`missReleaseLimit`: a seat whose count reaches it is released in the call (STAKE-4.2-6a). -/
def BlockStartReleasesMissed : Prop :=
  ∀ {adapters : Adapters} {parent : State} {result : Result}
      {height caller generation missBitmap : Nat} {systemSucceeded : Bool} {seat : Nat}
      {occupant : LiveSeat},
    Reachable adapters parent →
    blockStartTransition parent height caller generation missBitmap systemSucceeded =
      some result →
    liveSeat result.state seat = some occupant →
    occupant.misses < result.state.config.missReleaseLimit

/-- Every member of a reachable ledger's snapshot has power at least 1 under a validated
deployment, since it held at least `minStake ≥ vp_unit` when the snapshot was taken
(STAKE-4.1-14e, STAKE-4.2-7). Its power fits the 64-bit field, because the block start that
would write a wider one fails (STOR-B-24, STOR-B-25). -/
def ReachableSnapshotPower : Prop :=
  ∀ {adapters : Adapters} {s : State} {unsettled evidenceWindow : Nat} {seat : Nat}
      {member : SeatMember},
    Reachable adapters s →
    s.config.valid unsettled evidenceWindow = true →
    (seat, member) ∈ s.snapshot.members →
    0 < member.power ∧ member.power < powerLimit

/-- A forfeited bond never holds a seat again (FORF-4.4-11, FORF-4.4-21). Take a run of calls
from the empty ledger, each at a height below 2^48 − 1. Every forfeited bond then has an exit
set, and a bond with an exit holds no seat (STAKE-4.1-13b). At height 2^48 − 1 a forfeiture sets
no exit on a bond that has none, and a top-up in that block can seat that bond again. -/
def ForfeitedNeverSeated : Prop :=
  ∀ {adapters : Adapters} {config : Config} {calls : List (Nat × Call)} {id : Nat} {bond : Bond},
    (∀ call ∈ calls, call.1 < noExit) →
    bondAt (runCalls adapters (State.empty config) calls) id = some bond →
    bond.forfeited = true →
    bond.exitHeight < noExit ∧
      seatOfBond (runCalls adapters (State.empty config) calls) id = none

/-- Every token the staking contract takes in is paid out or held as some bond's principal. Over
any run of calls from the empty ledger of a validated deployment, the transfers in equal the
transfers out plus the principal of all bonds, and a withdrawn bond holds none (STAKE-4.1-16,
STAKE-4.1-27, STAKE-4.1-28, STAKE-4.1-34, STAKE-4.2-6, FORF-4.4-9). The contract holds at least
the principal of its unwithdrawn bonds, as far as its own transfers go: tokens sent to it
outside these calls only add to its balance. -/
def RunConservesPrincipal : Prop :=
  ∀ {adapters : Adapters} {config : Config} {unsettled evidenceWindow : Nat},
    config.valid unsettled evidenceWindow = true →
    ∀ (calls : List (Nat × Call)),
    paidOut (runTransfers adapters (State.empty config) calls) +
        principal (runCalls adapters (State.empty config) calls) =
      paidIn (runTransfers adapters (State.empty config) calls) ∧
    ∀ id bond, bondAt (runCalls adapters (State.empty config) calls) id = some bond →
      bond.withdrawn = true → bond.effStake = 0

/-- Release events match the seat lookup for each previously seated bond, including the
case where the new minimum equals the bond's balance. -/
def SetMinStakeReleaseIff : Prop :=
  ∀ {adapters : Adapters} {s : State} {ctx : Context} {value id seat : Nat} {bond : Bond}
      {result : Result},
    Reachable adapters s →
    execute s adapters ctx (.setMinStake value) = some result →
    seatOfBond s id = some seat →
    bondAt s id = some bond →
    (.seatReleased id seat ∈ result.minStakeEvents ↔ bond.effStake < value) ∧
    seatOfBond result.state id = (if bond.effStake < value then none else some seat) ∧
    (value ≤ s.minStake → seatOfBond result.state id = some seat)

/-- Principal leaves a bond only for a stated cause. When one call on a reachable ledger lowers a
bond's stake, it is the block start that counts the bond's seat a further missed signature at a
multiple of `missLimit`, the owner's withdrawal after the delay, a double sign by the bond's key, or
the DAO's one forfeiture. So principal that is neither withdrawn nor forfeited falls only after a
counted miss or a double sign. `PrincipalLoss` gives the balance left and the call's transfers. A
withdrawal pays the whole principal to the recipient that the owner named. A slash pays the caller
the bounty, rounded down, and `slashSink` the rest. A forfeiture pays `slashSink` its penalty and
nothing else, and a block start pays `slashSink` the bond's penalty and pays no other address. -/
def PrincipalLossHasCause : Prop :=
  ∀ {adapters : Adapters} {s : State} {id : Nat} {old new : Bond},
    Reachable adapters s →
    ∀ (call : Nat × Call),
    bondAt s id = some old →
    bondAt (applyCall adapters s call) id = some new →
    new.effStake < old.effStake →
    PrincipalLoss adapters s id old call new.effStake (callResult adapters s call).transfers

end Etna.Design.Statements
