import EtnaModel.ValidatorState

namespace Etna.ValidatorStateRegression
open Etna.Design.ValidatorState

def a : Validator := ⟨10,2,3⟩
def b : Validator := ⟨20,1,1⟩
def initial : CommitState := (genesis 40 [b,a]).getD default

-- The genesis set signs 41 and 42, ordered by power whatever the input order.
example : initial = ⟨40,[a,b],[a,b],[]⟩ := by decide +kernel

-- The updates returned at 41 sign from 43, and equal powers order by address.
def changed : CommitState := (commit initial [⟨30,3,1⟩,⟨10,2,0⟩]).getD default
example : changed = ⟨41,[a,b],[b,⟨30,3,1⟩],[a,b]⟩ := by decide +kernel
example : (commit changed []).map (fun s => s.current) = some changed.next := by decide +kernel

-- Stock refuses an unknown removal, two updates of one address, an empty result, a total above
-- the maximum and, at genesis, an empty set or a zero power.
example : update initial.next [⟨30,3,0⟩] = none := by decide +kernel
example : update initial.next [⟨10,2,0⟩,⟨10,2,5⟩] = none := by decide +kernel
example : update initial.next [⟨10,2,0⟩,⟨20,1,0⟩] = none := by decide +kernel
example : update [a] [⟨20,1,maxPower-2⟩] = none ∧
    update [a] [⟨20,1,maxPower-3⟩] = some [⟨20,1,maxPower-3⟩,a] := by decide +kernel
example : genesis 40 [] = none ∧ genesis 40 [a,⟨20,1,0⟩] = none := by decide +kernel

-- A key label or an address outside its width is no decoded update.
example : update initial.next [⟨2^256,3,1⟩] = none ∧ update initial.next [⟨30,2^160,1⟩] = none := by
  decide +kernel

end Etna.ValidatorStateRegression
