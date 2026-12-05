import EtnaModel.Common
import EtnaModel.PerBlockCommittee

/-! Forced inclusion (section 7): the rule each block applies to the queue head, runs of
blocks of one generation, admission and fee sweeping. Canonical EIP-2718 parsing and
signatures, the storage proof of the witness's entry under the block's anchor, the hash of the
raw bytes and the given-list EL build are adapters: a witness and a build result carry what
they decoded. -/
namespace Etna.Design.Forced

open PerBlockCommittee (GenerationOrigin)

structure Entry where
  txHash : Hash
  timestamp : Nat
  l1Block : Nat
  deriving DecidableEq, Repr

structure Witness where
  index : Nat
  stored : Entry
  storageAuthenticated : Bool
  rawHash : Hash
  rawBytes : Nat
  canonical : Bool
  firstHash : Option Hash
  firstCanonical : Bool
  firstBytes : Nat
  deriving DecidableEq, Repr

inductive Singleton | unavailable | completedRetained | completedEmpty | inconsistent
  deriving DecidableEq, Repr
inductive Result | accepted (cursor : Nat) | waiting | rejected
  deriving DecidableEq, Repr

/-- Due (FI-7.2-3): the anchor's timestamp is at least the entry's L1 timestamp plus the
`forcedInclusionDelay` in the origin record of the block's generation (RECOV-8.4-3), never the
Inbox's slot 282. Natural-number arithmetic does not overflow. -/
def due (origin : GenerationOrigin) (anchorTime submittedAt : Nat) : Bool :=
  decide (submittedAt + origin.timing.forcedInclusionDelay ≤ anchorTime)

/-- Transaction 0 of the execution block is the entry: canonical, at most 8,192 bytes and of
the stored hash (FI-7.2-5). The guest reads it from the block body. -/
def included (w : Witness) : Bool :=
  decide (w.firstHash = some w.stored.txHash) && w.firstCanonical && decide (w.firstBytes ≤ 8192)

/-- One block's forced-inclusion rule from cursor `cursor`, where `tail` is the queue tail and
`anchor` the timestamp of the block's anchor, under the origin record of the block's
generation. Canonical parsing and signatures, storage authentication and singleton context
matching are adapter boundaries. A transient failure is not a completed-empty result.
Eligibility ignores fees: a low-fee transaction simply builds an empty singleton block. -/
def step (origin : GenerationOrigin) (cursor tail anchor : Nat) (w : Option Witness)
    (execution : Singleton) : Result :=
  if cursor ≥ tail then
    if w.isNone then .accepted cursor else .rejected
  else match w with
  | none => .rejected
  | some w =>
    if w.index ≠ cursor ∨ !w.storageAuthenticated ∨ w.rawBytes > 8192 ∨
      (w.rawBytes ≠ 0 ∧ w.rawHash ≠ w.stored.txHash) then .rejected
    else if included w then .accepted (cursor+1)
    else if !due origin anchor w.stored.timestamp then .accepted cursor
    else if w.rawHash ≠ w.stored.txHash then .rejected
    else if w.canonical = false then .accepted (cursor+1)
    else match execution with
      | .unavailable => .waiting
      | .completedRetained | .inconsistent => .rejected
      | .completedEmpty => .accepted (cursor+1)

/-- One block of a generation as the forced-inclusion rule reads it: its anchor's timestamp,
the queue tail under that anchor, its forced witness and the given-list build result. -/
structure Block where
  anchorTime : Nat
  tail : Nat
  witness : Option Witness
  execution : Singleton
  deriving DecidableEq, Repr

/-- The cursor after each block of a run of one generation from `cursor`, or none when a block
waits or is rejected. Every block is judged under the same origin record (RECOV-8.4-3). -/
def run (origin : GenerationOrigin) : Nat → List Block → Option (List Nat)
  | _, [] => some []
  | cursor, b :: blocks =>
    match step origin cursor b.tail b.anchorTime b.witness b.execution with
    | .accepted next => (run origin next blocks).map (next :: ·)
    | _ => none

/-- Decoded outputs of the Rust client's `forced::check` before the singleton EL call. -/
inductive ClientDecision | ordinary | includedEntry (index : Nat) | skippedIneligible (index : Nat)
  | needsSkip (index : Nat)
  deriving DecidableEq, Repr

