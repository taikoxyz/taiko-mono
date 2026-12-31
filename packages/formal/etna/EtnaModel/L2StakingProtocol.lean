import EtnaModel.PerBlockCommittee
import EtnaModel.L2Staking
import EtnaModel.ValidatorState

/-! Decoded generation authority, backlog bound and validator state for Etna with
L2 staking. Canonical L1 state and ordinary Inbox/EL execution are inputs. -/
namespace Etna.Design.L2StakingProtocol

open PerBlockCommittee (Anchor GenerationOrigin GenerationTiming Rules)

def maxUnsettled : Nat := 262144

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

/-- The four decoded fields of slot 260 (STOR-B-15a). -/
structure RulesSchedule where
  activeRules : Nat := 0
  nextRules : Nat := 0
  rulesTime : Nat := 0
  stopTime : Nat := 0
  deriving DecidableEq, Repr

/-- The ruleset of a block with this timestamp whose anchor holds `schedule` (START-10.1-3f). -/
def RulesSchedule.rulesetAt (schedule : RulesSchedule) (blockTime : Nat) : Nat :=
  if schedule.rulesTime ≤ blockTime then schedule.nextRules else schedule.activeRules

/-- A block whose anchor holds `schedule` is invalid when its parent has this timestamp
(START-10.1-14d). -/
def RulesSchedule.stopsAfter (schedule : RulesSchedule) (parentTime : Nat) : Bool :=
  decide (schedule.stopTime ≠ 0 ∧ schedule.stopTime ≤ parentTime)

/-- The authority and settlement slice of the Inbox. `checkpoint` and `checkpointHash` are
lastCheckpoint (slots 253/254), the height c and EL hash that the start write sets to S and the
start's hash and each landing (`Land.land`) advances. -/
structure Inbox where
  owner : Nat
  settings : FallbackSettings
  /-- The current implementation’s immutable, copied only when writing a new generation. -/
  timing : GenerationTiming
  schedule : RulesSchedule := {}
  generation : Option Nat := none
  checkpoint : Nat := 0
  recoveryNonce : Nat := 0
  origins : List (Nat × GenerationOrigin) := []
  checkpointHash : Hash := 0
  /-- Slot 257 landing records, newest first. No Inbox call voids a record: only the
  upgrade after verifier failure does, `Settlement.rollback` (RECOV-8-27). -/
  landings : List Checkpoint := []
  /-- The SignalService checkpoints that landings saved, newest first. -/
  signals : List Signal := []
  deriving DecidableEq, Repr

def Inbox.originAt (inbox : Inbox) (generation : Nat) : Option GenerationOrigin :=
  (inbox.origins.find? (fun entry => entry.1 == generation)).map Prod.snd

/-- The current generation’s start height, read from slot 258. -/
def Inbox.generationStartHeight (inbox : Inbox) : Option Nat := do
  let generation ← inbox.generation
  (inbox.originAt generation).map (·.height)

/-- The slot 257 record at a height; `none` is a missing record. -/
def Inbox.landingAt (inbox : Inbox) (height : Nat) : Option Checkpoint :=
  inbox.landings.find? (·.height == height)

/-- The SignalService checkpoint the Inbox saved at a height; `none` if it saved none. -/
def Inbox.signalAt (inbox : Inbox) (height : Nat) : Option Signal :=
  inbox.signals.find? (·.height == height)

/-- Schedule calls use the implementation’s maximum anchor age before the start write,
then the fixed value in the current generation record. -/
def Inbox.scheduleMaxAnchorAge (inbox : Inbox) : Option Nat :=
  match inbox.generation with
  | none => some inbox.timing.maxAnchorAge
  | some generation => (inbox.originAt generation).map (·.timing.maxAnchorAge)

/-- `scheduleRules(expectedGeneration, rules, time)` at L1 time `timestamp` (START-10.1-5a,
START-10.1-5c). -/
def scheduleRules (inbox : Inbox) (caller expected rules time timestamp : Nat) :
    Option RulesSchedule := do
  let schedule := inbox.schedule
  let maxAnchorAge ← inbox.scheduleMaxAnchorAge
  if caller = inbox.owner ∧ expected = inbox.generation.getD 0 ∧
      (schedule.rulesTime ≤ timestamp ∨ timestamp + maxAnchorAge < schedule.rulesTime) ∧
      (rules = schedule.nextRules ∨ rules = schedule.nextRules + 1) ∧ rules < limit48 ∧
      timestamp + maxAnchorAge ≤ time ∧ time < limit48 then
    some { schedule with
      activeRules := if schedule.rulesTime ≤ timestamp then schedule.nextRules
        else schedule.activeRules
      nextRules := rules
      rulesTime := time }
  else none

