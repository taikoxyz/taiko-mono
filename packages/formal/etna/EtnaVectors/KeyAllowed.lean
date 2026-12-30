import EtnaModel.L2Staking
import EtnaVectors.Json

namespace Etna.Vectors.KeyAllowed
open Design Design.L2Staking

private def adapters : Adapters := ⟨fun _ _ _ ↦ true, fun _ _ _ ↦ none, fun _ ↦ true⟩

private def owner : Nat := 20

private def caseOf (name : String) (registrar caller key : Nat) (prior allowed : Bool) :
    Except String JVal := do
  let config : Config := ⟨1, 10^18, 10^18, 3, 9, 100, 302529, 100, 21, owner, 1000, registrar⟩
  let before := { State.empty config with allowedKeys := if prior then [key] else [] }
  let result := execute before adapters ⟨128, 228, caller, false⟩ (.setKeyAllowed key allowed)
  let event := result.bind Result.keyAllowedSet
  let after := (result.map Result.state).getD before
  let accepted := registrar != 0 && caller == registrar
  ensure (result.isSome == accepted &&
    event == (if accepted then some (key, allowed) else none) &&
    keyAllowed after key == (if accepted then allowed else prior))
    ("key_allowed " ++ name ++ ": unexpected update")
  let events := event.toList.map fun (address, flag) ↦
    let (topics, data) := Encoding.keyAllowedSetLog address flag
    jObj [("event", jStr "KeyAllowedSet"), ("topics", jRow (topics.map (jUint 32))),
      ("data", jHex data)]
  pure (jObj [
    ("id", jStr name), ("rules", jStrs ["STAKE-4.1-40b", "ENC-A-54", "ENC-A-55"]),
    ("registrar", jUint 20 registrar), ("caller", jUint 20 caller), ("ckAddr", jUint 20 key),
    ("prior", jBool prior), ("allowed", jBool allowed),
    ("calldata", jHex (Encoding.setKeyAllowedCalldata key allowed)),
    ("expect", jObj [("accepted", jBool result.isSome), ("keyAllowed", jBool (keyAllowed after key)),
      ("events", jArr events)])])

def file : Except String String := do
  let cases ← [
    caseOf "disabled" 0 0 1 true false,
    caseOf "disabled-owner" 0 owner 1 true false,
    caseOf "owner-not-registrar" 7 owner 1 false true,
    caseOf "allow" 7 7 (2^160 - 1) false true,
    caseOf "repeat" 7 7 1 true true,
    caseOf "remove" 7 7 1 true false
  ].mapM id
  pure (jObj [("schema", jStr "etna-current-key-allowed-1"), ("owner", jUint 20 owner),
    ("vectors", jArr cases)] 0 ++ "\n")

end Etna.Vectors.KeyAllowed
