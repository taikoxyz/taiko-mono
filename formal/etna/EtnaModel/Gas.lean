import EtnaModel.Common

/-! Decoded Etna gas accounting (CONS-3.1-16, CONS-3.2-13). The EL supplies metering
for every included transaction, including reverts and exceptional halts. -/
namespace Etna.Design.Gas

/-- The EL computes state gas after refills, the capped refund and the effective tip per gas.
`spent` is the total before refunds and the calldata floor. -/
structure Tx where
  limit : Nat
  spent : Nat
  state : Nat
  floor : Nat
  refund : Nat
  tip : Nat
  deriving DecidableEq, Repr

def Tx.execution (tx : Tx) : Nat := max (tx.spent - tx.state) tx.floor

def Tx.charged (tx : Tx) : Nat := max (tx.spent - tx.refund) tx.floor

structure Totals where
  execution : Nat := 0
  state : Nat := 0
  blockValue : Nat := 0
  deriving DecidableEq, Repr

def Totals.gasUsed (t : Totals) : Nat := max t.execution t.state

def includeTx (gasLimit baseFee : Nat) (t : Totals) (tx : Tx) : Option Totals :=
  if t.execution + min tx.limit (2^24) ≤ gasLimit ∧ t.state + tx.limit ≤ gasLimit ∧
      tx.state ≤ tx.spent ∧ tx.refund ≤ tx.spent ∧ tx.spent ≤ tx.limit ∧
      tx.floor ≤ tx.limit ∧ t.execution + tx.execution ≤ gasLimit then
    some ⟨t.execution + tx.execution, t.state + tx.state,
      t.blockValue + tx.charged * (baseFee + tx.tip)⟩
  else none

/-- Gas needed by the block-start frame, with no initial state reservoir.
`returned` excludes reverts and exceptional halts. -/
structure SystemCall where
  execution : Nat
  state : Nat
  returned : Bool
  deriving DecidableEq, Repr

def SystemCall.succeeded (call : SystemCall) : Bool :=
  call.returned && decide (call.execution + call.state ≤ 40000000)

structure Result where
  systemSucceeded : Bool
  totals : Totals
  receipts : List Nat
  deriving DecidableEq, Repr

/-- A failed system call affects only the outcome passed to staking. A transaction that
fails admission invalidates the block, even after a valid sequence of transactions. -/
def block (gasLimit baseFee : Nat) (call : SystemCall) (txs : List Tx) : Option Result := do
  let totals ← txs.foldlM (includeTx gasLimit baseFee) {}
  let receipts := ((txs.map Tx.charged).scanl (· + ·) 0).tail
  pure ⟨call.succeeded, totals, receipts⟩

/-- Header fields from the actual parent, including an Unzen parent on a switching chain. -/
structure Parent where
  height : Nat
  timestamp : Nat
  gasLimit : Nat
  gasUsed : Nat
  baseFee : Nat
  deriving DecidableEq, Repr

/-- CONS-3.2-8 and ENC-A-10a. All fees are in wei. -/
def nextBaseFee (chainId grandparentTime : Nat) (p : Parent) : Nat :=
  if p.height = 0 then 25000000
  else
    let target := p.gasLimit / 2
    let adjusted := min (target * (p.timestamp - grandparentTime) / 4) (p.gasLimit * 95 / 100)
    let delta := p.baseFee * (max p.gasUsed adjusted - min p.gasUsed adjusted) / target / 8
    let raw := if p.gasUsed > adjusted then p.baseFee + max delta 1 else p.baseFee - delta
    min (max raw (if chainId = 167000 then 10000000 else 5000000)) 1000000000

end Etna.Design.Gas
