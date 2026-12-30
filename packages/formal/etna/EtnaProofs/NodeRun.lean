import EtnaProofs.L2Staking
import EtnaModel.NodeRun
import EtnaProofs.PerBlockCommittee
import EtnaProofs.LandingSegment
import EtnaProofs.ValidatorState

namespace Etna.Design.ValidatorState

private theorem inj_of_nodup_map {α β : Type} {f : α → β} : ∀ {l : List α}, (l.map f).Nodup →
    ∀ {a b}, a ∈ l → b ∈ l → f a = f b → a = b
  | [], _, _, _, absent, _, _ => nomatch absent
  | x :: l, nodup, a, b, ha, hb, same => by
    rw [List.map_cons, List.nodup_cons] at nodup
    rcases List.mem_cons.mp ha with headA | restA <;>
      rcases List.mem_cons.mp hb with headB | restB
    · rw [headA, headB]
    · subst headA
      exact absurd (by rw [same]; exact List.mem_map_of_mem restB) nodup.1
    · subst headB
      exact absurd (by rw [← same]; exact List.mem_map_of_mem restA) nodup.1
    · exact inj_of_nodup_map nodup.2 restA restB same

private theorem nodup_of_nodup_map {α β : Type} {f : α → β} {l : List α}
    (nodup : (l.map f).Nodup) : l.Nodup :=
  (List.pairwise_map.mp nodup).imp fun ne same ↦ ne (congrArg f same)

private theorem insertOrdered_perm (a : Validator) : ∀ l, (insertOrdered a l).Perm (a :: l)
  | [] => List.Perm.refl _
  | b :: rest => by
    unfold insertOrdered
    split
    · exact List.Perm.refl _
    · exact ((insertOrdered_perm a rest).cons b).trans (List.Perm.swap a b rest)

private theorem ordered_perm : ∀ l, (ordered l).Perm l
  | [] => List.Perm.refl _
  | a :: rest => (insertOrdered_perm a (ordered rest)).trans ((ordered_perm rest).cons a)

private def before (a b : Validator) : Prop :=
  b.power < a.power ∨ (a.power = b.power ∧ a.address ≤ b.address)

private theorem insertOrdered_sorted (a : Validator) : ∀ {l}, l.Pairwise before →
    (insertOrdered a l).Pairwise before
  | [], _ => List.pairwise_singleton ..
  | b :: rest, sorted => by
    have ⟨first, later⟩ := List.pairwise_cons.mp sorted
    unfold insertOrdered
    split
    next least =>
      refine List.pairwise_cons.mpr ⟨fun c listed ↦ ?_, sorted⟩
      rcases List.mem_cons.mp listed with rfl | inRest
      · exact least
      · have := first c inRest
        unfold before at this ⊢
        omega
    next more =>
      refine List.pairwise_cons.mpr ⟨fun c listed ↦ ?_, insertOrdered_sorted a later⟩
      rcases List.mem_cons.mp ((insertOrdered_perm a rest).mem_iff.mp listed) with rfl | inRest
      · unfold before
        omega
      · exact first c inRest

private theorem ordered_sorted : ∀ l, (ordered l).Pairwise before
  | [] => List.Pairwise.nil
  | a :: rest => insertOrdered_sorted a (ordered_sorted rest)

/-- With distinct addresses, CometBFT order depends only on which validators the set holds. -/
private theorem ordered_congr {xs ys : List Validator} (perm : xs.Perm ys)
    (addresses : (ys.map Validator.address).Nodup) : ordered xs = ordered ys := by
  refine List.Perm.eq_of_pairwise (le := before) (fun a b ha hb le ge ↦ ?_) (ordered_sorted xs)
    (ordered_sorted ys) ((ordered_perm xs).trans (perm.trans (ordered_perm ys).symm))
  refine inj_of_nodup_map addresses (perm.mem_iff.mp ((ordered_perm xs).mem_iff.mp ha))
    ((ordered_perm ys).mem_iff.mp hb) ?_
  unfold before at le ge
  omega

private theorem validMembers_iff {xs : List Validator} : validMembers xs = true ↔
    xs ≠ [] ∧ (xs.map Validator.address).Nodup ∧ (xs.map Validator.key).Nodup ∧
      total xs ≤ maxPower ∧ ∀ v ∈ xs, fits v ∧ 0 < v.power := decide_eq_true_iff

private theorem validMembers_perm {xs ys : List Validator} (perm : xs.Perm ys)
    (valid : validMembers ys = true) : validMembers xs = true := by
  obtain ⟨nonempty, addresses, keys, sized, each⟩ := validMembers_iff.mp valid
  refine validMembers_iff.mpr ⟨fun empty ↦ nonempty (List.perm_nil.mp (empty ▸ perm.symm)),
    (perm.map _).nodup_iff.mpr addresses, (perm.map _).nodup_iff.mpr keys, ?_,
    fun v listed ↦ each v (perm.mem_iff.mp listed)⟩
  exact Nat.le_trans (Nat.le_of_eq (perm.map Validator.power).sum_nat) sized

private theorem mem_changesFor {old new : List Validator} (c : Validator) :
    c ∈ changesFor old new ↔ (c ∈ new ∧ c ∉ old) ∨
      ∃ o, (o ∈ old ∧ ∀ w ∈ new, w.address ≠ o.address) ∧ { o with power := 0 } = c := by
  simp only [changesFor, List.mem_append, List.mem_map, List.mem_filter, Bool.not_eq_true',
    List.any_eq_false, beq_iff_eq, List.contains_eq_mem, decide_eq_false_iff_not, ne_eq]

