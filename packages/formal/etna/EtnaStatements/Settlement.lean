import EtnaModel.Settlement

namespace Etna.Design.Statements
open L2StakingProtocol Land Funds SignalService Settlement

/-- Settlement. While every landing the Inbox holds is certified, every checkpoint that it holds
above S, and every SignalService checkpoint that a landing saved and that it still holds, was signed
by the committee that 4.3 prescribes. A chain of certified landings of its generation g leads to it
from the record held at g's start height, which slot 258 gives. That record is the start write's at
S or itself one of these checkpoints, so the landings lead back to the start's hash, and a recovery
adds no root. That (S, the start's hash) is the right block is the start write's own authenticity
(START-10-5, LAND-6.1-8a). Its block carries a commit of more than two-thirds of the voting power of
the set that signs its height under g's chain_id, and each landed block since g's start is an
ancestor of a block with such a commit. The sets follow from g's fallback keys and the landed
blocks' own post-states alone, across landings, recoveries and rollbacks.

Premises, each about the landings of this history alone: every landing is certified
(`LandsCertified`) and its reference block is on this L1 chain, both in `History`; and, for the
signature, inside `Settled`, the hashes bind the sets that a chain of landings to the record reads
(`HashesBind`) and the execution proofs bind each terminal block's decision words
(`PostStatesOpen`). The signature holds for every such chain. The chain itself needs neither of the
last two. None is about honesty or stake.
The same committee may also have signed a conflicting block: nothing here excludes it.
`Accountability.conflicting_landings_implicate_third` says how much of one signing set then signed
for both. -/
def LandedCheckpointsSigned : Prop :=
  ∀ {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid} {adapters : Bridge.Adapters}
      {atStart : List Saved} {genesisHeight startHash : Nat} {l1 : L1State} {past : List L1State},
    History rules guest valid adapters atStart genesisHeight startHash none (l1 :: past) →
    (∀ record ∈ l1.inbox.landings, record = startRecord genesisHeight startHash ∨
      ∃ signal ∈ l1.inbox.signals, Settled rules guest valid l1.inbox record signal) ∧
    ∀ signal ∈ l1.inbox.signals, ∃ record ∈ l1.inbox.landings,
      Settled rules guest valid l1.inbox record signal

/-- Bridge payments. While every landing the Inbox holds is certified, a call that completes a
message pays for a signal proven against a checkpoint that the SignalService held at the start, or
against one that a landing saved, that the committee signed and that the SignalService still holds.
The claim does not say that a checkpoint held at the start is still there. A retry carries no
proof, yet a rollback leaves none that rests on a voided checkpoint (RECOV-8-27a). The message must
be `NEW` at the start write, so one that the Unzen Bridge left `RETRIABLE` is not covered. Neither
is a payment made after a bad landing and before the rollback: it cannot be recovered (RECOV-8-35).
The premises are those of `landed_checkpoints_signed`. -/
def BridgePaysForSignedCheckpoints : Prop :=
  ∀ {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid} {adapters : Bridge.Adapters}
      {atStart : List Saved} {genesisHeight startHash : Nat} {l1 : L1State} {past : List L1State}
      {call : Bridge.Call} {next : Bridge.Contracts} {message : Hash},
    History rules guest valid adapters atStart genesisHeight startHash none (l1 :: past) →
    (∀ first ∈ (l1 :: past).getLast?, first.bridge.status message = .new) →
    Bridge.step adapters (l1StateRoot atStart l1.inbox) l1.bridge call = some next →
    l1.bridge.status message ≠ .done →
    next.status message = .done →
    Proven adapters atStart l1.inbox
      (fun signal ↦ ∃ record ∈ l1.inbox.landings, Settled rules guest valid l1.inbox record signal)
      message

/-- The rollback is exact (RECOV-8-27, RECOV-8-28, RECOV-8-31, RECOV-8-32). `trusted` is the
state before the first bad landing. After any calls since, however many landings the failed
verifier accepted, the rollback restores its checkpoint, records and landing checkpoints and
nothing else: no trusted one is lost and no later one stays. The generation, slot 258 and the
settings keep their current values, and the recovery nonce moves on. It fails only when the nonce
no longer fits. -/
def RollbackRestoresTrusted : Prop :=
  ∀ {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid} {adapters : Bridge.Adapters}
      {atStart : List Saved} {genesisHeight startHash : Nat} {trusted l1 : L1State}
      {past : List L1State},
    History rules guest valid adapters atStart genesisHeight startHash (some trusted)
      (l1 :: past) →
    l1.inbox.recoveryNonce + 1 < limit256 →
    rollback l1.inbox trusted.inbox.checkpoint = some { l1.inbox with
      checkpoint := trusted.inbox.checkpoint, checkpointHash := trusted.inbox.checkpointHash,
      landings := trusted.inbox.landings, signals := trusted.inbox.signals,
      recoveryNonce := l1.inbox.recoveryNonce + 1 }

/-- The rollback consumes the nonce, so no recovery authorized for the nonce at the rollback, or for
an earlier one, can execute after it, whatever calls come between (RECOV-8-31). An authorization for
a later nonce is not covered. -/
def RollbackVoidsAuthorizations : Prop :=
  ∀ {rules : LandRules} {inbox next later : Inbox} {height caller l1Block timestamp : Nat}
      {authorization : RecoveryAuthorization},
    rollback inbox height = some next →
    Steps rules next later →
    authorization.nonce ≤ inbox.recoveryNonce →
    recover later caller l1Block timestamp authorization = none

end Etna.Design.Statements
