import EtnaModel.Funds

namespace Etna.Design.Statements
open Land L2StakingProtocol SignalService Funds

/-- Custody (H1'). In every reachable Inbox state, every retained slot 257 record ends a chain
of certified landings from the record the start write left at S with the start's hash, and so
does every SignalService checkpoint a landing saved, at that landing's terminal height, EL hash
and state root. A recovery generation's first landing starts at the record retained at c, which
the chain already reaches, so a recovery adds no root.

The premises are `VerifierSound` and the start write that `Reachable` begins with. None is about
consensus: no honest majority, signer count or stake, so the chain holds whatever the committee
or the fallback key set signs. That (S, the start's hash) is the block the chain continues is
the start write's own authenticity: on a new network the DAO's initialization writes the
genesis hash (START-10-5); on a switching network `setEtnaGenesis` takes the Unzen Inbox's last
finalized hash, which the Unzen proofs authenticate, at the height the multisig names
(LAND-6.1-8a). -/
def ReachableCheckpointsCertified : Prop :=
  ∀ {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid}
      {genesisHeight startHash : Nat} {inbox : Inbox},
    VerifierSound rules guest valid →
    Reachable rules genesisHeight startHash inbox →
    (∀ record ∈ inbox.landings,
      CertifiedChain rules guest valid (startRecord genesisHeight startHash) record) ∧
    (∀ signal ∈ inbox.signals,
      CertifiedCheckpoint rules guest valid (startRecord genesisHeight startHash) signal)

/-- Checkpoints only grow. From every reachable Inbox state, each modeled call keeps or raises c,
leaves the slot 257 record at every height at or below c as it was (none is overwritten,
removed or added there), and keeps every SignalService checkpoint a landing saved readable with
the same height, hash and state root. The modeled calls include no upgrade: the spec's single
exception, the settlement rollback a DAO upgrade executes after verifier failure (RECOV-8-27),
is `Settlement.rollback`. -/
def CheckpointsOnlyGrow : Prop :=
  ∀ {rules : LandRules} {genesisHeight startHash : Nat} {inbox next : Inbox},
    Reachable rules genesisHeight startHash inbox →
    Step rules inbox next →
    inbox.checkpoint ≤ next.checkpoint ∧
    (∀ height ≤ inbox.checkpoint, next.landingAt height = inbox.landingAt height) ∧
    (∀ height signal, inbox.signalAt height = some signal → next.signalAt height = some signal)

/-- Bridge funds. Run the Inbox and the L1 Bridge together, with `usesBeaconRoots` false as on L1
(START-10-5). Each message that was NEW when the run began and that the Bridge leaves RETRIABLE or
DONE was processed by a call whose Merkle proof checks against the state root of a checkpoint in the
SignalService. Either the store held that checkpoint at the start, or the Inbox still holds it and
it is certified as in `reachable_checkpoints_certified`: a certified landing at the end of a chain
from the start write's record saved it.

The checkpoints at the start are inputs, and nothing here shows that they are correct. Block 0's is
the DAO's genesis, and on a switching network the Unzen proofs authenticate the others.

The premises are `VerifierSound`, the start write the run begins with and the L1 flag; none is
about consensus, so this holds whatever the committee or the fallback key set signs. The
Bridge part is `Bridge.consumed_message_was_verified`. -/
def ConsumedMessageProvenAgainstSavedCheckpoint : Prop :=
  ∀ {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid} {config : L2Config}
      {beacon : Nat → Option Hash} {atStart : List Saved} {genesisHeight startHash : Nat}
      {inbox : Inbox} {calls : List ((Nat → Option Hash) × Bridge.Call)}
      {adapters : Bridge.Adapters} {s : Bridge.Contracts} {message : Hash},
    VerifierSound rules guest valid →
    config.usesBeaconRoots = false →
    Run rules config beacon atStart genesisHeight startHash inbox calls →
    s.status message = .new →
    (Bridge.run adapters s calls).status message = .retriable ∨
      (Bridge.run adapters s calls).status message = .done →
    ∃ before resolveRoot hop invoked after,
      calls = before ++ (resolveRoot, Bridge.Call.processMessage message (some hop) invoked) ::
        after ∧
      ((∃ root, ⟨hop.blockId, root⟩ ∈ atStart ∧
          adapters.verifyMerkle root (adapters.signalSlot message) hop.merkleProof = true) ∨
        ∃ signal, inbox.signalAt hop.blockId = some signal ∧
          adapters.verifyMerkle signal.stateRoot (adapters.signalSlot message)
            hop.merkleProof = true ∧
          CertifiedCheckpoint rules guest valid (startRecord genesisHeight startHash) signal)

end Etna.Design.Statements