/-- `scheduleStop(expectedGeneration, time)` at L1 time `timestamp` (START-10.1-5b,
START-10.1-5c). -/
def scheduleStop (inbox : Inbox) (caller expected time timestamp : Nat) :
    Option RulesSchedule := do
  let schedule := inbox.schedule
  let maxAnchorAge ← inbox.scheduleMaxAnchorAge
  if caller = inbox.owner ∧ expected = inbox.generation.getD 0 ∧
      (schedule.stopTime = 0 ∨ timestamp + maxAnchorAge < schedule.stopTime) ∧
      (time = 0 ∨ timestamp + maxAnchorAge ≤ time) ∧ time < limit48 then
    some { schedule with stopTime := time }
  else none

/-- The Inbox after calls of one generation later than L1 time `first` and no later than `last`.
The schedule calls write slot 260. After the start write, the only other call that writes it or slot
258 is `recover`, which starts a new generation. -/
inductive CallsBetween (first last : Nat) (before : Inbox) : Inbox → Prop
  | refl : CallsBetween first last before before
  | rulesCall {inbox : Inbox} {schedule : RulesSchedule}
      {caller expected rules time timestamp : Nat} :
      CallsBetween first last before inbox → first < timestamp → timestamp ≤ last →
      scheduleRules inbox caller expected rules time timestamp = some schedule →
      CallsBetween first last before { inbox with schedule }
  | stopCall {inbox : Inbox} {schedule : RulesSchedule}
      {caller expected time timestamp : Nat} :
      CallsBetween first last before inbox → first < timestamp → timestamp ≤ last →
      scheduleStop inbox caller expected time timestamp = some schedule →
      CallsBetween first last before { inbox with schedule }
  | other {inbox next : Inbox} :
      CallsBetween first last before inbox → next.schedule = inbox.schedule →
      next.generation = inbox.generation → next.origins = inbox.origins →
      CallsBetween first last before next

def recordOrigin (inbox : Inbox) (generation height l1Block timestamp : Nat) : Option Inbox :=
  if (inbox.originAt generation).isNone && inbox.timing.fitsStorage &&
      decide (height < limit48 ∧ l1Block < limit256 ∧ timestamp < limit256) then
    let origin : GenerationOrigin :=
      { height, l1Block, timestamp, fallbackKeysHash := inbox.settings.keysHash,
        timing := inbox.timing }
    some { inbox with generation := some generation, origins := (generation, origin) :: inbox.origins }
  else none

/-- Called after the decoded start write's authorization and start-data checks. It writes
generation 0's origin, lastCheckpoint = (S, the start's hash) and S's slot 257 record: parent S,
generation 0, the start's hash and Comet hash 0 (START-10-5b, STOR-B-9). The start
write sets generation 0’s nonzero L1 block number (STOR-B-13). -/
def start (inbox : Inbox) (height l1Block timestamp hash : Nat) : Option Inbox :=
  if inbox.generation.isNone && hash != 0 && decide (0 < l1Block ∧ l1Block < limit48) then
    (recordOrigin inbox 0 height l1Block timestamp).map fun next ↦
      { next with checkpoint := height, checkpointHash := hash,
                  landings := ⟨height, hash, 0, 0, height⟩ :: next.landings }
  else none

/-- `invalidateRecoveryNonce(expectedRecoveryNonce)` (RECOV-8.3-9). -/
def invalidateRecoveryNonce (inbox : Inbox) (caller expected : Nat) : Option Inbox :=
  if caller = inbox.owner ∧ expected = inbox.recoveryNonce ∧ inbox.recoveryNonce + 1 < limit256 then
    some { inbox with recoveryNonce := inbox.recoveryNonce + 1 }
  else none

structure RecoveryAuthorization where
  checkpoint : Nat
  nonce : Nat
  validUntil : Nat
  rules : Nat
  deriving DecidableEq, Repr