/-- The driver's classification of the accepted block body and authenticated queue witness.
`firstCanonical` and `canonical` mean the client's `decode_eligible` succeeded. -/
def clientCheck (origin : GenerationOrigin) (cursor : Nat) (block : Block) : Option ClientDecision :=
  if cursor ≥ block.tail then
    if block.witness.isNone then some .ordinary else none
  else match block.witness with
    | none => none
    | some w =>
      if w.index ≠ cursor ∨ !w.storageAuthenticated ∨ w.rawBytes > 8192 ∨
          (w.rawBytes ≠ 0 ∧ w.rawHash ≠ w.stored.txHash) then none
      else if included w then some (.includedEntry w.index)
      else if !due origin block.anchorTime w.stored.timestamp then some .ordinary
      else if w.rawHash ≠ w.stored.txHash then none
      else if w.canonical then some (.needsSkip w.index)
      else some (.skippedIneligible w.index)

/-- A committed cursor from the client after `engine::forced::verify_forced`. A retained,
unavailable or mismatched singleton produces no committed cursor. Any returned empty result has
already matched the candidate's header and was built on its parent from the given list `[tx]`. -/
def clientCursor (origin : GenerationOrigin) (cursor : Nat) (block : Block) : Option Nat :=
  match clientCheck origin cursor block with
  | none => none
  | some .ordinary => some cursor
  | some (.includedEntry _) | some (.skippedIneligible _) => some (cursor + 1)
  | some (.needsSkip _) =>
    if block.execution = .completedEmpty then some (cursor + 1) else none

/-- Replay the committed results of the client's two-stage FI validation, in block order. -/
def clientRun (origin : GenerationOrigin) : Nat → List Block → Option (List Nat)
  | _, [] => some []
  | cursor, block :: rest => (clientCursor origin cursor block).bind fun after ↦
    (clientRun origin after rest).map (after :: ·)

/-- Cursor bounds checked by Raiko2's range projection, starting with the proof-origin cursor. -/
def CursorSteps : Nat → List Nat → Prop
  | _, [] => True
  | cursor, after :: rest => (after = cursor ∨ after = cursor + 1) ∧ CursorSteps after rest

/-- The successful FI checks of Raiko2's phase-one native/SGX acceptance. Queue tails are opened
from the same per-block authenticated anchors, and the projections bind original blob/body data.
This policy accepts a nonzero starting cursor when every anchor's tail has already reached it. -/
def PhaseOneChecks (cursor : Nat) (blocks : List Block) (cursors : List Nat) : Prop :=
  cursors.length = blocks.length ∧ CursorSteps cursor cursors ∧ cursors.getLastD cursor = cursor ∧
  ∀ block ∈ blocks, block.tail ≤ cursor ∧ block.witness = none

/-- The entry indexes a run consumed, in block order, given the cursors `run` returned: the
witness index of each block that moved the cursor. -/
def consumed : Nat → List Block → List Nat → List Nat
  | cursor, b :: blocks, next :: cursors =>
    (if next = cursor then [] else b.witness.toList.map Witness.index) ++
      consumed next blocks cursors
  | _, _, _ => []

/-- Admission formula is in gwei; actual accounting uses wei. -/
def admissionFee (base threshold pending : Nat) : Nat := base*(threshold+pending)/threshold*1000000000

/-- The only payable entry point: the fee stays in the Inbox, overpayment is refunded in
the same transaction (or the whole call reverts). The fee and doubling threshold are the
Inbox's own immutables (§11); the caller supplies only the transaction and its payment. -/
def enqueue (s : State) (rawBytes paid : Nat) (refundOK : Bool) : Option State :=
  let fee := admissionFee s.forcedFee s.forcedThreshold (s.tail-s.head)
  if s.entered = false ∧ s.forcedThreshold > 0 ∧ rawBytes ≤ 8192 ∧ s.head ≤ s.tail ∧
     s.tail+1 < limit48 ∧ fee ≤ paid ∧
     s.ethBalance+fee < limit256 ∧ (paid = fee ∨ refundOK = true) then
    some { s with
      tail := s.tail+1,feeAdmissions := s.feeAdmissions+fee,ethBalance := s.ethBalance+fee }
  else none

/-- `sweepProtocolFees()`: anyone may call; the whole ETH balance goes to the Inbox's
immutable, nonzero `protocolFeeRecipient`; a failed transfer reverts everything. There is no
caller, recipient, owner or amount argument, and queue/landing progress is not consulted. -/
def sweep (s : State) (transferOK : Bool) : Option State :=
  if s.entered = false ∧ s.protocolFeeRecipient ≠ 0 ∧ transferOK = true then
    some { s with ethBalance := 0,swept := s.swept+s.ethBalance }
  else none

/-- ETH forced in (selfdestruct/coinbase) is not FI revenue but is swept with the rest. -/
def extraETH (s : State) (amount : Nat) : State :=
  { s with ethBalance := s.ethBalance+amount,forcedETH := s.forcedETH+amount }

/-- Empty hash is an opaque fixed atom, not a reclaimable historical fee field. -/
def clear (emptyHash : Hash) (e : Entry) : Entry := { e with txHash := emptyHash }

end Etna.Design.Forced
