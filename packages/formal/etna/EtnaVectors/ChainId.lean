import EtnaModel.Encoding
import EtnaVectors.Json

/-! `chain_id.json`: a generation's CometBFT chain_id in two steps, because the model does not
compute keccak256. `domains` give ENC-A-6's exact preimage (`Encoding.chainDomainPreimage`),
which a consumer hashes to get chainDomain; `chainIds` give ENC-A-7's string for a chainDomain
digest (`Encoding.cometChainId`). -/
namespace Etna.Vectors.ChainId
open Etna.Design Encoding

/-- A sample EtnaInbox proxy address; no deployment uses it. -/
def sampleInbox : Nat := 0x00112233445566778899aabbccddeeff00112233

def domain (name : String) (l1ChainId l2ChainId inbox generation : Nat) : Except String JVal := do
  let preimage := chainDomainPreimage l1ChainId l2ChainId inbox generation
  ensure (l1ChainId < limit256 && l2ChainId < limit256 && inbox < 2^160 && generation < limit48 &&
      preimage.length == 160)
    ("chain_id " ++ name ++ ": a field is out of range or the preimage is not five words")
  pure (jObj [
    ("id", jStr name), ("rules", jStrs ["ENC-A-6", "ENC-A-9"]),
    ("l1ChainId", jUint 32 l1ChainId), ("l2ChainId", jUint 32 l2ChainId),
    ("inbox", jUint 20 inbox), ("generation", jNat generation),
    ("expect", jObj [("preimage", jHex preimage)])])

def chainIdOf (name : String) (chainDomain : Nat) : Except String JVal := do
  let chainId := cometChainId chainDomain
  ensure (chainDomain < limit256 && chainId.length == 48 && chainId.toList.all (·.toNat < 128))
    ("chain_id " ++ name ++ ": the chain_id is not 48 ASCII characters")
  pure (jObj [
    ("id", jStr name), ("rules", jStrs ["ENC-A-7", "ENC-A-8"]),
    ("chainDomain", jUint 32 chainDomain), ("expect", jObj [("chainId", jStr chainId)])])

/-- The 32 bytes 0x00, 0x01, ..., 0x1f as one word. -/
def sequentialBytes : Nat := ofDigitsBE 256 (List.range 32)

/-- Ten copies of 0xfbefbe, then 0xfbef: every six-bit digit but the last is 62, '-'. -/
def dashBytes : Nat := ofDigitsBE 256 ((List.replicate 10 [0xfb, 0xef, 0xbe]).flatten ++ [0xfb, 0xef])

def file : Except String String := do
  let domains ← [
    domain "generation-0" 1 167000 sampleInbox 0,
    domain "generation-1" 1 167000 sampleInbox 1,
    domain "generation-max" 1 167000 sampleInbox (2^48 - 1),
    domain "other-chain-ids" 560048 167013 sampleInbox 0,
    domain "all-zero" 0 0 0 0,
    domain "all-max" (2^256 - 1) (2^256 - 1) (2^160 - 1) (2^48 - 1)].mapM id
  let chainIds ← [
    chainIdOf "zero-digest" 0,
    chainIdOf "low-bit" 1,
    chainIdOf "high-bit" (2^255),
    chainIdOf "all-ones" (2^256 - 1),
    chainIdOf "sequential-bytes" sequentialBytes,
    chainIdOf "dash-digits" dashBytes].mapM id
  pure (jObj [
    ("schema", jStr "etna-current-chain-id-1"),
    ("model", jStr "Etna.Design.Encoding.chainDomainPreimage, cometChainId"),
    ("domains", jArr domains),
    ("chainIds", jArr chainIds)] 0 ++ "\n")

end Etna.Vectors.ChainId
