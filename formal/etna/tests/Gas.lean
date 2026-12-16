import EtnaProofs.Gas

namespace Etna.GasRegression
open Etna.Design.Gas

private def fullFrame : SystemCall := ⟨30000000, 10000000, true⟩
private def newAccount : Tx := ⟨204600, 204600, 183600, 0, 0, 0⟩
private def transfer : Tx := ⟨21000, 21000, 0, 0, 0, 2⟩

-- CONS-3.1-16.e,g and CONS-3.2-13.q,r. Only the second transfer pays a tip.
example : block 45000000 3 fullFrame [newAccount, transfer] =
    some ⟨true, ⟨42000, 183600, 718800⟩, [204600, 225600]⟩ ∧
    (block 45000000 3 fullFrame [newAccount, transfer]).map (·.totals.gasUsed) = some 183600 ∧
    block 45000000 3 { fullFrame with state := 10000001 } [newAccount, transfer] =
      some ⟨false, ⟨42000, 183600, 718800⟩, [204600, 225600]⟩ := by decide

-- CONS-3.2-13.h,s,u. Neither outcome creates a receipt.
example : block 45000000 3 ⟨0, 0, false⟩ [] = some ⟨false, {}, []⟩ ∧
    block 45000000 3 ⟨39990000, 0, true⟩ [] = some ⟨true, {}, []⟩ ∧
    block 45000000 3 ⟨40000000, 0, true⟩ [] = some ⟨true, {}, []⟩ := by decide

-- CONS-3.1-16.h,i. Each admission check has exactly enough room, then one unit too little.
private def largeLimit : Tx := { transfer with limit := 20000000 }
example : includeTx 45000000 1 ⟨28222784, 25000000, 0⟩ largeLimit =
    some ⟨28243784, 25000000, 63000⟩ ∧
    includeTx 45000000 1 ⟨28222785, 25000000, 0⟩ largeLimit = none ∧
    includeTx 45000000 1 ⟨28222784, 25000001, 0⟩ largeLimit = none := by decide

-- CONS-3.1-16.j,k,m. Refund, binding execution floor, then binding receipt floor.
example : block 45000000 1 fullFrame [
      ⟨27300, 27300, 0, 15256, 5460, 0⟩,
      ⟨150000, 150000, 97920, 80536, 0, 0⟩,
      ⟨80536, 31589, 0, 80536, 0, 0⟩] =
    some ⟨true, ⟨188372, 97920, 252376⟩, [21840, 171840, 252376]⟩ := by decide

example : block 45000000 1 fullFrame [transfer, { transfer with state := 21001 }] = none ∧
    block 45000000 1 fullFrame [{ transfer with refund := 21001 }, transfer] = none ∧
    block 45000000 1 fullFrame [{ transfer with floor := 21001 }] = none ∧
    block 45000000 1 fullFrame [{ transfer with spent := 21001 }] = none := by decide

private def transfers (count : Nat) :=
  (block 45000000 2 fullFrame (List.replicate count newAccount)).map fun result ↦
    (result.totals.gasUsed, result.receipts.getLast?, result.totals.blockValue)

set_option maxRecDepth 20000

-- CONS-3.1-16.l,n. The receipt crosses the block limit before state admission fails.
example : transfers 220 = some (40392000, some 45012000, 90024000) := by decide
example : transfers 244 = some (44798400, some 49922400, 99844800) := by decide
example : transfers 245 = none := by decide

-- CONS-3.2-8.a,g,h and ENC-A-10a. Parent S and grandparent S - 1 are Unzen headers.
private def unzen : Parent := ⟨100, 104, 30000000, 15000000, 100000000⟩

example : nextBaseFee 167000 0 { unzen with height := 0 } = 25000000 ∧
    nextBaseFee 167000 100 unzen = 100000000 ∧
    nextBaseFee 167000 100 { unzen with gasUsed := 30000000 } = 112500000 ∧
    nextBaseFee 167000 96 unzen = 88750000 ∧
    nextBaseFee 167000 102 unzen = 106250000 ∧
    nextBaseFee 167000 102 { unzen with gasUsed := 7500000 } = 100000000 ∧
    nextBaseFee 167000 104 { unzen with height := 101, timestamp := 14504 } = 88750000 := by decide

private def low : Parent := { unzen with gasUsed := 0, baseFee := 10000000 }

example : nextBaseFee 167000 100 low = 10000000 ∧
    nextBaseFee 1 100 low = 8750000 ∧
    nextBaseFee 1 100 { low with baseFee := 5000000 } = 5000000 ∧
    nextBaseFee 167000 100 { low with gasUsed := 15000001 } = 10000001 ∧
    nextBaseFee 167000 100 { unzen with gasUsed := 30000000, baseFee := 950000000 } =
      1000000000 := by decide

-- CONS-3.1-16.l. The next fee uses 40,392,000 gas from the header, even though the
-- cumulative charge exceeds the block limit.
example : ((block 45000000 100000000 fullFrame (List.replicate 220 newAccount)).map fun result ↦
    nextBaseFee 167000 104 ⟨101, 108, 45000000, result.totals.gasUsed, 100000000⟩) =
    some 109940000 := by decide

end Etna.GasRegression
