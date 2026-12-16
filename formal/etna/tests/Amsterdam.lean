import EtnaModel.Amsterdam

namespace Etna.AmsterdamRegression
open Design Design.Amsterdam

-- Account-only trace fixture. A zero separates groups so moving an access across an
-- index changes the test commitment. Repeated accounts count once across the block.
private def accounts (ids : List Nat) : List Access := ids.map fun id ↦ ⟨id, []⟩

private def canonical (trace : List (List Access)) : AccessList :=
  let groups := trace.map fun accesses ↦ accesses.map Access.account
  ⟨groups.flatMap fun group ↦ 0 :: group.map UInt8.ofNat, groups.flatten.eraseDups.length⟩

private def digest (bytes : List UInt8) : Hash :=
  bytes.foldl (fun n b ↦ 257 * n + b.toNat + 1) 0

private def transfer (raw : List UInt8) : Executed :=
  ⟨raw, ⟨21000, 21000, 0, 0, 0, 1⟩, accounts [2, 3, 4]⟩

private def withCommitment (r : Replay) : Replay :=
  let bytes := (canonical r.trace).rlp
  { r with header.blockAccessListHash := digest bytes, accessListRlp := bytes }

private def replay : Replay :=
  let r : Replay := {
    header := ⟨1001, 1001, 7, 42000, 2, 42000, 0, 0, [9]⟩
    staking := ⟨40000000, 0, false⟩
    accessListRlp := []
    systemAccesses := accounts ((List.range 18).map (· + 5))
    executed := [transfer [0xc1, 1], transfer [2, 0xc0]] }
  withCommitment r

private def engine (r : Replay) (requested := replay.block.transactions) : Engine where
  headerBytes := fun _ ↦ 600
  getPayloadV6 := fun attrs txs ↦
    if attrs.slotNumber = 1001 ∧ attrs.targetGasLimit = 42000 ∧
        txs = requested then some r else none
  canonical := canonical
  keccak := digest
  newPayloadV5 := fun b bytes ↦ decide (b = r.block ∧ bytes = (canonical r.trace).rlp)

private def run (e : Engine) (b : Block := replay.block) :=
  validate e ⟨1000, 7⟩ 42000 b

-- CONS-3.1-11.p,q,v. A reverted staking call leaves the system accesses in the trace.
example :
    let extra := { replay with systemAccesses := ⟨23, []⟩ :: replay.systemAccesses }
    let over := withCommitment extra
    let shifted := { replay with
      systemAccesses := []
      executed := [{ transfer [0xc1, 1] with accesses := replay.systemAccesses ++ accounts [2, 3, 4] },
        transfer [2, 0xc0]] }
    (canonical replay.trace).items = 21 ∧ (canonical over.trace).items = 22 ∧
    run (engine replay) = some ⟨false, ⟨42000, 0, 126000⟩, [21000, 42000]⟩ ∧
    run (engine over) over.block = none ∧ run (engine shifted) = none := by decide +kernel

-- CONS-3.2-2.d–f. Absolute height applies at both the switch and a recovery checkpoint.
example :
    let relative := { replay with header.slotNumber := 1 }
    let zero := { replay with header.slotNumber := 0 }
    let badParent := { replay with header.parentHash := 8 }
    run (engine relative) relative.block = none ∧ run (engine zero) zero.block = none ∧
    run (engine badParent) badParent.block = none := by decide +kernel

-- CONS-3.4-10,11.
example :
    let wrongHash := { replay with header.blockAccessListHash := 1 }
    let wrongGas := { replay with header.gasUsed := 41999 }
    let invalid := { transfer [2, 0xc0] with meter.limit := 21001 }
    run (engine { replay with header.otherFields := [10] }) = none ∧
    run (engine { replay with executed := replay.executed.reverse }) = none ∧
    run (engine { replay with executed := [transfer [0xc1, 1]] }) = none ∧
    run (engine { replay with executed := [transfer [0xc1, 1], invalid] }) = none ∧
    run (engine wrongHash) wrongHash.block = none ∧ run (engine wrongGas) wrongGas.block = none ∧
    run { engine replay with newPayloadV5 := fun _ _ ↦ false } = none ∧
    run { engine { replay with accessListRlp := [] } with newPayloadV5 := fun _ _ ↦ true } =
      none := by decide +kernel

-- CONS-3.4-13, ENC-A-12. Two three-byte strings, a list prefix and four outer prefix
-- bytes leave 123989 bytes for the header. The access-list bytes travel only to the EL.
example :
    let fit := { engine replay with headerBytes := fun _ ↦ 123989 }
    transactionBytes [0x7f] = 1 ∧ transactionBytes [0x80] = 2 ∧
    listBytes 55 = 56 ∧ listBytes 56 = 58 ∧ listBytes 256 = 259 ∧
    blockBytes fit.headerBytes replay.block = 124000 ∧ (run fit).isSome = true ∧
    run { fit with headerBytes := fun _ ↦ 123990 } = none := by decide +kernel

-- CONS-3.1-11.x–aa. The fixture uses 30 for the treasury and 31, 32 for the queues.
private def fixture (txs : List Executed) : Replay :=
  withCommitment { replay with
    header.gasUsed := 21000 * txs.length
    systemAccesses := accounts [5, 6, 7]
    executed := txs }

private def admitted (r : Replay) :=
  (run (engine r r.block.transactions) r.block).isSome

example :
    let tx := transfer [2, 0xc0]
    let paid := fixture [tx]
    let read := fixture [{ tx with accesses := accounts [2, 3, 4, 30] }]
    let empty := fixture []
    let spurious := { paid with header := read.header, accessListRlp := read.accessListRlp }
    admitted paid = true ∧ admitted read = true ∧
    paid.accessListRlp = [0, 5, 6, 7, 0, 2, 3, 4] ∧
    read.accessListRlp = [0, 5, 6, 7, 0, 2, 3, 4, 30] ∧
    run { engine spurious paid.block.transactions with newPayloadV5 := fun _ _ ↦ true }
      spurious.block = none ∧
    admitted empty = true ∧ empty.accessListRlp = [0, 5, 6, 7] ∧
    admitted (fixture [{ tx with accesses := accounts [2, 3, 4, 31, 32] }]) = true := by
  decide +kernel

end Etna.AmsterdamRegression
