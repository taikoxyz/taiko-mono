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

/-- The authority slice of the Inbox. `checkpoint` is the height c of lastCheckpoint
(slot 270): the start write sets it to S and each landing, outside this slice, advances it. -/
structure Inbox where
  owner : Nat
  settings : FallbackSettings
  timing : GenerationTiming
  generation : Option Nat := none
  checkpoint : Nat := 0
  recoveryNonce : Nat := 0
  origins : List (Nat × GenerationOrigin) := []
  deriving DecidableEq, Repr

def Inbox.originAt (inbox : Inbox) (generation : Nat) : Option GenerationOrigin :=
  (inbox.origins.find? (fun entry => entry.1 == generation)).map Prod.snd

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

/-- Called after the decoded start write's authorization and start-data checks. -/
def start (inbox : Inbox) (height l1Block timestamp : Nat) : Option Inbox :=
  if inbox.generation.isNone then
    (recordOrigin inbox 0 height l1Block timestamp).map ({ · with checkpoint := height })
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

def genesisValidators (rules : Rules) (identity : ValidatorIdentity)
    (origin : GenerationOrigin) (originKeys : List Hash) : Option ValidatorState.CommitState := do
  let members ← PerBlockCommittee.fallback rules origin.fallbackKeysHash originKeys
  ValidatorState.genesis origin.height
    (members.map fun m ↦ ⟨identity.keyId m.key, identity.address m.key, m.power, 0⟩)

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
  let next := target.map fun m ↦
    ({ key := identity.keyId m.key, address := identity.address m.key, power := m.power,
       priority := 0 } : ValidatorState.Validator)
  ValidatorState.commit validators (ValidatorState.changesFor validators.next.members next)

def votingPower (members : List PerBlockCommittee.Member) (keys : List Hash) : Nat :=
  ((members.filter (fun member ↦ keys.contains member.key)).map PerBlockCommittee.Member.power).sum

def totalPower (members : List PerBlockCommittee.Member) : Nat :=
  (members.map PerBlockCommittee.Member.power).sum

end Etna.Design.L2StakingProtocol