private theorem changesFor_addresses {old new : List Validator}
    (oldAddresses : (old.map Validator.address).Nodup)
    (newAddresses : (new.map Validator.address).Nodup) :
    ((changesFor old new).map Validator.address).Nodup := by
  simp only [changesFor, List.map_append, List.map_map]
  refine List.nodup_append.mpr ⟨(List.filter_sublist.map _).nodup newAddresses,
    (List.filter_sublist.map _).nodup oldAddresses, fun a ha b hb ↦ ?_⟩
  simp only [List.mem_map, List.mem_filter, Function.comp_apply, Bool.not_eq_true',
    List.any_eq_false, beq_iff_eq] at ha hb
  obtain ⟨w, ⟨wNew, _⟩, rfl⟩ := ha
  obtain ⟨o, ⟨_, unmatched⟩, rfl⟩ := hb
  exact unmatched w wNew

/-- Merging `changesFor old new` into `old` leaves exactly `new`'s validators. -/
private theorem merge_perm {old new : List Validator}
    (oldAddresses : (old.map Validator.address).Nodup)
    (newAddresses : (new.map Validator.address).Nodup) (positive : ∀ w ∈ new, 0 < w.power) :
    (merge old (changesFor old new)).Perm new := by
  have mem := @mem_changesFor old new
  have kept : ∀ v, (v ∈ old ∧ ∀ c ∈ changesFor old new, c.address ≠ v.address) ↔
      v ∈ old ∧ v ∈ new := by
    refine fun v ↦ ⟨fun ⟨inOld, untouched⟩ ↦ ⟨inOld, ?_⟩, fun ⟨inOld, inNew⟩ ↦
      ⟨inOld, fun c listed same ↦ ?_⟩⟩
    · by_cases matched : ∃ w ∈ new, w.address = v.address
      · obtain ⟨w, wNew, same⟩ := matched
        by_cases wOld : w ∈ old
        · exact inj_of_nodup_map oldAddresses wOld inOld same ▸ wNew
        · exact absurd same (untouched w ((mem w).mpr (.inl ⟨wNew, wOld⟩)))
      · exact absurd rfl (untouched { v with power := 0 } ((mem _).mpr
          (.inr ⟨v, ⟨inOld, fun w wNew same ↦ matched ⟨w, wNew, same⟩⟩, rfl⟩)))
    · rcases (mem c).mp listed with ⟨cNew, cOld⟩ | ⟨o, ⟨_, unmatched⟩, rfl⟩
      · exact cOld (inj_of_nodup_map newAddresses cNew inNew same ▸ inOld)
      · exact unmatched v inNew same.symm
  have added : ∀ v, (v ∈ changesFor old new ∧ v.power ≠ 0) ↔ v ∈ new ∧ v ∉ old := by
    refine fun v ↦ ⟨fun ⟨listed, nonzero⟩ ↦ ?_, fun fresh ↦
      ⟨(mem v).mpr (.inl fresh), Nat.ne_of_gt (positive v fresh.1)⟩⟩
    rcases (mem v).mp listed with fresh | ⟨o, _, rfl⟩
    · exact fresh
    · exact absurd rfl nonzero
  refine (List.perm_ext_iff_of_nodup ?_ (nodup_of_nodup_map newAddresses)).mpr fun v ↦ ?_
  · refine List.nodup_append.mpr ⟨(nodup_of_nodup_map oldAddresses).filter _,
      (nodup_of_nodup_map (changesFor_addresses oldAddresses newAddresses)).filter _, ?_⟩
    intro a ha b hb same
    simp only [List.mem_filter, Bool.not_eq_true', List.any_eq_false, beq_iff_eq, bne_iff_ne,
      ne_eq] at ha hb
    exact ha.2 b hb.1 (congrArg _ same.symm)
  · simp only [merge, List.mem_append, List.mem_filter, Bool.not_eq_true', List.any_eq_false,
      beq_iff_eq, bne_iff_ne]
    rw [kept, added]
    by_cases v ∈ old <;> simp [*]

/-- Applying `changesFor old new` to the set `old` gives `new` in CometBFT order. -/
private theorem update_changesFor {old new : List Validator} (sorted : ordered old = old)
    (oldAddresses : (old.map Validator.address).Nodup) (oldFits : ∀ v ∈ old, fits v)
    (valid : validMembers new = true) :
    update old (changesFor old new) = some (ordered new) := by
  obtain ⟨-, newAddresses, -, -, each⟩ := validMembers_iff.mp valid
  have merged := merge_perm oldAddresses newAddresses fun w listed ↦ (each w listed).2
  unfold update
  split
  next empty =>
    have same : merge old [] = old := by simp [merge, List.filter_eq_self.mpr fun _ _ ↦ rfl]
    rw [empty, same] at merged
    rw [← ordered_congr merged newAddresses, sorted]
  next =>
    rw [ite_eq_left, ordered_congr merged newAddresses]
    refine ⟨changesFor_addresses oldAddresses newAddresses, List.all_eq_true.mpr fun c listed ↦ ?_,
      fun c listed zero ↦ ?_, validMembers_perm merged valid⟩ <;>
      rcases (mem_changesFor c).mp listed with ⟨cNew, _⟩ | ⟨o, ⟨oOld, _⟩, rfl⟩
    · exact (each c cNew).1
    · exact oldFits o oOld
    · exact absurd zero (Nat.ne_of_gt (each c cNew).2)
    · exact List.any_eq_true.mpr ⟨o, oOld, beq_self_eq_true _⟩

/-- A commit of FinalizeBlock(H)'s update list toward `new` keeps the set scheduled for H + 1 and
schedules `new` for H + 2. -/
private theorem commit_changesFor {s : CommitState} {old new : List Validator}
    (scheduled : s.next = ordered old) (oldValid : validMembers old = true)
    (valid : validMembers new = true) :
    commit s (changesFor s.next new) = some ⟨s.height + 1, s.next, ordered new, s.current⟩ := by
  obtain ⟨-, addresses, -, -, each⟩ := validMembers_iff.mp oldValid
  have perm := ordered_perm old
  unfold commit
  rw [scheduled, update_changesFor (ordered_congr perm addresses)
    ((perm.map _).nodup_iff.mpr addresses) (fun v listed ↦ (each v (perm.mem_iff.mp listed)).1) valid]
  rfl

