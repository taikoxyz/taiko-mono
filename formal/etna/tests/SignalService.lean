import EtnaModel.CurrentBridge
import EtnaModel.SignalService

namespace Etna.Design.SignalService.Tests

open Current.Bridge (L2Config Saved stateRoot)

private def l1 : L2Config := ⟨11, false⟩
private def l2 : L2Config := ⟨11, true⟩
private def checkpoint : Saved := ⟨40, 50, 11, 0⟩
private def beacon (id : Nat) : Option Hash := if id = 40 ∨ id = 41 then some 51 else none
private def verifyMerkle (root slot proof : Hash) : Bool := slot == 7 && proof == root
private def check (config : L2Config) (store : List Saved) (proof : Option HopProof) :
    Except ProofError Unit :=
  verifySignalReceived (stateRoot config beacon store) verifyMerkle 7 proof

example : check l1 [checkpoint] (some ⟨40, 50, 50⟩) = .ok () := rfl
example : check l2 [checkpoint] (some ⟨40, 51, 51⟩) = .error .invalidProof := rfl
example : check l2 [checkpoint] (some ⟨41, 51, 51⟩) = .ok () := rfl
example : check l1 [checkpoint] (some ⟨41, 51, 51⟩) = .error .checkpointNotFound := rfl
example : check l2 [] (some ⟨42, 51, 51⟩) = .error .checkpointNotFound := rfl
example : check l1 [checkpoint] (some ⟨40, 50, 51⟩) = .error .invalidProof := rfl
example : check l1 [checkpoint] none = .error .emptyProof ∧
    check l2 [checkpoint] none = .error .emptyProof := ⟨rfl, rfl⟩
example : proveSignalReceived (stateRoot l2 beacon []) verifyMerkle 7 (some ⟨41, 51, 51⟩) =
    .ok 0 := rfl

end Etna.Design.SignalService.Tests
