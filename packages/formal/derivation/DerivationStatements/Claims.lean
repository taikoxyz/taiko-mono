import DerivationModel

/-!
# Reviewable derivation claims

These propositions describe Unzen source derivation and pre-execution header plans. They do not
claim transaction execution, eventual forced inclusion, or security of the consensus/proof
system. All parameters range over the executable model; chain-configuration authenticity and the
authenticity of L1 inputs are outside these claims.

They are meant for one proposal that lands on L1 at or after `UNZEN_FORK_TIME` on top of an Unzen
parent block. On a Shasta parent, at the activation boundary, they still describe the modeled
fields, but a derived block can then be a Shasta block.
-/
namespace TaikoSpec.Derivation.Statements

/-- The initial bounds needed only for upper-bounded anchors and in-range manifest gas.
No bound is needed for the unconditional sequence and source-isolation properties. -/
structure InitialParentBounds (ctx : ProposalCtx) (p : Parent) : Prop where
  /-- The parent's anchor does not lie beyond this proposal's L1 origin. -/
  anchorNotAfterOrigin : p.anchorBlockNumber ≤ ctx.originBlockNumber
  /-- The parent's effective (manifest) gas is at least the protocol minimum. -/
  gasMinimum : MIN_BLOCK_GAS_LIMIT ≤ effectiveGasLimit p
  /-- The parent's effective (manifest) gas is at most the protocol maximum. -/
  gasMaximum : effectiveGasLimit p ≤ MAX_BLOCK_GAS_LIMIT

/-- For any chain parameters, proposal context and parent:

- **Source size.** Each source gives at least one block and at most
  `UNZEN_DERIVATION_SOURCE_MAX_BLOCKS`. A forced-inclusion source gives exactly one, also when it
  defaults.
- **Source isolation.** Deriving some sources and then the rest gives the same blocks as deriving
  them all. Later sources cannot change a block that an earlier source gave.
- **Sequence.** Block numbers go up by one from the parent, timestamps strictly increase, and
  anchor numbers never decrease.
- **Timestamp drift.** Block `i`, counted from 0, is at most `i + 1` seconds after the latest of
  the proposal timestamp, the parent's timestamp and the Shasta fork time. A default block can be
  later than the proposal once the timestamp window is used up.
- **Bounds.** Under `InitialParentBounds`, no derived anchor is after the proposal's origin block,
  and the manifest gas stays between the protocol minimum and maximum. Only this clause needs
  those bounds.
- **Proposer source.** A non-forced source is accepted exactly when its manifest passes
  validation. It then gives precisely that manifest, with every metadata field and every
  transaction candidate in its original order. -/
def DerivationSafety : Prop :=
  ∀ (c : ChainParams) (ctx : ProposalCtx) (p : Parent),
    (∀ src payload,
      1 ≤ (sourceBlocks c ctx p src payload).length ∧
      (sourceBlocks c ctx p src payload).length ≤ UNZEN_DERIVATION_SOURCE_MAX_BLOCKS ∧
      (src.isForcedInclusion = true → (sourceBlocks c ctx p src payload).length = 1)) ∧
    (∀ xs ys,
      deriveSources c ctx p (xs ++ ys) =
        deriveSources c ctx p xs ++ deriveSources c ctx (parentAfter c ctx p xs) ys ∧
      (deriveSources c ctx p (xs ++ ys)).take (deriveSources c ctx p xs).length =
        deriveSources c ctx p xs) ∧
    (∀ sources,
      Chain (fun a b => b = a + 1) p.number ((deriveSources c ctx p sources).map (·.number)) ∧
      Chain (· < ·) p.timestamp ((deriveSources c ctx p sources).map (·.timestamp)) ∧
      (∀ i (hi : i < (deriveSources c ctx p sources).length),
        (deriveSources c ctx p sources)[i].timestamp ≤
          max ctx.timestamp (max p.timestamp c.shastaForkTime) + i + 1) ∧
      Chain (· ≤ ·) p.anchorBlockNumber
        ((deriveSources c ctx p sources).map (·.anchorBlockNumber))) ∧
    (InitialParentBounds ctx p → ∀ sources, ∀ b ∈ deriveSources c ctx p sources,
      b.anchorBlockNumber ≤ ctx.originBlockNumber ∧
      MIN_BLOCK_GAS_LIMIT ≤ b.gasLimit ∧ b.gasLimit ≤ MAX_BLOCK_GAS_LIMIT) ∧
    (∀ (src : Source) (m : Option (List BlockManifest)) (bs : List BlockManifest),
      src.isForcedInclusion = false →
      (finalizeSource c ctx p src m = .accepted bs ↔
        m = some bs ∧ validate c ctx p false bs = true))