/-- Recovery clears stopTime. Zero keeps the pending rules change. A nonzero value must
install the next ruleset immediately (RECOV-8-47a). -/
def recover (inbox : Inbox) (caller l1Block timestamp : Nat)
    (authorization : RecoveryAuthorization) : Option Inbox := do
  let generation ← inbox.generation
  if caller = inbox.owner ∧ authorization.checkpoint = inbox.checkpoint ∧
      authorization.nonce = inbox.recoveryNonce ∧ timestamp ≤ authorization.validUntil ∧
      generation + 1 < limit48 ∧ inbox.recoveryNonce + 1 < limit256 ∧
      (authorization.rules = 0 ∨
        authorization.rules = inbox.schedule.nextRules + 1 ∧ authorization.rules < limit48) then
    let next ← recordOrigin inbox (generation + 1) inbox.checkpoint l1Block timestamp
    let schedule := if authorization.rules = 0 then { inbox.schedule with stopTime := 0 }
      else { activeRules := authorization.rules, nextRules := authorization.rules : RulesSchedule }
    return { next with recoveryNonce := inbox.recoveryNonce + 1, schedule }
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

/-- Rule 7's bound on the age of a block's anchor (CONS-3.4-8). -/
def anchorFresh (origin : GenerationOrigin) (blockTime anchorTime : Nat) : Bool :=
  decide (anchorTime ≤ blockTime ∧ blockTime - anchorTime ≤ origin.timing.maxAnchorAge)

/-- Storage words written by the decoded staking implementation. The committee decoder also
accepts arbitrary authenticated words when checking externally supplied state. -/
def snapshotWords (snapshot : L2Staking.Snapshot) : PerBlockCommittee.Snapshot where
  heightWord := snapshot.height
  totalStake := snapshot.totalStake
  seats := snapshot.seats.map fun slot ↦
    match slot with
    | none => default
    | some member => PerBlockCommittee.packSnapshotSeat member.ckPrefix member.ckX member.power

/-- The members that 4.3 reads from a stored snapshot: the key and power of each occupied record, in
seat order. -/
def snapshotMembers (snapshot : L2Staking.Snapshot) : List PerBlockCommittee.Member :=
  snapshot.members.map fun (_, member) ↦
    ⟨PerBlockCommittee.compressedKey member.ckPrefix member.ckX, member.power⟩

/-- TAIKO's total supply in base units, which L2 must not exceed (section 4.3, PARAM-11-11a). -/
def taikoSupply : Nat := 10^27

/-- Registration premise (STAKE-4.1-6, STAKE-4.1-8, STAKE-4.1-10): the adapter accepts only a key
that 4.3 takes as a valid compressed key, with a ckX of 32 bytes, and whose ckAddr is the address of
that key. -/
def ValidRegistration (rules : Rules) (adapters : L2Staking.Adapters) (address : Hash → Nat) :
    Prop :=
  ∀ caller key pop, adapters.registerOK caller key pop = true →
    key.ckX < limit256 ∧
    PerBlockCommittee.validKey rules
      (PerBlockCommittee.compressedKey key.ckPrefix key.ckX) = true ∧
    key.ckAddr = address (PerBlockCommittee.compressedKey key.ckPrefix key.ckX)

def liveSeatWord (staking : L2Staking.State) (address : Nat) : Nat :=
  (L2Staking.seatForKey staking address).elim 0 (fun seat ↦ 1 + 256 * seat)

/-- The CometBFT validators for a 4.3 set: each member's compressed key, the key's address and the
power. The adapter supplies the address. -/
def cometValidators (address : Hash → Nat) (members : List PerBlockCommittee.Member) :
    List ValidatorState.Validator :=
  members.map fun m ↦ ⟨m.key, address m.key, m.power⟩

def genesisValidators (rules : Rules) (address : Hash → Nat)
    (origin : GenerationOrigin) (originKeys : List Hash) : Option ValidatorState.CommitState := do
  let members ← PerBlockCommittee.fallback rules origin.fallbackKeysHash originKeys
  ValidatorState.genesis origin.height (cometValidators address members)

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
      (validators.last.map ValidatorState.Validator.address) input.parentCommitFlags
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
def advanceValidators (address : Hash → Nat) (validators : ValidatorState.CommitState)
    (target : List PerBlockCommittee.Member) : Option ValidatorState.CommitState :=
  ValidatorState.commit validators
    (ValidatorState.changesFor validators.next (cometValidators address target))

end Etna.Design.L2StakingProtocol
