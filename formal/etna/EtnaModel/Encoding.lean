import EtnaModel.Common

/-! Byte encodings of appendix A: big-endian integers and ABI words (ENC-A-5), `bytes32` tags,
the chainDomain preimage and the CometBFT chain_id (ENC-A-6 to ENC-A-8). Keccak256 is not
modeled: a hash is an adapter applied to a preimage defined here. -/
namespace Etna.Design.Encoding

/-- The `width` low base-`base` digits of `n`, most significant first. -/
def digitsBE (base : Nat) : Nat → Nat → List Nat
  | 0, _ => []
  | width + 1, n => digitsBE base width (n / base) ++ [n % base]

/-- The value of big-endian base-`base` digits. -/
def ofDigitsBE (base : Nat) (digits : List Nat) : Nat :=
  digits.foldl (fun n digit ↦ n * base + digit) 0

/-- `uintN_be(n)` with N = 8 · width: the `width` low bytes of `n`, most significant first. -/
def bytesBE (width n : Nat) : List UInt8 := (digitsBE 256 width n).map UInt8.ofNat

/-- The unsigned big-endian value of a byte string. -/
def readBE (bytes : List UInt8) : Nat := ofDigitsBE 256 (bytes.map UInt8.toNat)

/-- One static ABI word: a uint, or an address, right-aligned in 32 bytes (ENC-A-5). -/
def word (n : Nat) : List UInt8 := bytesBE 32 n

/-- `bytes32("...")`: the tag's ASCII bytes, right-padded with zeros to one word (ENC-A-5). -/
def tagWord (tag : String) : List UInt8 :=
  ((tag.toList.map fun c : Char ↦ UInt8.ofNat c.toNat) ++ List.replicate 32 0).take 32

/-- ENC-A-6's preimage: `abi.encode(bytes32("ETNA_COMET_DOMAIN_V1"), uint256(l1ChainId),
uint256(l2ChainId), address(inbox), uint48(generation))`, five words. -/
def chainDomainPreimage (l1ChainId l2ChainId inbox generation : Nat) : List UInt8 :=
  tagWord "ETNA_COMET_DOMAIN_V1" ++ word l1ChainId ++ word l2ChainId ++ word inbox ++
    word generation

/-- The code point of base64url digit `digit` in the RFC 4648 section 5 alphabet
`A-Z a-z 0-9 - _`. -/
def base64UrlCode (digit : Nat) : Nat :=
  if digit < 26 then 65 + digit
  else if digit < 52 then 71 + digit
  else if digit < 62 then digit - 4
  else if digit = 62 then 45
  else 95

/-- ENC-A-7 and ENC-A-8: `"etna-" + base64url_no_padding(chainDomain)`. The 32-byte digest is a
256-bit stream; two zero pad bits complete it to 43 six-bit digits, so the digits are those of
the 258-bit value 4 · chainDomain, most significant first. -/
def cometChainId (chainDomain : Hash) : String :=
  String.ofList (['e', 't', 'n', 'a', '-'] ++
    (digitsBE 64 43 (4 * (chainDomain % limit256))).map fun digit ↦ Char.ofNat (base64UrlCode digit))

/-- Appendix A's chain_id of every generation of one deployment: `cometChainId` of `keccak` over
the generation's chainDomain preimage (ENC-A-6, ENC-A-7). It states what a chain_id adapter,
such as `Land.GuestRules.chainId`, computes. -/
def ChainIdsFrom (chainId : Nat → String) (keccak : List UInt8 → Hash)
    (l1ChainId l2ChainId inbox : Nat) : Prop :=
  ∀ generation, chainId generation =
    cometChainId (keccak (chainDomainPreimage l1ChainId l2ChainId inbox generation))

/-- `modulus` > 0 and `exponent` < 2^256: `base ^ exponent % modulus` by square and multiply. -/
def powMod (base exponent modulus : Nat) : Nat :=
  (List.range 256).reverse.foldl
    (fun acc bit ↦ if exponent.testBit bit then acc * acc * base % modulus else acc * acc % modulus)
    (1 % modulus)

end Etna.Design.Encoding
