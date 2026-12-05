import EtnaModel.PerBlockCommittee
import EtnaModel.L2Staking
import EtnaModel.ValidatorState

/-! Decoded generation authority, backlog bound and validator state for Etna with
L2 staking. Canonical L1 state and ordinary Inbox/EL execution are inputs. -/
namespace Etna.Design.L2StakingProtocol

open PerBlockCommittee (Anchor GenerationOrigin GenerationTiming Rules)

def maxUnsettled : Nat := 262144
def targetUnsettled : Nat := 151200

def validUnsettled (unsettled : Nat) : Bool :=
  decide (1 ≤ unsettled ∧ unsettled ≤ maxUnsettled)

def withinUnsettled (unsettled checkpoint height : Nat) : Bool :=
  validUnsettled unsettled && decide (height ≤ checkpoint + unsettled)

/-- Authorized decoded fallback settings. The key list supplies an opening of the anchor hash. -/
structure FallbackSettings where
  keys : List Hash
  keysHash : Hash
  minTotalStake : Nat
  deriving DecidableEq, Repr

def FallbackSettings.anchor (settings : FallbackSettings) : Anchor :=
  { minTotalStake := settings.minTotalStake, fallbackKeysHash := settings.keysHash }

def setFallbackKeys (rules : Rules) (owner caller : Nat) (settings : FallbackSettings)
    (keys : List Hash) : Option FallbackSettings :=
  let keysHash := rules.hashFallbackKeys keys
  if caller = owner ∧ keysHash < limit256 ∧ PerBlockCommittee.validFallbackKeys rules keys then
    some { settings with keys, keysHash }
  else none

def setMinTotalStake (owner caller : Nat) (settings : FallbackSettings) (value : Nat) :
    Option FallbackSettings :=
  if caller = owner ∧ value < limit256 then some { settings with minTotalStake := value }
  else none

/-- The authority and settlement slice of the Inbox. `checkpoint` and `checkpointHash` are
lastCheckpoint (slots 270/271), the height c and EL hash that the start write sets to S and the
start's hash and each landing (`Land.land`) advances. -/
structure Inbox where
  owner : Nat
  settings : FallbackSettings
  timing : GenerationTiming
  generation : Option Nat := none
  checkpoint : Nat := 0
  recoveryNonce : Nat := 0
  origins : List (Nat × GenerationOrigin) := []
  checkpointHash : Hash := 0
  /-- Slot 285 landing records, newest first. No record is voided: only a verifier-failure
  rollback (RECOV-8-27), an upgrade outside the model, voids one. -/
  landings : List Checkpoint := []
  /-- Slot 281: the forced inclusion queue head and tail. -/
  fiHead : Nat := 0
  fiTail : Nat := 0
  /-- The SignalService checkpoints that landings saved, newest first. -/
  signals : List Signal := []
  deriving DecidableEq, Repr

def Inbox.originAt (inbox : Inbox) (generation : Nat) : Option GenerationOrigin :=
  (inbox.origins.find? (fun entry => entry.1 == generation)).map Prod.snd

/-- `generationStartHeight()`: the current generation's origin height, read from slot 290. -/
def Inbox.generationStartHeight (inbox : Inbox) : Option Nat := do
  let generation ← inbox.generation
  (inbox.originAt generation).map (·.height)

/-- The slot 285 record at a height; `none` is a missing record. -/
def Inbox.landingAt (inbox : Inbox) (height : Nat) : Option Checkpoint :=
  inbox.landings.find? (·.height == height)

/-- The SignalService checkpoint the Inbox saved at a height; `none` if it saved none. -/
def Inbox.signalAt (inbox : Inbox) (height : Nat) : Option Signal :=
  inbox.signals.find? (·.height == height)

/-- The schedule calls use slot 282 until the start is written. Thereafter they use the
current generation's fixed origin. -/
def Inbox.scheduleMaxAnchorAge (inbox : Inbox) : Option Nat :=
  match inbox.generation with
  | none => some inbox.timing.maxAnchorAge
  | some generation => (inbox.originAt generation).map (·.timing.maxAnchorAge)

