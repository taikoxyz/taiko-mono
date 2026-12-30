import EtnaModel.Land
import EtnaModel.Bridge

/-! What a landing leaves on L1 (6.1 step 6): the Inbox's slot 257 record and the SignalService
checkpoint, which the L1 Bridge reads with those saved up to the start write. -/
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

/-- The checkpoint a landing of `st` gives to the SignalService: its terminal height, EL hash and
state root. -/
def savedSignal (st : Statement) : Signal :=
  ⟨st.terminal.height, st.terminal.elHash, st.lastStateRoot⟩

/-- The L1 SignalService's checkpoint store, newest first: the state root of each checkpoint a
landing saved, under its height, then `atStart`, the checkpoints it held once the start was written.
On a new network that is block 0's. On a switching network they are the Unzen Inbox's, which the
Inbox forwards only while the start is unwritten (START-10-5, START-10-5b). -/
def checkpointStore (atStart : List Saved) (inbox : Inbox) : List Saved :=
  inbox.signals.map (fun signal ↦ ⟨signal.height, signal.stateRoot⟩) ++ atStart

end Etna.Design.Funds