/-- A genesis over `xs` schedules `xs` for its first two heights. -/
private theorem genesis_changes {origin : Nat} {xs : List Validator}
    (valid : validMembers xs = true) :
    genesis origin xs = some ⟨origin, ordered xs, ordered xs, []⟩ := by
  have fromEmpty : changesFor [] xs = xs := by
    simp [changesFor, List.filter_eq_self.mpr fun _ _ ↦ rfl]
  have updated := update_changesFor (old := []) rfl List.nodup_nil (fun _ absent ↦ nomatch absent)
    valid
  rw [fromEmpty] at updated
  unfold genesis
  rw [ite_eq_right (validMembers_iff.mp valid).1, updated]
  rfl

end Etna.Design.ValidatorState

namespace Etna.Design.NodeRun
open PerBlockCommittee (DecisionInput GenerationOrigin Member Rules decision fallback signingSet
  validKey)
open L2StakingProtocol (BlockStartInput cometValidators advanceValidators blockStart
  genesisValidators snapshotWords)
open ValidatorState (CommitState)

private theorem nodup_map_of_injOn {α β : Type} {f : α → β} : ∀ {l : List α}, l.Nodup →
    (∀ a ∈ l, ∀ b ∈ l, f a = f b → a = b) → (l.map f).Nodup
  | [], _, _ => List.nodup_nil
  | x :: l, nodup, inj => by
    rw [List.nodup_cons] at nodup
    rw [List.map_cons, List.nodup_cons]
    refine ⟨fun listed ↦ ?_, nodup_map_of_injOn nodup.2 fun a ha b hb ↦
      inj a (List.mem_cons_of_mem _ ha) b (List.mem_cons_of_mem _ hb)⟩
    obtain ⟨y, yIn, same⟩ := List.mem_map.mp listed
    have equal := inj x List.mem_cons_self y (List.mem_cons_of_mem _ yIn) same.symm
    subst equal
    exact nodup.1 yIn

