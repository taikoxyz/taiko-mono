import EtnaProofs.Encoding
import EtnaVectors.Json

namespace Etna.CutEncodingRegression
open Etna.Design.Encoding

/-! ENC-A-29 and ENC-A-30 with EL hash x + 100 and Comet hash x + 200 at height x.
Lean checks the bytes supplied to the hash adapter. -/

private def hexMatches (bytes : List UInt8) (expected : String) : Prop :=
  Etna.Vectors.jHex bytes 0 = "\"0x" ++ expected ++ "\""

private instance (bytes : List UInt8) (expected : String) : Decidable (hexMatches bytes expected) :=
  inferInstanceAs (Decidable (_ = _))

-- Solidity cut leaf 1.
example : hexMatches
    (cutLeafPreimage 1 0x0000000000000000000000000000000000000000000000000000000000000065
      0x00000000000000000000000000000000000000000000000000000000000000c9)
    ("0000000000000000000000000000000000000000000000000000000000000001" ++
      "0000000000000000000000000000000000000000000000000000000000000065" ++
      "00000000000000000000000000000000000000000000000000000000000000c9") := by decide +kernel

-- Solidity cut leaf 7.
example : hexMatches
    (cutLeafPreimage 7 0x000000000000000000000000000000000000000000000000000000000000006b
      0x00000000000000000000000000000000000000000000000000000000000000cf)
    ("0000000000000000000000000000000000000000000000000000000000000007" ++
      "000000000000000000000000000000000000000000000000000000000000006b" ++
      "00000000000000000000000000000000000000000000000000000000000000cf") := by decide +kernel

-- Solidity cut leaf 18.
example : hexMatches
    (cutLeafPreimage 18 0x0000000000000000000000000000000000000000000000000000000000000076
      0x00000000000000000000000000000000000000000000000000000000000000da)
    ("0000000000000000000000000000000000000000000000000000000000000012" ++
      "0000000000000000000000000000000000000000000000000000000000000076" ++
      "00000000000000000000000000000000000000000000000000000000000000da") := by decide +kernel

example (keccak : Keccak256) : hashCut keccak [] = (keccak []).val := rfl

example (keccak : Keccak256) (a b : Etna.Design.Hash) :
    hashCut keccak [a, b] = (keccak (word a ++ word b)).val := by
  simp [hashCut, packedCutLeaves]

example : hexMatches
    (packedCutLeaves [
      0xecd9e671d74485bd2f7faf1d6355761e260ae0c7ff8e2792f6c814bb06e65b76,
      0xc377da52abcb72e78068dc778df867a435af37caa9d078492c51f429bbde1272])
    ("ecd9e671d74485bd2f7faf1d6355761e260ae0c7ff8e2792f6c814bb06e65b76" ++
      "c377da52abcb72e78068dc778df867a435af37caa9d078492c51f429bbde1272") := by decide +kernel

/-- A 256-bit adapter that keeps the last word of its input, which is a chainDomain's generation. -/
private def lastWord : Keccak256 := fun bytes ↦
  ⟨readBE bytes % Etna.Design.limit256, Nat.mod_lt _ (Nat.two_pow_pos 256)⟩

-- `chainIds_separate_generations` applies to it: generations 0 and 1 get two chain_ids.
example : cometChainId (lastWord (chainDomainPreimage 1 167 9 0)) ≠
    cometChainId (lastWord (chainDomainPreimage 1 167 9 1)) := fun same ↦
  absurd (chainIds_separate_generations (keccak := lastWord)
    (chainId := fun generation ↦ cometChainId (lastWord (chainDomainPreimage 1 167 9 generation)))
    (fun _ ↦ rfl) (by decide) (by decide) (by decide)
    (fun equal ↦ absurd equal (by decide +kernel)) same) (by decide)

-- The premise is needed: the adapter collides on two Inbox addresses, and they share a chain_id.
example : ¬ KeccakBinds lastWord (chainDomainPreimage 1 167 9 0) (chainDomainPreimage 1 167 8 0) ∧
    cometChainId (lastWord (chainDomainPreimage 1 167 9 0)) =
      cometChainId (lastWord (chainDomainPreimage 1 167 8 0)) :=
  ⟨fun binds ↦ absurd (binds (by decide +kernel)) (by decide +kernel), by decide +kernel⟩

example : anchorItemFits 262144 = true ∧ anchorItemFits 262145 = false ∧
    anchorItemFits 300000 = false := by decide +kernel

end Etna.CutEncodingRegression
