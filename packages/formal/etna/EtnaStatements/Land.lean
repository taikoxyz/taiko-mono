import EtnaModel.Land

namespace Etna.Design.Statements
open Land L2StakingProtocol

/-- The chain can land again after a recovery (section 8). After either recovery path, `land`
accepts the landing (c, c + 1] of the new generation's first block and moves c to c + 1. The
theorem builds that one-block segment and takes its proof from `ProofComplete`; it does not assume
that `land` succeeds.

The premises are explicit: c's record has a nonzero EL hash, which `land` does not check when it
writes one; if this landing's statement is certified, a proof of it verifies (`ProofComplete`);
more than 2/3 of the origin's fallback keys sign c + 1 (`FallbackSigns`); a valid block c + 1
exists (`ExecutionLive`); L1 is live (`L1Live`); c + 1 fits uint48 and `maxBatchBlocks` is at least
1. None is about the old generation: the statement takes no L2 staking state, validator set or
pending update, the landing opens no set at its origin, and c + 1's post-state words
`next.block.input` are free. -/
def RecoveryLandsAgain : Prop :=
  ∀ {rules : LandRules} {guest : GuestRules} {valid : ExecutionValid} {inbox recovered : Inbox}
      {l1Block timestamp : Nat} {authorization : RecoveryAuthorization} {env : L1Env}
      {originKeys : List Hash} {next : NextBlock} {record : Checkpoint} {generation : Nat},
    inbox.landingAt inbox.checkpoint = some record →
    record.elHash ≠ 0 →
    Recovery guest.boundary.committee inbox l1Block timestamp authorization recovered →
    inbox.generation = some generation →
    ProofComplete rules guest valid
      (statement rules env (generation + 1) (next.input inbox.checkpoint) record []) →
    FallbackSigns guest recovered (generation + 1) originKeys next.block →
    ExecutionLive rules valid env recovered (generation + 1) next →
    L1Live guest env recovered (generation + 1) next.reference →
    inbox.checkpoint + 1 < limit48 →
    1 ≤ rules.maxBatchBlocks →
    ∃ proof landed,
      land rules env recovered (next.input inbox.checkpoint) [] proof = some landed ∧
      landed.checkpoint = inbox.checkpoint + 1 ∧
      landed.generation = some (generation + 1)

end Etna.Design.Statements