def recordOrigin (inbox : Inbox) (generation height l1Block timestamp : Nat) : Option Inbox :=
  if (inbox.originAt generation).isNone && inbox.timing.fitsStorage &&
      decide (height < limit48 ∧ l1Block < limit48 ∧ timestamp < limit48) then
    let origin : GenerationOrigin :=
      { height, l1Block, timestamp, fallbackKeysHash := inbox.settings.keysHash,
        timing := inbox.timing }
    some { inbox with generation := some generation, origins := (generation, origin) :: inbox.origins }
  else none

/-- Called after the decoded start write's authorization and start-data checks. It writes
generation 0's origin, lastCheckpoint = (S, the start's hash) and S's slot 285 record: parent S,
generation 0, FI head 0, the start's hash and Comet hash 0 (START-10-5b, STOR-B-9). The start
is written exactly when its hash is nonzero. -/
def start (inbox : Inbox) (height l1Block timestamp hash : Nat) : Option Inbox :=
  if inbox.generation.isNone && hash != 0 then
    (recordOrigin inbox 0 height l1Block timestamp).map fun next ↦
      { next with checkpoint := height, checkpointHash := hash,
                  landings := ⟨height, hash, 0, 0, 0, height⟩ :: next.landings }
  else none

/-- `invalidateRecoveryNonce(expectedRecoveryNonce)` (RECOV-8.3-9). -/
def invalidateRecoveryNonce (inbox : Inbox) (caller expected : Nat) : Option Inbox :=
  if caller = inbox.owner ∧ expected = inbox.recoveryNonce ∧ inbox.recoveryNonce + 1 < limit256 then
    some { inbox with recoveryNonce := inbox.recoveryNonce + 1 }
  else none

/-- The queue-tail part of `saveForcedInclusion`, which reverts until the start is written
(START-10-5b). Entries and fees are outside this slice (`Forced.enqueue`). -/
def saveForcedInclusion (inbox : Inbox) : Option Inbox :=
  if inbox.generation.isSome && decide (inbox.fiTail + 1 < limit48) then
    some { inbox with fiTail := inbox.fiTail + 1 }
  else none

structure RecoveryAuthorization where
  generation : Nat
  checkpoint : Nat
  nonce : Nat
  validUntil : Nat
  deriving DecidableEq, Repr

/-- The origin and nonce transition for a plain recovery, which starts the next generation
at the Inbox's current checkpoint c. Branches that edit the FI queue or replace a verifier
are outside this projection. -/
def recover (inbox : Inbox) (caller l1Block timestamp : Nat)
    (authorization : RecoveryAuthorization) : Option Inbox := do
  let generation ← inbox.generation
  if caller = inbox.owner ∧ authorization.generation = generation ∧
      authorization.checkpoint = inbox.checkpoint ∧ authorization.nonce = inbox.recoveryNonce ∧
      timestamp ≤ authorization.validUntil ∧ generation + 1 < limit48 ∧
      inbox.recoveryNonce + 1 < limit256 then
    let next ← recordOrigin inbox (generation + 1) inbox.checkpoint l1Block timestamp
    return { next with recoveryNonce := inbox.recoveryNonce + 1 }
  else none

def recoverWithFallback (inbox : Inbox) (caller l1Block timestamp : Nat)
    (authorization : RecoveryAuthorization) : Option Inbox := do
  let settings ← setMinTotalStake inbox.owner caller inbox.settings (limit256 - 1)
  recover { inbox with settings } caller l1Block timestamp authorization

/-- The block number of the L1 anchor after witness authentication. The first block witnesses
its own anchor; later blocks may keep the one authenticated for their parent. -/
def anchorFitsOrigin (origin : GenerationOrigin) (height anchorNumber : Nat)
    (carriesWitness : Bool) : Bool :=
  decide (origin.height < height ∧ origin.l1Block ≤ anchorNumber) &&
    (height != origin.height + 1 || carriesWitness)

def anchorFresh (origin : GenerationOrigin) (blockTime anchorTime : Nat) : Bool :=
  decide (anchorTime ≤ blockTime ∧ blockTime - anchorTime ≤ origin.timing.maxAnchorAge)

def forcedInclusionDue (origin : GenerationOrigin) (anchorTime submittedAt : Nat) : Bool :=
  decide (submittedAt + origin.timing.forcedInclusionDelay ≤ anchorTime)

