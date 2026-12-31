import EtnaProofs.Encoding

namespace Etna.CutEncodingRegression
open Etna.Design.Encoding

/-! ENC-A-29 and ENC-A-30 with EL hash x + 100 and Comet hash x + 200 at height x.
Lean checks the bytes supplied to the hash adapter. -/

/-- `bytes` are the big-endian bytes of `value`, `length` of them. -/
private def reads (bytes : List UInt8) (length value : Nat) : Bool :=
  bytes.length == length && readBE bytes == value

-- Solidity cut leaves 1, 7 and 18.
example : reads (cutLeafPreimage 1 0x65 0xc9) 96 (1 <<< 512 + 0x65 <<< 256 + 0xc9) := by
  decide +kernel
example : reads (cutLeafPreimage 7 0x6b 0xcf) 96 (7 <<< 512 + 0x6b <<< 256 + 0xcf) := by
  decide +kernel
example : reads (cutLeafPreimage 18 0x76 0xda) 96 (18 <<< 512 + 0x76 <<< 256 + 0xda) := by
  decide +kernel

example (keccak : Keccak256) : hashCut keccak [] = (keccak []).val := rfl

example (keccak : Keccak256) (a b : Etna.Design.Hash) :
    hashCut keccak [a, b] = (keccak (word a ++ word b)).val := by
  simp [hashCut, packedCutLeaves]

example :
    let a := 0xecd9e671d74485bd2f7faf1d6355761e260ae0c7ff8e2792f6c814bb06e65b76
    let b := 0xc377da52abcb72e78068dc778df867a435af37caa9d078492c51f429bbde1272
    reads (packedCutLeaves [a, b]) 64 (a <<< 256 + b) := by decide +kernel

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