/-- Addresses lossless on a run's keys are lossless on each of its 4.3 sets. -/
private theorem lossless.on_set {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {inputAt : Nat → Option DecisionInput}
    (addressLossless : lossless address (signingKeys rules origin originKeys inputAt))
    {height : Nat} {members : List Member}
    (signs : signingSet rules origin originKeys inputAt height = some members) :
    lossless address (· ∈ members.map Member.key) := fun key other listed otherListed ↦
  addressLossless key other ⟨height, members, signs, listed⟩ ⟨height, members, signs, otherListed⟩

private theorem validKey_fits {rules : Rules} {key : Hash}
    (valid : PerBlockCommittee.validKey rules key = true) : key < 256 * limit256 := by
  simp only [PerBlockCommittee.validKey, Bool.and_eq_true, Bool.or_eq_true, beq_iff_eq] at valid
  have ckPrefix : key / limit256 < 256 := by
    rcases valid.1.1 with ckPrefix | ckPrefix <;> rw [ckPrefix] <;> decide
  exact (Nat.div_lt_iff_lt_mul (Nat.two_pow_pos 256)).mp ckPrefix

/-- A valid 4.3 set gives CometBFT a valid set. -/
private theorem validators_valid {rules : Rules} {address : Hash → Nat}
    {members : List Member} (addressLossless : lossless address (· ∈ members.map Member.key))
    (valid : PerBlockCommittee.validMembers rules members = true) :
    ValidatorState.validMembers (cometValidators address members) = true := by
  simp only [PerBlockCommittee.validMembers, Bool.and_eq_true, decide_eq_true_eq,
    List.all_eq_true, bne_iff_ne, ne_eq] at valid
  obtain ⟨⟨nonempty, _, keys, sized⟩, each⟩ := valid
  have injective : ∀ f : Hash → Nat, (∀ a b, a ∈ members.map Member.key →
      b ∈ members.map Member.key → f a = f b → a = b) →
        (members.map fun m ↦ f m.key).Nodup := fun f distinct ↦
    nodup_map_of_injOn (ValidatorState.nodup_of_nodup_map keys) fun a ha b hb same ↦
      ValidatorState.inj_of_nodup_map keys ha hb
        (distinct _ _ (List.mem_map_of_mem ha) (List.mem_map_of_mem hb) same)
  refine ValidatorState.validMembers_iff.mpr ⟨?_, ?_, ?_, ?_, fun v member ↦ ?_⟩
  · simpa [cometValidators] using nonempty
  · simp only [cometValidators, List.map_map]
    exact injective address fun a b ha hb ↦ (addressLossless a b ha hb).2
  · simp only [cometValidators, List.map_map]
    exact injective id fun _ _ _ _ ↦ id
  · simp only [ValidatorState.total, cometValidators, List.map_map]
    exact sized
  · obtain ⟨m, mIn, rfl⟩ := List.mem_map.mp member
    have listed := List.mem_map_of_mem (f := Member.key) mIn
    exact ⟨decide_eq_true ⟨validKey_fits (each m mIn).2, (addressLossless _ _ listed listed).1⟩,
      Nat.pos_of_ne_zero (each m mIn).1⟩

private theorem sum_ones : ∀ keys : List Hash, (keys.map fun _ ↦ (1 : Nat)).sum = keys.length
  | [] => rfl
  | _ :: keys => by simp [sum_ones keys, Nat.add_comm]

private theorem fallback_valid {rules : Rules} {expected : Hash} {keys : List Hash}
    {members : List Member} (opened : fallback rules expected keys = some members) :
    PerBlockCommittee.validMembers rules members = true := by
  unfold fallback at opened
  split at opened
  next checks =>
    cases Option.some.inj opened
    have valid := checks.2.2
    simp only [PerBlockCommittee.validFallbackKeys, Bool.and_eq_true, decide_eq_true_eq,
      List.all_eq_true] at valid
    obtain ⟨⟨nonempty, short, ordered⟩, keysValid⟩ := valid
    simp only [PerBlockCommittee.validMembers, Bool.and_eq_true, decide_eq_true_eq,
      List.all_eq_true, List.map_map, Function.comp_def, List.length_map, sum_ones]
    refine ⟨⟨by simpa using nonempty, short, ?_, ?_⟩, fun m member ↦ ?_⟩
    · rw [List.map_id']
      exact ordered.imp Nat.ne_of_lt
    · unfold PerBlockCommittee.seatCount at short
      unfold PerBlockCommittee.maxPower
      omega
    · obtain ⟨key, keyIn, rfl⟩ := List.mem_map.mp member
      simp [keysValid key keyIn]
  next => contradiction

/-- Every decided set, candidate or fallback, is a valid set. -/
private theorem decision_valid {rules : Rules} {height : Nat} {snapshot : PerBlockCommittee.Snapshot}
    {anchor : PerBlockCommittee.Anchor} {keys : List Hash} {members : List Member}
    (decided : decision rules height snapshot anchor keys = some members) :
    PerBlockCommittee.validMembers rules members = true := by
  unfold decision at decided
  split at decided
  · split at decided
    next found =>
      cases decided
      exact (PerBlockCommittee.usableCandidate_requirements found).2.2.2.2.2
    next => exact fallback_valid decided
  · contradiction

/-- H's block start decides the set for H + 2 from H's post-state snapshot and H's anchor. -/
private theorem blockStart_decides {rules : Rules} {staking : L2Staking.State}
    {origin : GenerationOrigin} {validators : CommitState} {chainGeneration : Nat}
    {block : BlockStartInput} {result : L2StakingProtocol.BlockStartResult}
    (started : blockStart rules staking origin validators chainGeneration block = some result) :
    decision rules (validators.height + 1) (snapshotWords result.staking.snapshot) block.anchor
      block.fallbackKeys = some result.target := by
  unfold blockStart at started
  obtain ⟨header, _, rest⟩ := Option.bind_eq_some_iff.mp started
  split at rest
  · contradiction
  · obtain ⟨bitmap, _, rest⟩ := Option.bind_eq_some_iff.mp rest
    split at rest
    · contradiction
    · cases call : block.stakingCall <;> simp only [call] at rest <;>
        obtain ⟨next, _, rest⟩ := Option.bind_eq_some_iff.mp rest <;>
        obtain ⟨target, decided, equal⟩ := Option.bind_eq_some_iff.mp rest <;>
        cases Option.some.inj equal <;>
        exact decided

/-- CometBFT keeps one list for a valid 4.3 set, whatever order its members are listed in. -/
theorem ordered_validators_perm {rules : Rules} {address : Hash → Nat}
    {members others : List Member}
    (addressLossless : lossless address (· ∈ others.map Member.key))
    (valid : PerBlockCommittee.validMembers rules others = true) (same : members.Perm others) :
    ValidatorState.ordered (cometValidators address members) =
      ValidatorState.ordered (cometValidators address others) :=
  ValidatorState.ordered_congr (same.map _)
    (ValidatorState.validMembers_iff.mp (validators_valid addressLossless valid)).2.1

private theorem weights_ordered (address : Hash → Nat) (members : List Member) :
    (cometWeights (ValidatorState.ordered (cometValidators address members))).Perm
      (weights members) := by
  simpa [cometWeights, weights, cometValidators, Function.comp_def] using
    (ValidatorState.ordered_perm (cometValidators address members)).map fun v ↦ (v.key, v.power)

private theorem power_le_sum : ∀ {members : List Member} {member : Member},
    member ∈ members → member.power ≤ (members.map Member.power).sum
  | head :: rest, member, listed => by
    simp only [List.map_cons, List.sum_cons]
    rcases List.mem_cons.mp listed with rfl | inRest
    · omega
    · have := power_le_sum inRest; omega

/-- The stock `validators_hash`, a digest of `stockLeaves`, binds a valid set to its members, in any
order. The premises concern the two compared sets only. `collisionFree` says that their leaves, with
valid keys and powers from 1 to MAX in the first, do not share a digest unless they are equal.
`addresses` says that no two keys of the first set share an address. -/
theorem stock_hash_binds_sets {rules : PerBlockGuest.BoundaryRules} {address : Hash → Nat}
    {digest : List (Hash × Nat) → Hash} {members others : List Member}
    (stock : ∀ members, rules.hashValidatorSet members = digest (stockLeaves address members))
    (valid : PerBlockCommittee.validMembers rules.committee members = true)
    (collisionFree : (∀ leaf ∈ stockLeaves address members, validKey rules.committee leaf.1 = true ∧
      0 < leaf.2 ∧ leaf.2 ≤ PerBlockCommittee.maxPower) →
        digest (stockLeaves address members) = digest (stockLeaves address others) →
          stockLeaves address members = stockLeaves address others)
    (addresses : ∀ key ∈ members.map Member.key, ∀ other ∈ members.map Member.key,
      address key = address other → key = other) :
    rules.hashValidatorSet members = rules.hashValidatorSet others ↔ members.Perm others := by
  simp only [PerBlockCommittee.validMembers, Bool.and_eq_true, decide_eq_true_eq,
    List.all_eq_true, bne_iff_ne, ne_eq] at valid
  obtain ⟨⟨-, -, keys, sized⟩, each⟩ := valid
  rw [stock, stock]
  constructor
  · intro same
    have leaves : stockLeaves address members = stockLeaves address others := by
      refine collisionFree (fun leaf listed ↦ ?_) same
      obtain ⟨m, member, rfl⟩ :=
        List.mem_map.mp ((weights_ordered address members).mem_iff.mp listed)
      exact ⟨(each m member).2, Nat.pos_of_ne_zero (each m member).1,
        Nat.le_trans (power_le_sum member) sized⟩
    have listed := (weights_ordered address members).symm.trans
      ((show cometWeights _ = cometWeights _ from leaves) ▸ weights_ordered address others)
    simpa [weights, Function.comp_def] using
      listed.map fun entry : Hash × Nat ↦ (⟨entry.1, entry.2⟩ : Member)
  · intro same
    have distinct : ((cometValidators address members).map
        ValidatorState.Validator.address).Nodup := by
      simp only [cometValidators, List.map_map]
      exact nodup_map_of_injOn (ValidatorState.nodup_of_nodup_map keys) fun a ha b hb equal ↦
        ValidatorState.inj_of_nodup_map keys ha hb
          (addresses _ (List.mem_map_of_mem ha) _ (List.mem_map_of_mem hb) equal)
    exact congrArg (fun set ↦ digest (cometWeights set))
      (ValidatorState.ordered_congr (same.symm.map _) distinct).symm

/-- The node's state committed at h holds the 4.3 sets for h (above the origin), h + 1 and h + 2 in
CometBFT order. -/
private def Agrees (rules : Rules) (address : Hash → Nat) (origin : GenerationOrigin)
    (originKeys : List Hash) (inputAt : Nat → Option DecisionInput) (s : CommitState) : Prop :=
  origin.height ≤ s.height ∧
    (origin.height < s.height →
      ∃ last, signingSet rules origin originKeys inputAt s.height = some last ∧
        s.last = ValidatorState.ordered (cometValidators address last)) ∧
    (∃ current, signingSet rules origin originKeys inputAt (s.height + 1) = some current ∧
      s.current = ValidatorState.ordered (cometValidators address current)) ∧
    ∃ next, signingSet rules origin originKeys inputAt (s.height + 2) = some next ∧
      s.next = ValidatorState.ordered (cometValidators address next) ∧
      PerBlockCommittee.validMembers rules next = true

/-- At a state whose set for H + 2 comes from a valid set, a valid target is accepted and
scheduled. -/
private theorem advance_accepted {rules : Rules} {address : Hash → Nat}
    {s : CommitState} {next target : List Member}
    (nextLossless : lossless address (· ∈ next.map Member.key))
    (targetLossless : lossless address (· ∈ target.map Member.key))
    (scheduled : s.next = ValidatorState.ordered (cometValidators address next))
    (nextValid : PerBlockCommittee.validMembers rules next = true)
    (valid : PerBlockCommittee.validMembers rules target = true) :
    advanceValidators address s target = some ⟨s.height + 1, s.next,
      ValidatorState.ordered (cometValidators address target), s.current⟩ :=
  ValidatorState.commit_changesFor scheduled (validators_valid nextLossless nextValid)
    (validators_valid targetLossless valid)

private theorem genesis_accepted {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {members : List Member}
    (addressLossless : lossless address (· ∈ members.map Member.key))
    (opened : fallback rules origin.fallbackKeysHash originKeys = some members) :
    genesisValidators rules address origin originKeys =
      some ⟨origin.height, ValidatorState.ordered (cometValidators address members),
        ValidatorState.ordered (cometValidators address members), []⟩ := by
  unfold genesisValidators
  rw [opened]
  exact ValidatorState.genesis_changes (validators_valid addressLossless (fallback_valid opened))

private theorem genesis_agrees {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {genesis : CommitState}
    {inputAt : Nat → Option DecisionInput}
    (addressLossless : lossless address (signingKeys rules origin originKeys inputAt))
    (started : genesisValidators rules address origin originKeys = some genesis) :
    genesis.height = origin.height ∧ Agrees rules address origin originKeys inputAt genesis := by
  obtain ⟨members, opened, -⟩ := Option.bind_eq_some_iff.mp started
  have firstTwo := PerBlockCommittee.signingSet_first_two rules origin originKeys inputAt
  rw [opened] at firstTwo
  rw [genesis_accepted (addressLossless.on_set firstTwo.1) opened] at started
  cases Option.some.inj started
  exact ⟨rfl, Nat.le_refl _, fun above ↦ absurd above (Nat.lt_irrefl _), ⟨members, firstTwo.1, rfl⟩,
    members, firstTwo.2, rfl, fallback_valid opened⟩

private theorem step_agrees {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {inputAt : Nat → Option DecisionInput}
    (addressLossless : lossless address (signingKeys rules origin originKeys inputAt))
    {staking : L2Staking.State} {validators next : CommitState} {block : BlockStartInput}
    {result : L2StakingProtocol.BlockStartResult}
    (agrees : Agrees rules address origin originKeys inputAt validators)
    (started : blockStart rules staking origin validators chainGeneration block = some result)
    (advanced : advanceValidators address validators result.target = some next)
    (recorded : inputAt next.height =
      some ⟨snapshotWords result.staking.snapshot, block.anchor, block.fallbackKeys⟩) :
    Agrees rules address origin originKeys inputAt next := by
  obtain ⟨after, -, signing, scheduled, atNext, same, valid⟩ := agrees
  have decided := blockStart_decides started
  have targetValid := decision_valid decided
  rw [(ValidatorState.commit_pipeline advanced).1] at recorded
  have targetAt : signingSet rules origin originKeys inputAt (validators.height + 1 + 2) =
      some result.target := by
    rw [PerBlockCommittee.signingSet_at_hplus2 _ _ _ _ (Nat.lt_succ_of_le after), recorded]
    exact decided
  rw [advance_accepted (addressLossless.on_set atNext) (addressLossless.on_set targetAt) same
    valid targetValid] at advanced
  cases Option.some.inj advanced
  exact ⟨Nat.le_succ_of_le after, fun _ ↦ signing, ⟨scheduled, atNext, same⟩, result.target,
    targetAt, rfl, targetValid⟩

/-- A block's transactions keep the snapshot its block start left. -/
private theorem afterTransactions_snapshot {height : Nat} {block : BlockInput}
    {staking : L2Staking.State} :
    (afterTransactions height block staking).snapshot = staking.snapshot := by
  unfold afterTransactions L2Staking.runCalls
  generalize block.transactions = transactions
  induction transactions generalizing staking with
  | nil => rfl
  | cons tx rest ih =>
    rw [List.map_cons, List.foldl_cons, ih]
    unfold L2Staking.applyCall L2Staking.callResult
    dsimp only
    cases ran : L2Staking.execute staking block.adapters ⟨height, tx.1, tx.2.1, false⟩ tx.2.2 with
    | none => rfl
    | some result => exact (L2Staking.transaction_preserves_snapshot ran).1

private theorem run_heights {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {chainGeneration : Nat} :
    ∀ {blocks : List BlockInput} {staking : L2Staking.State} {validators : CommitState}
      {trace : List NodeBlock},
    nodeRun rules address origin chainGeneration staking validators blocks = some trace →
    trace.map (·.validators.height) = List.range' (validators.height + 1) trace.length
  | [], _, _, _, ran => by
    cases Option.some.inj ran
    rfl
  | block :: rest, staking, validators, trace, ran => by
    simp only [nodeRun, Option.bind_eq_bind, Option.pure_def] at ran
    obtain ⟨result, _, ran⟩ := Option.bind_eq_some_iff.mp ran
    obtain ⟨next, advanced, ran⟩ := Option.bind_eq_some_iff.mp ran
    obtain ⟨later, ranLater, equal⟩ := Option.bind_eq_some_iff.mp ran
    cases Option.some.inj equal
    have height := (ValidatorState.commit_pipeline advanced).1
    simp only [List.map_cons, List.length_cons, List.range'_succ, run_heights ranLater, height]

private theorem run_agrees {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {inputAt : Nat → Option DecisionInput}
    (addressLossless : lossless address (signingKeys rules origin originKeys inputAt)) :
    ∀ {blocks : List BlockInput} {staking : L2Staking.State} {validators : CommitState}
      {trace : List NodeBlock},
    nodeRun rules address origin chainGeneration staking validators blocks = some trace →
    Agrees rules address origin originKeys inputAt validators →
    (∀ b ∈ trace, inputAt b.validators.height = some b.input) →
    ∀ b ∈ trace, Agrees rules address origin originKeys inputAt b.validators
  | [], _, _, _, ran, _, _ => by
    cases Option.some.inj ran
    intro _ absent
    nomatch absent
  | block :: rest, staking, validators, trace, ran, agrees, recorded => by
    simp only [nodeRun, Option.bind_eq_bind, Option.pure_def] at ran
    obtain ⟨result, started, ran⟩ := Option.bind_eq_some_iff.mp ran
    obtain ⟨next, advanced, ran⟩ := Option.bind_eq_some_iff.mp ran
    obtain ⟨later, ranLater, equal⟩ := Option.bind_eq_some_iff.mp ran
    cases Option.some.inj equal
    have nextAgrees := step_agrees addressLossless agrees started advanced
      ((recorded _ List.mem_cons_self).trans (by rw [afterTransactions_snapshot]))
    intro b listed
    rcases List.mem_cons.mp listed with same | inLater
    · rw [same]; exact nextAgrees
    · exact run_agrees addressLossless ranLater nextAgrees
        (fun b' listed' ↦ recorded b' (List.mem_cons_of_mem _ listed')) b inLater

private theorem nodeInput_of_mem {trace : List NodeBlock}
    (heights : (trace.map (·.validators.height)).Nodup) {b : NodeBlock} (member : b ∈ trace) :
    nodeInput trace b.validators.height = some b.input := by
  unfold nodeInput
  have listed : (trace.find? fun x ↦ x.validators.height == b.validators.height).isSome :=
    List.find?_isSome.mpr ⟨b, member, beq_self_eq_true _⟩
  obtain ⟨c, found⟩ := Option.isSome_iff_exists.mp listed
  have same : c.validators.height = b.validators.height := by
    have matched := List.find?_some found
    simpa using matched
  rw [found, ValidatorState.inj_of_nodup_map heights (List.mem_of_find?_eq_some found) member same]
  rfl

/-- Every state of the run agrees with 4.3 over the run's own post-states. -/
private theorem node_agrees {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {staking : L2Staking.State} {genesis : CommitState} {blocks : List BlockInput}
    {trace : List NodeBlock}
    (addressLossless : lossless address (signingKeys rules origin originKeys (nodeInput trace)))
    (started : genesisValidators rules address origin originKeys = some genesis)
    (ran : nodeRun rules address origin chainGeneration staking genesis blocks = some trace) :
    (genesis :: trace.map NodeBlock.validators).map CommitState.height =
        List.range' origin.height (trace.length + 1) ∧
      ∀ s ∈ genesis :: trace.map NodeBlock.validators,
        Agrees rules address origin originKeys (nodeInput trace) s := by
  obtain ⟨height, agrees⟩ := genesis_agrees addressLossless started
  have heights := run_heights ran
  rw [height] at heights
  have nodup : (trace.map (·.validators.height)).Nodup := heights ▸ List.nodup_range'
  refine ⟨?_, fun s listed ↦ ?_⟩
  · rw [List.map_cons, List.map_map, List.range'_succ, height]
    exact congrArg _ heights
  · rcases List.mem_cons.mp listed with same | later
    · rw [same]; exact agrees
    · obtain ⟨b, member, rfl⟩ := List.mem_map.mp later
      exact run_agrees addressLossless ran agrees
        (fun b' member' ↦ nodeInput_of_mem nodup member') b member

private theorem signingSet_input {rules : Rules} {origin : GenerationOrigin}
    {originKeys : List Hash} {inputAt other : Nat → Option DecisionInput} {height : Nat}
    {members : List Member}
    (decided : signingSet rules origin originKeys inputAt height = some members)
    (same : ∀ input, inputAt (height - 2) = some input → other (height - 2) = some input) :
    signingSet rules origin originKeys other height = some members := by
  unfold signingSet at decided ⊢
  by_cases low : height ≤ origin.height
  · simp only [low, ↓reduceIte, reduceCtorEq] at decided
  by_cases early : height ≤ origin.height + 2
  · simpa only [low, early, ↓reduceIte] using decided
  simp only [low, early, ↓reduceIte] at decided ⊢
  obtain ⟨input, read, decided⟩ := Option.bind_eq_some_iff.mp decided
  rw [same input read]
  exact decided

private theorem landedInput_some {blocks : List LandingSegment.SegmentBlock} {height : Nat}
    {input : DecisionInput} (found : LandingSegment.landedInput blocks height = some input) :
    ∃ b ∈ blocks, b.header.height = height ∧ b.input = input := by
  unfold LandingSegment.landedInput at found
  obtain ⟨b, located, rfl⟩ := Option.map_eq_some_iff.mp found
  have matched := List.find?_some located
  exact ⟨b, List.mem_of_find?_eq_some located, by simpa using matched, rfl⟩

private theorem nodeInput_some {trace : List NodeBlock} {height : Nat} {input : DecisionInput}
    (found : nodeInput trace height = some input) :
    ∃ b ∈ trace, b.validators.height = height := by
  unfold nodeInput at found
  obtain ⟨b, located, -⟩ := Option.map_eq_some_iff.mp found
  have matched := List.find?_some located
  exact ⟨b, List.mem_of_find?_eq_some located, by simpa using matched⟩

/-- With addresses lossless on the origin fallback set, CometBFT accepts the generation's genesis:
that set at power 1 is both the set for o + 1 and the set for o + 2 (COMM-4.3-9). -/
theorem node_genesis_accepted {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {members : List Member}
    (addressLossless : lossless address (· ∈ members.map Member.key))
    (opened : fallback rules origin.fallbackKeysHash originKeys = some members) :
    ∃ genesis, genesisValidators rules address origin originKeys = some genesis ∧
      genesis.height = origin.height ∧
      (cometWeights genesis.current).Perm (weights members) ∧
      (cometWeights genesis.next).Perm (weights members) := by
  have weights := weights_ordered address members
  exact ⟨_, genesis_accepted addressLossless opened, rfl, weights, weights⟩

/-- At every validator state a node's run reaches, a target that passes `validMembers` is
accepted: FinalizeBlock's update list commits, and the CometBFT set it schedules for H + 2 has
exactly the target's keys and powers, whether it changes some members or replaces all of them
(COMM-4.3-8, COMM-4.3-13, COMM-4.3-13a). `targetLossless` is a premise of its own: CometBFT refuses
two updates of one address, and `validMembers` compares only keys. -/
theorem node_update_accepted {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {staking : L2Staking.State} {genesis validators : CommitState}
    {blocks : List BlockInput} {trace : List NodeBlock} {target : List Member}
    (addressLossless : lossless address (signingKeys rules origin originKeys (nodeInput trace)))
    (targetLossless : lossless address (· ∈ target.map Member.key))
    (started : genesisValidators rules address origin originKeys = some genesis)
    (ran : nodeRun rules address origin chainGeneration staking genesis blocks = some trace)
    (reached : validators ∈ genesis :: trace.map NodeBlock.validators)
    (valid : PerBlockCommittee.validMembers rules target = true) :
    ∃ next, advanceValidators address validators target = some next ∧
      next.height = validators.height + 1 ∧ next.current = validators.next ∧
      (cometWeights next.next).Perm (weights target) := by
  obtain ⟨-, -, -, next, nextAt, scheduled, nextValid⟩ :=
    (node_agrees addressLossless started ran).2 validators reached
  exact ⟨_, advance_accepted (addressLossless.on_set nextAt) targetLossless scheduled nextValid
    valid, rfl, rfl,
    weights_ordered address target⟩

/-- In a node's run of one generation, the 4.3 set signs every height the run reaches, if addresses
are injective and fit 160 bits on the keys of the run's 4.3 sets (`lossless`). The run's
states sit at o through o + n. The state at H − 1 holds the CometBFT set that signs H. It is the
set `signingSet` gives at H in CometBFT order, read over the decision words of the run's own
post-states: the origin fallback for o + 1 and o + 2, then H − 2's decision for each later H,
candidate or fallback (COMM-4.3-1, COMM-4.3-8, COMM-4.3-9, COMM-4.3-16). -/
theorem node_signs_4_3 {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {staking : L2Staking.State} {genesis : CommitState} {blocks : List BlockInput}
    {trace : List NodeBlock}
    (addressLossless : lossless address (signingKeys rules origin originKeys (nodeInput trace)))
    (started : genesisValidators rules address origin originKeys = some genesis)
    (ran : nodeRun rules address origin chainGeneration staking genesis blocks = some trace) :
    (genesis :: trace.map NodeBlock.validators).map CommitState.height =
        List.range' origin.height (trace.length + 1) ∧
      ∀ height, origin.height < height → height ≤ origin.height + trace.length + 1 →
        ∃ s ∈ genesis :: trace.map NodeBlock.validators, s.height + 1 = height ∧
          ∃ members, signingSet rules origin originKeys (nodeInput trace) height = some members ∧
            s.current = ValidatorState.ordered (cometValidators address members) := by
  obtain ⟨heights, agrees⟩ := node_agrees addressLossless started ran
  refine ⟨heights, fun height after within ↦ ?_⟩
  have listed : height - 1 ∈ (genesis :: trace.map NodeBlock.validators).map CommitState.height := by
    rw [heights, List.mem_range'_1]
    omega
  obtain ⟨s, member, sHeight⟩ := List.mem_map.mp listed
  obtain ⟨-, -, ⟨members, decided, current⟩, -⟩ := agrees s member
  refine ⟨s, member, by omega, members, ?_, current⟩
  rw [show height = s.height + 1 by omega]
  exact decided

/-- Every validator state of a node's run holds exactly 4.3's sets in CometBFT order, under the
address premise of `node_signs_4_3`: at height h, the set for h + 1, the set for h + 2 and, above
the origin, the set that signed h. -/
theorem node_state_holds_4_3 {rules : Rules} {address : Hash → Nat}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {staking : L2Staking.State} {genesis s : CommitState} {blocks : List BlockInput}
    {trace : List NodeBlock}
    (addressLossless : lossless address (signingKeys rules origin originKeys (nodeInput trace)))
    (started : genesisValidators rules address origin originKeys = some genesis)
    (ran : nodeRun rules address origin chainGeneration staking genesis blocks = some trace)
    (reached : s ∈ genesis :: trace.map NodeBlock.validators) :
    (∃ current, signingSet rules origin originKeys (nodeInput trace) (s.height + 1) = some current ∧
      s.current = ValidatorState.ordered (cometValidators address current)) ∧
    (∃ next, signingSet rules origin originKeys (nodeInput trace) (s.height + 2) = some next ∧
      s.next = ValidatorState.ordered (cometValidators address next)) ∧
    (origin.height < s.height →
      ∃ last, signingSet rules origin originKeys (nodeInput trace) s.height = some last ∧
        s.last = ValidatorState.ordered (cometValidators address last)) := by
  obtain ⟨-, last, current, next, decided, scheduled, -⟩ :=
    (node_agrees addressLossless started ran).2 s reached
  exact ⟨current, ⟨next, decided, scheduled⟩, last⟩

/-- Under execution equivalence, the guest and the node agree at every landed height: the set
the guest checks at H, read over the landed post-states, is the node's 4.3 set at H, and the
node's state at H − 1 holds exactly that set, in CometBFT order, to sign H. No vote of the node is
modeled. Execution equivalence says each landed block carries the decision words of the node's
post-state at its height. The node's genesis and the landings open the same key list, `originKeys`,
for the origin's fallback key hash. The address premise is that of `node_signs_4_3`, and the guest
premises are those of `landed_run_covered`. -/
theorem node_signs_landed {rules : PerBlockGuest.BoundaryRules} {verify : PerBlockGuest.VerifyVote}
    {chainId : String} {address : Hash → Nat} {origin : GenerationOrigin}
    {originKeys : List Hash} {chainGeneration : Nat} {staking : L2Staking.State}
    {genesis : CommitState} {blocks : List BlockInput} {trace : List NodeBlock}
    {start : LandingSegment.Segment} {run : List LandingSegment.Segment}
    (addressLossless : lossless address
      (signingKeys rules.committee origin originKeys (nodeInput trace)))
    (started : genesisValidators rules.committee address origin originKeys = some genesis)
    (ran : nodeRun rules.committee address origin chainGeneration staking genesis blocks =
      some trace)
    (setHashBinds : rules.SetHashBinds
      (LandingSegment.setsRead rules origin originKeys (start :: run)))
    (postStateOpening : ∀ seg ∈ start :: run, ∀ last ∈ seg.blocks.getLast?,
      rules.openParentDecision last.header.height last.elHash = some last.input)
    (fromOrigin : start.checkpoint.height = origin.height)
    (chained : LandingSegment.consecutive (start :: run) = true)
    (accepted : ∀ seg ∈ start :: run,
      LandingSegment.acceptSegment rules verify chainId origin originKeys seg = true)
    (sameExecution : ∀ b ∈ (start :: run).flatMap LandingSegment.Segment.blocks,
      nodeInput trace b.header.height = some b.input)
    {blk : LandingSegment.SegmentBlock}
    (landed : blk ∈ (start :: run).flatMap LandingSegment.Segment.blocks) :
    ∃ members,
      signingSet rules.committee origin originKeys
          (LandingSegment.landedInput ((start :: run).flatMap LandingSegment.Segment.blocks))
          blk.header.height = some members ∧
        signingSet rules.committee origin originKeys (nodeInput trace) blk.header.height =
          some members ∧
        ∃ s ∈ genesis :: trace.map NodeBlock.validators, s.height + 1 = blk.header.height ∧
          s.current = ValidatorState.ordered (cometValidators address members) := by
  obtain ⟨⟨members, -, guestSet, -⟩, -⟩ := LandingSegment.landed_run_covered setHashBinds
    postStateOpening fromOrigin chained accepted landed
  have nodeSet := signingSet_input guestSet fun input read ↦ by
    obtain ⟨b, member, height, rfl⟩ := landedInput_some read
    rw [← height]
    exact sameExecution b member
  obtain ⟨c, cIn, cHeight⟩ := nodeInput_some (sameExecution blk landed)
  obtain ⟨heights, signs⟩ := node_signs_4_3 addressLossless started ran
  have listed : c.validators.height ∈ (trace.map NodeBlock.validators).map CommitState.height :=
    List.mem_map_of_mem (List.mem_map_of_mem cIn)
  rw [List.map_cons, List.range'_succ] at heights
  rw [(List.cons.inj heights).2, List.mem_range'_1] at listed
  obtain ⟨s, member, sHeight, others, decided, current⟩ :=
    signs blk.header.height (by omega) (by omega)
  rw [nodeSet] at decided
  cases Option.some.inj decided
  exact ⟨members, guestSet, nodeSet, s, member, sHeight, current⟩

end Etna.Design.NodeRun