/-- Storage words written by the decoded staking implementation. The committee decoder also
accepts arbitrary authenticated words when checking externally supplied state. -/
def snapshotWords (snapshot : L2Staking.Snapshot) : PerBlockCommittee.Snapshot where
  heightWord := snapshot.height
  totalStake := snapshot.totalStake
  seats := snapshot.seats.map fun slot ↦
    match slot with
    | none => default
    | some member => PerBlockCommittee.packSnapshotSeat member.ckPrefix member.ckX member.power

def liveSeatWord (staking : L2Staking.State) (address : Nat) : Nat :=
  (L2Staking.seatForKey staking address).elim 0 (fun seat ↦ 1 + 256 * seat)

/-- The stock arithmetic operates on decoded key identities and validator addresses.
The adapter supplies a lossless 256-bit label for a compressed public key in this run. -/
structure ValidatorIdentity where
  keyId : Hash → Hash
  address : Hash → Nat

/-- The CometBFT validators for a 4.3 set, each with its power and a zero priority. -/
def ValidatorIdentity.validators (identity : ValidatorIdentity)
    (members : List PerBlockCommittee.Member) : List ValidatorState.Validator :=
  members.map fun m ↦ ⟨identity.keyId m.key, identity.address m.key, m.power, 0⟩

def genesisValidators (rules : Rules) (identity : ValidatorIdentity)
    (origin : GenerationOrigin) (originKeys : List Hash) : Option ValidatorState.CommitState := do
  let members ← PerBlockCommittee.fallback rules origin.fallbackKeysHash originKeys
  ValidatorState.genesis origin.height (identity.validators members)

/-- Outcomes supplied by the EL adapter for the block-start staking message call.
`reverted` includes exceptional halts such as out of gas. A no-code call can delete a
touched empty genesis account under EIP-161. A local `executionFault` yields no result. -/
inductive StakingCallOutcome where
  | applied
  | reverted
  | noCode
  | noCodeDeletedEmptyAccount
  | executionFault
  deriving DecidableEq

structure BlockStartInput where
  /-- The block's raw 29-byte `extraData` header field (ENC-A-10). -/
  extraData : List UInt8
  anchor : Anchor
  fallbackKeys : List Hash
  parentCommitFlags : List Nat
  stakingCall : StakingCallOutcome

structure BlockStartResult where
  staking : L2Staking.State
  target : List PerBlockCommittee.Member

/-- The stake state supplied here is the parent's post-state. The snapshot read by the
selection is the one left by this block's system call and frozen for normal transactions.
`chainGeneration` is the generation of the chain the node runs; the header's generation must
equal it, which stands for the exact chain_id match. -/
def blockStart (rules : Rules) (staking : L2Staking.State) (origin : GenerationOrigin)
    (validators : ValidatorState.CommitState) (chainGeneration : Nat) (input : BlockStartInput) :
    Option BlockStartResult := do
  let header ← PerBlockCommittee.decodeExtraData input.extraData
  if header.generation ≠ chainGeneration then none else do
    let height := validators.height + 1
    let bitmap ← PerBlockCommittee.missBitmap (height == origin.height + 1)
      (validators.last.members.map ValidatorState.Validator.address) input.parentCommitFlags
      (liveSeatWord staking)
    if bitmap != header.missBitmap then none else do
      let next ← match input.stakingCall with
        | .applied => some (L2Staking.onBlockStart staking height L2Staking.systemCaller
            header.generation header.missBitmap true)
        | .reverted | .noCode => some staking
        | .noCodeDeletedEmptyAccount => some (L2Staking.State.empty staking.config)
        | .executionFault => none
      let target ← PerBlockCommittee.decision rules height (snapshotWords next.snapshot)
        input.anchor input.fallbackKeys
      return ⟨next, target⟩

/-- Apply H's changes to the validator set for H+1. Stock CometBFT places the result
in NextValidators for H+2 and retains the old NextValidators for H+1. -/
def advanceValidators (identity : ValidatorIdentity) (validators : ValidatorState.CommitState)
    (target : List PerBlockCommittee.Member) : Option ValidatorState.CommitState :=
  ValidatorState.commit validators
    (ValidatorState.changesFor validators.next.members (identity.validators target))

end Etna.Design.L2StakingProtocol