/-- The driver-derived fields of one Unzen header plan: the anchor gas reserve on top of the
manifest gas, seven bytes of extra data holding the sharing percentage and the proposal's low six
bytes, and the system anchor for the block's own anchor number ahead of the manifest's
candidates in their original order. -/
def UnzenHeader (hc : HeaderContext) (h : HeaderPlan) : Prop :=
  h.gasLimit = h.block.gasLimit + ANCHOR_GAS_LIMIT ∧
  h.extraData.length = 7 ∧
  h.extraData.head? = some hc.baseFeeSharing ∧
  decodeExtraDataProposal h.extraData = some (hc.proposalId % uint48Limit) ∧
  h.transactions =
    .anchor h.block.anchorBlockNumber :: h.block.transactions.map TransactionPlanEntry.manifest

/-- For any header context, which holds the base fee sharing percentage and the proposal ID:

- The header plans carry exactly the derived blocks, in order, and each has the layout
  `UnzenHeader`.
- Each anchor transaction leaves the Anchor contract's recorded anchor equal to its block's anchor
  number. The contract is trusted to succeed and to record the running maximum.
- The parent rebuilt from the last header and the recorded anchor is exactly the parent that
  derivation continues from.
- With an Unzen parent, every planned block is an Unzen block.

A header plan lists the transaction candidates. That execution includes them all is not claimed. -/
def HeaderSafety : Prop :=
  ∀ (c : ChainParams) (ctx : ProposalCtx) (hc : HeaderContext) (p : Parent)
    (sources : List (Source × Option ByteArray)),
    (deriveHeaders c ctx hc p sources).map (·.block) = deriveSources c ctx p sources ∧
    (∀ h ∈ deriveHeaders c ctx hc p sources, UnzenHeader hc h) ∧
    recordedAnchors p.anchorBlockNumber
        ((deriveHeaders c ctx hc p sources).map (·.block.anchorBlockNumber)) =
      (deriveHeaders c ctx hc p sources).map (·.block.anchorBlockNumber) ∧
    rebuiltParent p (deriveHeaders c ctx hc p sources) = parentAfter c ctx p sources ∧
    (c.unzenForkTime ≤ p.timestamp →
      ∀ h ∈ deriveHeaders c ctx hc p sources, c.unzenForkTime ≤ h.block.timestamp)

/-- When a one-block forced manifest is accepted. Its metadata is overwritten with inherited
values before validation, so the condition is about the parent, not about the submitted metadata:

- The earliest allowed timestamp, `lowerBound`, is not after the proposal timestamp. Otherwise the
  timestamp window is used up.
- The parent's anchor is at most `maxAnchorOffset` behind the proposal's origin block and not
  after it.
- The parent's effective gas is within its own `gasBounds`. This always holds when that gas is
  between the protocol minimum and maximum. -/
def ForcedAcceptance (c : ChainParams) (ctx : ProposalCtx) (p : Parent) : Prop :=
  lowerBound c ctx p.timestamp ≤ ctx.timestamp ∧
  ctx.originBlockNumber - c.maxAnchorOffset ≤ p.anchorBlockNumber ∧
  p.anchorBlockNumber ≤ ctx.originBlockNumber ∧
  (gasBounds (effectiveGasLimit p)).1 ≤ effectiveGasLimit p ∧
  effectiveGasLimit p ≤ (gasBounds (effectiveGasLimit p)).2

/-- What happens to a forced inclusion:

- A one-block forced manifest is accepted exactly under `ForcedAcceptance`. It then gives the
  inherited metadata and precisely its original transaction candidates in their original order.
- Otherwise it becomes exactly the default block, which has no manifest transactions. A missing
  manifest also becomes the default block.
- Later sources cannot change the blocks of earlier ones. The Inbox places forced sources before
  the proposer's, so the proposer's source cannot affect them.

So a forced inclusion can be dropped, for example when the parent's anchor is too old or the
timestamp window is used up. No execution, deadline or eventual inclusion is claimed. -/
def ForcedInclusionSafety : Prop :=
  ∀ (c : ChainParams) (ctx : ProposalCtx) (p : Parent),
    (∀ (src : Source) (b : BlockManifest), src.isForcedInclusion = true →
      ((finalizeSource c ctx p src (some [b])).isAccepted = true ↔ ForcedAcceptance c ctx p) ∧
      (finalizeSource c ctx p src (some [b]) =
          .accepted [{ defaultBlock c ctx p with transactions := b.transactions }] ↔
        ForcedAcceptance c ctx p) ∧
      (finalizeSource c ctx p src (some [b]) = .defaulted (defaultBlock c ctx p) ↔
        ¬ ForcedAcceptance c ctx p)) ∧
    (∀ src, finalizeSource c ctx p src none = .defaulted (defaultBlock c ctx p)) ∧
    (∀ xs ys,
      (deriveSources c ctx p (xs ++ ys)).take (deriveSources c ctx p xs).length =
        deriveSources c ctx p xs)

/-- The three headline safety claims; detailed stronger properties remain separately available. -/
def Claims : Prop := DerivationSafety ∧ HeaderSafety ∧ ForcedInclusionSafety

end TaikoSpec.Derivation.Statements
