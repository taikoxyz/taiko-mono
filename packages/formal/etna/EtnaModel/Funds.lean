import EtnaModel.Land
import EtnaModel.Bridge

/-! Fund safety on L1 (section 1, Funds and Finality): the chains of certified landings that end
at the Inbox's slot 257 records and SignalService checkpoints, and a run of the Inbox together
with the L1 Bridge, whose SignalService holds the checkpoints saved up to the start write and those
the landings saved. -/
namespace Etna.Design.Funds
open Land L2StakingProtocol SignalService

/-- The slot 257 record the start write leaves at S: the start's hash, Comet hash 0,
generation 0 and parent S (START-10-5b, STOR-B-9). -/
def startRecord (genesisHeight startHash : Nat) : Checkpoint :=
  ⟨genesisHeight, startHash, 0, 0, genesisHeight⟩

/-- The slot 257 record a landing of `st` leaves with actual parent c (6.1 step 6): its terminal
height, EL hash, Comet hash and generation. -/
def landedRecord (st : Statement) (parent : Nat) : Checkpoint :=
  ⟨st.terminal.height, st.terminal.elHash, st.terminal.cometHash,
    st.generation, parent⟩

/-- The SignalService checkpoint a landing of `st` saves: its terminal height, EL hash and state
root. -/
def savedSignal (st : Statement) : Signal :=
  ⟨st.terminal.height, st.terminal.elHash, st.lastStateRoot⟩

/-- `CertifiedChain root record`: a chain of certified landings leads from `root` to `record`.
Each link is a `CertifiedLanding`, what `VerifierSound` concludes for one verified statement: a
segment the guest accepts from the link's proof-origin record, which the chain reaches first,
to its terminal block, with valid execution. -/
inductive CertifiedChain (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (root : Checkpoint) : Checkpoint → Prop
  | root : CertifiedChain rules guest valid root root
  | landed {st : Statement} {parent : Nat} {record : Checkpoint} :
      CertifiedChain rules guest valid root record →
      st.parent = ⟨record.height, record.elHash, record.cometHash⟩ →
      CertifiedLanding rules guest valid st →
      CertifiedChain rules guest valid root (landedRecord st parent)

/-- A SignalService checkpoint that a certified landing saved at the end of a chain from `root`:
its height, EL hash and state root are those of that landing's terminal block, at which its
valid execution ends. -/
def CertifiedCheckpoint (rules : LandRules) (guest : GuestRules) (valid : ExecutionValid)
    (root : Checkpoint) (signal : Signal) : Prop :=
  ∃ st record, CertifiedChain rules guest valid root record ∧
    st.parent = ⟨record.height, record.elHash, record.cometHash⟩ ∧
    CertifiedLanding rules guest valid st ∧ signal = savedSignal st

/-- The L1 SignalService's checkpoint store, newest first: the state root of each checkpoint a
landing saved, under its height, then `atStart`, the checkpoints it held once the start was written.
On a new network that is block 0's. On a switching network they are the Unzen Inbox's, which the
Inbox forwards only while the start is unwritten (START-10-5, START-10-5b). -/
def checkpointStore (atStart : List Saved) (inbox : Inbox) : List Saved :=
  inbox.signals.map (fun signal ↦ ⟨signal.height, signal.stateRoot⟩) ++ atStart

/-- The L1 Inbox and Bridge from a reachable Inbox state: the Inbox's modeled calls and the
Bridge's calls in any order. The Bridge reads `checkpointStore atStart`; the Inbox is its only
syncer (START-10-5). `config` is the SignalService's immutables and `beacon` the EIP-4788 roots it
can read. `calls` lists the Bridge's calls in order, each with the root resolution `stateRoot` gives
when it runs, and the Bridge's state is `Bridge.run` over them. -/
inductive Run (rules : LandRules) (config : L2Config) (beacon : Nat → Option Hash)
    (atStart : List Saved) (genesisHeight startHash : Nat) :
    Inbox → List ((Nat → Option Hash) × Bridge.Call) → Prop
  | start {inbox : Inbox} : Reachable rules genesisHeight startHash inbox →
      Run rules config beacon atStart genesisHeight startHash inbox []
  | inboxCall {inbox next : Inbox} {calls : List ((Nat → Option Hash) × Bridge.Call)} :
      Run rules config beacon atStart genesisHeight startHash inbox calls → Step rules inbox next →
      Run rules config beacon atStart genesisHeight startHash next calls
  | bridgeCall {inbox : Inbox} {calls : List ((Nat → Option Hash) × Bridge.Call)}
      (call : Bridge.Call) : Run rules config beacon atStart genesisHeight startHash inbox calls →
      Run rules config beacon atStart genesisHeight startHash inbox
        (calls ++ [(stateRoot config beacon (checkpointStore atStart inbox), call)])

end Etna.Design.Funds
