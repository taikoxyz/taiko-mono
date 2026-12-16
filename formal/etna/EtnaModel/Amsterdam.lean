import EtnaModel.Gas

/-! Decoded Amsterdam block reconstruction from S + 1 (CONS-3.1-11). The parent may be
the Unzen switch block, genesis or a checkpoint after recovery. -/
namespace Etna.Design.Amsterdam

structure Parent where
  height : Nat
  blockHash : Hash

/-- Header fields outside this model travel together as the remaining encoded fields. -/
structure Header where
  number : Nat
  slotNumber : Nat
  parentHash : Hash
  gasLimit : Nat
  baseFee : Nat
  gasUsed : Nat
  difficulty : Nat
  blockAccessListHash : Hash
  otherFields : List UInt8
  deriving DecidableEq

/-- ENC-A-12 has two items. Each transaction retains all its EIP-2718 bytes. -/
structure Block where
  header : Header
  transactions : List (List UInt8)
  deriving DecidableEq

/-- RLP list length, including the short or long length prefix. -/
def listBytes (n : Nat) : Nat :=
  if n < 56 then 1 + n else 2 + n.log2 / 8 + n

def transactionBytes (tx : List UInt8) : Nat :=
  match tx with
  | [b] => if b < 128 then 1 else 2
  | _ => listBytes tx.length

def blockBytes (headerBytes : Header → Nat) (b : Block) : Nat :=
  listBytes (headerBytes b.header + listBytes (b.transactions.map transactionBytes).sum)

/-- Actual accesses from EL execution. The adapter interprets the change data for each
account. An explicit treasury or queue access is recorded like any other. -/
structure Access where
  account : Hash
  data : List UInt8

structure Executed where
  transaction : List UInt8
  meter : Gas.Tx
  accesses : List Access

structure Replay where
  header : Header
  staking : Gas.SystemCall
  accessListRlp : List UInt8
  systemAccesses : List Access
  executed : List Executed

def Replay.block (r : Replay) : Block := ⟨r.header, r.executed.map Executed.transaction⟩

/-- All block-start accesses share index zero. No zero-share treasury credit or post-block
request processing contributes an access. -/
def Replay.trace (r : Replay) : List (List Access) :=
  r.systemAccesses :: r.executed.map Executed.accesses

structure AccessList where
  rlp : List UInt8
  items : Nat

structure AttributesV4 where
  slotNumber : Nat
  targetGasLimit : Nat

/-- The EL returns the replay of the requested transactions. The canonical EIP-7928
adapter encodes and counts the entire trace, coalescing repeated accesses across indices.
The header size includes its RLP prefix, slot and access-list hash. -/
structure Engine where
  headerBytes : Header → Nat
  getPayloadV6 : AttributesV4 → List (List UInt8) → Option Replay
  canonical : List (List Access) → AccessList
  keccak : List UInt8 → Hash
  newPayloadV5 : Block → List UInt8 → Bool

/-- Admission of an already decoded execution block. Rebuild and compare before import.
Gas.block checks every included transaction, even when the staking call fails. -/
def validate (e : Engine) (parent : Parent) (gasLimit : Nat) (signed : Block) :
    Option Gas.Result := do
  let h := signed.header
  let height := parent.height + 1
  if h.number = height ∧ h.slotNumber = height ∧ h.parentHash = parent.blockHash ∧
      h.gasLimit = gasLimit ∧ h.difficulty = 0 ∧ blockBytes e.headerBytes signed ≤ 124000 then
    let r ← e.getPayloadV6 ⟨height, gasLimit⟩ signed.transactions
    let access := e.canonical r.trace
    let result ← Gas.block gasLimit h.baseFee r.staking (r.executed.map Executed.meter)
    if r.block = signed ∧ result.totals.gasUsed = h.gasUsed ∧
        access.items ≤ gasLimit / 2000 ∧ r.accessListRlp = access.rlp ∧
        e.keccak access.rlp = h.blockAccessListHash ∧ e.newPayloadV5 r.block r.accessListRlp then
      some result
    else none
  else none

end Etna.Design.Amsterdam
