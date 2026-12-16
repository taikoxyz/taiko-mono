import EtnaModel.NodeRun
import EtnaProofs.PerBlockCommittee
import EtnaProofs.LandingSegment
import EtnaProofs.ValidatorState

namespace Etna.Design.ValidatorState

/-- The part of a validator that priority arithmetic leaves unchanged. -/
private def strip (v : Validator) : Hash × Nat × Nat := (v.key, v.address, v.power)

private theorem maxPower_eq : maxPower = 1152921504606846975 := by decide

private theorem wrap_id {n : Int} (low : minInt ≤ n) (high : n ≤ maxInt) : wrap n = n := by
  unfold wrap
  unfold minInt maxInt at *
  omega

private theorem clip_id {n : Int} (low : minInt ≤ n) (high : n ≤ maxInt) : clip n = n := by
  unfold clip
  unfold minInt maxInt at *
  omega

private theorem foldl_min_bounds (l : List Validator) : ∀ init : Int,
    l.foldl (fun p v ↦ min p v.priority) init ≤ init ∧
    (∀ v ∈ l, l.foldl (fun p v ↦ min p v.priority) init ≤ v.priority) ∧
    ∀ lo, lo ≤ init → (∀ v ∈ l, lo ≤ v.priority) →
      lo ≤ l.foldl (fun p v ↦ min p v.priority) init := by
  induction l with
  | nil => intro init; simp
  | cons a rest ih =>
    intro init
    obtain ⟨h1, h2, h3⟩ := ih (min init a.priority)
    simp only [List.foldl_cons, List.mem_cons, forall_eq_or_imp]
    exact ⟨by omega, ⟨by omega, h2⟩, fun lo below all ↦ h3 lo (by omega) all.2⟩

private theorem foldl_max_bounds (l : List Validator) : ∀ init : Int,
    init ≤ l.foldl (fun p v ↦ max p v.priority) init ∧
    (∀ v ∈ l, v.priority ≤ l.foldl (fun p v ↦ max p v.priority) init) ∧
    ∀ hi, init ≤ hi → (∀ v ∈ l, v.priority ≤ hi) →
      l.foldl (fun p v ↦ max p v.priority) init ≤ hi := by
  induction l with
  | nil => intro init; simp
  | cons a rest ih =>
    intro init
    obtain ⟨h1, h2, h3⟩ := ih (max init a.priority)
    simp only [List.foldl_cons, List.mem_cons, forall_eq_or_imp]
    exact ⟨by omega, ⟨by omega, h2⟩, fun hi above all ↦ h3 hi (by omega) all.2⟩

private theorem sum_between {a b : Int} : ∀ {l : List Int}, (∀ x ∈ l, a ≤ x ∧ x ≤ b) →
    (l.length : Int) * a ≤ l.sum ∧ l.sum ≤ (l.length : Int) * b
  | [], _ => by simp
  | x :: l, h => by
    have ih := sum_between (l := l) (fun y listed ↦ h y (List.mem_cons_of_mem _ listed))
    have hx := h x List.mem_cons_self
    simp only [List.length_cons, List.sum_cons, Int.natCast_add, Int.add_mul]
    omega

private theorem average_between {xs : List Validator} {a b : Int} (nonempty : xs ≠ [])
    (between : ∀ v ∈ xs, a ≤ v.priority ∧ v.priority ≤ b) : a ≤ average xs ∧ average xs ≤ b := by
  unfold average
  have pos : (0 : Int) < xs.length := by
    cases xs with
    | nil => contradiction
    | cons => simp
  obtain ⟨lo, hi⟩ := sum_between (a := a) (b := b) (l := xs.map Validator.priority)
    (by simpa using between)
  rw [List.length_map] at lo hi
  exact ⟨Int.le_ediv_of_mul_le pos (Int.mul_comm a _ ▸ lo),
    Int.ediv_le_of_le_mul pos (Int.mul_comm b _ ▸ hi)⟩

private theorem tdiv_mul_between (a : Int) {r : Int} (pos : 0 < r) :
    a - r < a.tdiv r * r ∧ a.tdiv r * r ≤ a + (r - 1) := by
  have h1 := Int.lt_tdiv_add_one_mul_self a pos
  have h2 := Int.tdiv_mul_le a (b := r) (by omega)
  rw [Int.add_mul, Int.one_mul] at h1
  constructor
  · omega
  · split at h2 <;> omega

/-- Centering a list whose priorities lie in an interval of width w leaves each within w of 0. -/
private theorem center_bounded {s : List Validator} {a b w : Int} (nonempty : s ≠ [])
    (between : ∀ v ∈ s, a ≤ v.priority ∧ v.priority ≤ b) (narrow : b - a ≤ w)
    (fits : w ≤ maxInt) :
    ∀ y ∈ s.map (fun v ↦ { v with priority := clip (v.priority - average s) }),
      -w ≤ y.priority ∧ y.priority ≤ w := by
  have mean := average_between nonempty between
  intro y listed
  obtain ⟨v, member, rfl⟩ := List.mem_map.mp listed
  have own := between v member
  dsimp only
  rw [clip_id (by unfold minInt; unfold maxInt at fits; omega) (by omega)]
  omega

private theorem total_pos {xs : List Validator} (nonempty : xs ≠ [])
    (positive : ∀ v ∈ xs, 0 < v.power) : 0 < total xs := by
  obtain ⟨first, rest, rfl⟩ := List.exists_cons_of_ne_nil nonempty
  have := positive first List.mem_cons_self
  simp only [total, List.map_cons, List.sum_cons]
  omega

private theorem power_le_total : ∀ {xs : List Validator} {v : Validator}, v ∈ xs →
    v.power ≤ total xs
  | [], _, absent => nomatch absent
  | head :: rest, v, listed => by
    simp only [total, List.map_cons, List.sum_cons]
    rcases List.mem_cons.mp listed with same | inRest
    · rw [same]; omega
    · have := power_le_total inRest; simp only [total] at this; omega

private theorem strip_priority (v : Validator) (p : Int) : strip { v with priority := p } = strip v :=
  rfl

/-- Normalizing priorities within ±bound succeeds when the int64 window arithmetic cannot wrap,
keeps every key, address and power, and leaves each priority within 2·total + 1 of 0. -/
private theorem normalize_bounded {xs : List Validator} {bound : Int}
    (nonempty : xs ≠ []) (positive : ∀ v ∈ xs, 0 < v.power)
    (bounded : ∀ v ∈ xs, -bound ≤ v.priority ∧ v.priority ≤ bound)
    (room : 2 * bound + 2 * (total xs : Int) ≤ maxInt) :
    ∃ ys, normalize xs = some ys ∧ ys.map strip = xs.map strip ∧
      ∀ y ∈ ys, -(2 * (total xs : Int) + 1) ≤ y.priority ∧ y.priority ≤ 2 * total xs + 1 := by
  have totalPos := total_pos nonempty positive
  obtain ⟨first, rest, rfl⟩ := List.exists_cons_of_ne_nil nonempty
  have lowFacts := foldl_min_bounds (first :: rest) first.priority
  have highFacts := foldl_max_bounds (first :: rest) first.priority
  simp only [normalize, List.head?_cons, Option.pure_def, Option.bind_eq_bind, Option.bind_some]
  generalize List.foldl (fun p v ↦ min p v.priority) first.priority (first :: rest) = low
    at lowFacts ⊢
  generalize List.foldl (fun p v ↦ max p v.priority) first.priority (first :: rest) = high
    at highFacts ⊢
  generalize total (first :: rest) = t at totalPos room ⊢
  have firstBounds := bounded first List.mem_cons_self
  have lowBound := lowFacts.2.2 _ firstBounds.1 (fun v listed ↦ (bounded v listed).1)
  have highBound := highFacts.2.2 _ firstBounds.2 (fun v listed ↦ (bounded v listed).2)
  have lowFirst := lowFacts.2.1 first List.mem_cons_self
  have highFirst := highFacts.2.1 first List.mem_cons_self
  unfold maxInt at room
  rw [wrap_id (by unfold minInt; omega) (by unfold maxInt; omega)]
  simp only [show ¬ high - low < 0 by omega, ↓reduceIte]
  have finish : ∀ (s : List Validator) (a b : Int), s ≠ [] → s.map strip = (first :: rest).map strip →
      (∀ v ∈ s, a ≤ v.priority ∧ v.priority ≤ b) → b - a ≤ 2 * t + 1 →
      ∃ ys, some (s.map fun v ↦ { v with priority := clip (v.priority - average s) }) = some ys ∧
        ys.map strip = (first :: rest).map strip ∧
        ∀ y ∈ ys, -(2 * (t : Int) + 1) ≤ y.priority ∧ y.priority ≤ 2 * t + 1 := by
    intro s a b sNonempty sStrip between narrow
    refine ⟨_, rfl, ?_, center_bounded sNonempty between narrow (by unfold maxInt; omega)⟩
    rw [List.map_map]
    exact (List.map_congr_left fun v _ ↦ strip_priority v _).trans sStrip
  split
  next scaled =>
    have room' : high - low + 2 * t - 1 ≤ maxInt := by unfold maxInt; omega
    rw [wrap_id (by unfold minInt; omega) room']
    have windowPos : (0 : Int) < 2 * t := by omega
    have ratioPos : 1 ≤ truncate (high - low + 2 * t - 1) (2 * t) :=
      Int.le_tdiv_of_mul_le windowPos (by omega)
    simp only [show ¬ truncate (high - low + 2 * t - 1) (2 * t) = 0 by omega, ↓reduceIte]
    generalize hr : truncate (high - low + 2 * t - 1) (2 * t) = r at ratioPos
    have cover : high - low ≤ r * (2 * t) := by
      have := Int.lt_tdiv_add_one_mul_self (high - low + 2 * t - 1) windowPos
      unfold truncate at hr
      rw [hr, Int.add_mul, Int.one_mul] at this
      omega
    have rPos : 0 < r := by omega
    obtain ⟨_, highUpper⟩ := tdiv_mul_between high rPos
    obtain ⟨lowLower, _⟩ := tdiv_mul_between low rPos
    have narrow : (high.tdiv r - low.tdiv r) * r < (2 * t + 2) * r := by
      rw [Int.sub_mul, Int.add_mul, Int.mul_comm (2 * t) r]
      omega
    have narrow' := Int.lt_of_mul_lt_mul_right narrow (by omega)
    refine finish _ (low.tdiv r) (high.tdiv r) (by simp) ?_ ?_ (by omega)
    · rw [List.map_map]
      exact List.map_congr_left fun v _ ↦ strip_priority v _
    · intro v listed
      obtain ⟨u, member, rfl⟩ := List.mem_map.mp listed
      exact ⟨Int.tdiv_le_tdiv rPos (lowFacts.2.1 u member),
        Int.tdiv_le_tdiv rPos (highFacts.2.1 u member)⟩
  next unscaled =>
    exact finish _ low high (by simp) rfl
      (fun v listed ↦ ⟨lowFacts.2.1 v listed, highFacts.2.1 v listed⟩) (by omega)


private theorem round_member_bounded {members : List Validator} {t : Nat} (chosen : Nat)
    (sized : total members = t)
    (bounded : ∀ v ∈ members, -(2 * (t : Int) + 1) ≤ v.priority ∧ v.priority ≤ 2 * (t : Int) + 1)
    (small : 3 * (t : Int) + 1 ≤ maxInt) :
    ∀ v ∈ (members.map fun v ↦ { v with priority := clip (v.priority + v.power) }).map
        (fun v ↦ if v.address = chosen then
          { v with priority := clip (v.priority - total members) } else v),
      -(3 * (t : Int) + 1) ≤ v.priority ∧ v.priority ≤ 3 * (t : Int) + 1 := by
  intro v listed
  simp only [List.map_map, List.mem_map, Function.comp_apply] at listed
  obtain ⟨u, member, rfl⟩ := listed
  have own := bounded u member
  have le := power_le_total member
  rw [sized] at le ⊢
  unfold maxInt at small
  have raised : clip (u.priority + u.power) = u.priority + u.power :=
    clip_id (by unfold minInt; omega) (by unfold maxInt; omega)
  split
  · dsimp only
    rw [raised, clip_id (by unfold minInt; omega) (by unfold maxInt; omega)]
    omega
  · dsimp only
    rw [raised]
    omega

/-- One proposer round raises each priority by its power and lowers the proposer's by the total,
keeping every key, address and power. -/
private theorem roundStep_bounded {s : ValSet} {t : Nat} (nonempty : s.members ≠ [])
    (sized : total s.members = t)
    (bounded : ∀ v ∈ s.members, -(2 * (t : Int) + 1) ≤ v.priority ∧ v.priority ≤ 2 * (t : Int) + 1)
    (small : 3 * (t : Int) + 1 ≤ maxInt) :
    ∃ next, rounds s 1 = some next ∧ next.members.map strip = s.members.map strip ∧
      ∀ v ∈ next.members, -(3 * (t : Int) + 1) ≤ v.priority ∧ v.priority ≤ 3 * (t : Int) + 1 := by
  obtain ⟨members, proposer⟩ := s
  dsimp only at nonempty sized bounded ⊢
  obtain ⟨first, rest, rfl⟩ := List.exists_cons_of_ne_nil nonempty
  simp only [rounds, roundStep, List.head?_map, List.head?_cons, Option.map_some,
    Option.pure_def, Option.bind_eq_bind, Option.bind_some]
  refine ⟨_, rfl, ?_, round_member_bounded _ sized bounded small⟩
  simp only [List.map_map]
  exact List.map_congr_left fun v _ ↦ by simp only [Function.comp_apply]; split <;> rfl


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

private theorem filterMap_address_sublist {f : Validator → Option Validator}
    (keeps : ∀ v w, f v = some w → w.address = v.address) :
    ∀ l : List Validator,
      List.Sublist ((l.filterMap f).map Validator.address) (l.map Validator.address)
  | [] => List.Sublist.slnil
  | v :: l => by
    have rest := filterMap_address_sublist keeps l
    cases h : f v with
    | none => simp only [List.filterMap_cons, h, List.map_cons]; exact rest.cons _
    | some w =>
      simp only [List.filterMap_cons, h, List.map_cons, keeps v w h]
      exact rest.cons_cons _

private theorem nodup_strip {xs : List Validator} (nodup : (xs.map Validator.address).Nodup) :
    (xs.map strip).Nodup :=
  nodup_of_nodup_map (f := fun x : Hash × Nat × Nat ↦ x.2.1) (by rw [List.map_map]; exact nodup)

private theorem mem_changesFor {old new : List Validator} (c : Change) :
    c ∈ changesFor old new ↔
      (∃ w, (w ∈ new ∧ ∀ x ∈ old, x.address = w.address ∧ x.key = w.key → ¬x.power = w.power) ∧
        (⟨w.key, w.address, w.power⟩ : Change) = c) ∨
      ∃ o, (o ∈ old ∧ ∀ x ∈ new, ¬x.address = o.address) ∧ (⟨o.key, o.address, 0⟩ : Change) = c := by
  simp only [changesFor, List.mem_append, List.mem_map, List.mem_filter, Bool.not_eq_true',
    List.any_eq_false, Bool.and_eq_true, beq_iff_eq, not_and]

private theorem changesFor_addresses {old new : List Validator}
    (oldAddresses : (old.map Validator.address).Nodup)
    (newAddresses : (new.map Validator.address).Nodup) :
    ((changesFor old new).map Change.address).Nodup := by
  simp only [changesFor, List.map_append, List.map_map]
  rw [List.nodup_append]
  refine ⟨(List.filter_sublist.map _).nodup newAddresses,
    (List.filter_sublist.map _).nodup oldAddresses, ?_⟩
  intro a ha b hb
  simp only [List.mem_map, List.mem_filter, Function.comp_apply, Bool.not_eq_true',
    List.any_eq_false, beq_iff_eq] at ha hb
  obtain ⟨w, ⟨wNew, _⟩, rfl⟩ := ha
  obtain ⟨o, ⟨_, unmatched⟩, rfl⟩ := hb
  exact unmatched w wNew

/-- The update list's merged set before normalization holds exactly the target's keys,
addresses and powers. -/
private theorem merged_perm {old new : List Validator} (f : Validator → Option Validator)
    (g : Change → Validator)
    (oldAddresses : (old.map Validator.address).Nodup)
    (newAddresses : (new.map Validator.address).Nodup) (newPositive : ∀ w ∈ new, 0 < w.power)
    (keep : ∀ v, (changesFor old new).find? (·.address == v.address) = none → f v = some v)
    (change : ∀ v c, (changesFor old new).find? (·.address == v.address) = some c →
      f v = if c.power = 0 then none else some { v with key := c.key, power := c.power })
    (fresh : ∀ c, strip (g c) = (c.key, c.address, c.power)) :
    ((old.filterMap f ++
        (((changesFor old new).filter fun c ↦ c.power != 0).filter
          fun c ↦ !old.any fun x ↦ x.address == c.address).map g).map strip).Perm
      (new.map strip) := by
  have memChanges := @mem_changesFor old new
  have changeAddresses := changesFor_addresses oldAddresses newAddresses
  have sameChange : ∀ {c d}, c ∈ changesFor old new → d ∈ changesFor old new →
      c.address = d.address → c = d := fun hc hd ↦ inj_of_nodup_map changeAddresses hc hd
  have positivePart : ∀ c ∈ changesFor old new, c.power ≠ 0 → ∃ w ∈ new,
      (∀ x ∈ old, x.address = w.address ∧ x.key = w.key → ¬x.power = w.power) ∧
        c = ⟨w.key, w.address, w.power⟩ := by
    intro c member nonzero
    rcases (memChanges c).mp member with ⟨w, ⟨wNew, changed⟩, rfl⟩ | ⟨o, _, rfl⟩
    · exact ⟨w, wNew, changed, rfl⟩
    · exact absurd rfl nonzero
  have findNone : ∀ v : Validator, (changesFor old new).find? (·.address == v.address) = none ↔
      ∀ c ∈ changesFor old new, c.address ≠ v.address := by
    intro v
    simp only [List.find?_eq_none, beq_iff_eq]
  have findSome : ∀ (v : Validator) (c : Change), (changesFor old new).find? (·.address == v.address) = some c →
      c ∈ changesFor old new ∧ c.address = v.address := fun v c found ↦
    ⟨List.mem_of_find?_eq_some found, by simpa using List.find?_some found⟩
  have keeps : ∀ v w, f v = some w → w.address = v.address := by
    intro v w hf
    cases hfind : (changesFor old new).find? (·.address == v.address) with
    | none => rw [keep v hfind] at hf; cases Option.some.inj hf; rfl
    | some c =>
      rw [change v c hfind] at hf
      split at hf
      · contradiction
      · cases Option.some.inj hf; rfl
  have freshAddresses : ∀ c, (g c).address = c.address := fun c ↦
    congrArg (fun x : Hash × Nat × Nat ↦ x.2.1) (fresh c)
  refine (List.perm_ext_iff_of_nodup (nodup_strip ?_) (nodup_strip newAddresses)).mpr ?_
  · rw [List.map_append, List.nodup_append]
    refine ⟨(filterMap_address_sublist keeps old).nodup oldAddresses, ?_, ?_⟩
    · rw [List.map_map]
      refine ((List.filter_sublist.trans List.filter_sublist).map _).nodup ?_
      rw [show Validator.address ∘ g = Change.address from funext freshAddresses]
      exact changeAddresses
    · intro a ha b hb
      have inOld := (filterMap_address_sublist keeps old).subset ha
      simp only [List.mem_map, List.mem_filter, Bool.not_eq_true', List.any_eq_false,
        beq_iff_eq] at inOld hb
      obtain ⟨o, oOld, rfl⟩ := inOld
      obtain ⟨_, ⟨c, ⟨_, unmatched⟩, rfl⟩, rfl⟩ := hb
      rw [freshAddresses]
      exact fun same ↦ unmatched o oOld same
  intro x
  constructor
  · intro listed
    obtain ⟨v, member, rfl⟩ := List.mem_map.mp listed
    rcases List.mem_append.mp member with kept | added
    · obtain ⟨o, oOld, hfo⟩ := List.mem_filterMap.mp kept
      cases hfind : (changesFor old new).find? (·.address == o.address) with
      | none =>
        rw [keep o hfind] at hfo
        have same := Option.some.inj hfo
        subst same
        have untouched := (findNone o).mp hfind
        by_cases matched : ∃ w ∈ new, w.address = o.address
        · obtain ⟨w, wNew, sameAddress⟩ := matched
          by_cases changed : ∀ x ∈ old, x.address = w.address ∧ x.key = w.key → ¬x.power = w.power
          · exact absurd sameAddress (untouched _ ((memChanges _).mpr (Or.inl ⟨w, ⟨wNew, changed⟩, rfl⟩)))
          · simp only [Classical.not_forall, Classical.not_not] at changed
            obtain ⟨o', o'Old, ⟨address, key⟩, power⟩ := changed
            have same : o' = o :=
              inj_of_nodup_map oldAddresses o'Old oOld (address.trans sameAddress)
            subst same
            exact List.mem_map.mpr ⟨w, wNew, by simp only [strip, address, key, power]⟩
        · simp only [not_exists, not_and] at matched
          exact absurd rfl (untouched _ ((memChanges _).mpr (Or.inr ⟨o, ⟨oOld, matched⟩, rfl⟩)))
      | some c =>
        rw [change o c hfind] at hfo
        split at hfo
        · contradiction
        next nonzero =>
          have same := Option.some.inj hfo
          subst same
          obtain ⟨cIn, cAddress⟩ := findSome o c hfind
          obtain ⟨w, wNew, _, rfl⟩ := positivePart c cIn nonzero
          exact List.mem_map.mpr ⟨w, wNew, by simp only [strip] at cAddress ⊢; rw [cAddress]⟩
    · obtain ⟨c, filtered, rfl⟩ := List.mem_map.mp added
      simp only [List.mem_filter, bne_iff_ne, ne_eq] at filtered
      obtain ⟨w, wNew, _, rfl⟩ := positivePart c filtered.1.1 filtered.1.2
      exact List.mem_map.mpr ⟨w, wNew, by rw [fresh]; rfl⟩
  · intro listed
    obtain ⟨w, wNew, rfl⟩ := List.mem_map.mp listed
    rw [List.map_append, List.mem_append]
    by_cases changed : ∀ x ∈ old, x.address = w.address ∧ x.key = w.key → ¬x.power = w.power
    · have cIn := (memChanges ⟨w.key, w.address, w.power⟩).mpr (Or.inl ⟨w, ⟨wNew, changed⟩, rfl⟩)
      have positive : w.power ≠ 0 := Nat.ne_of_gt (newPositive w wNew)
      by_cases matched : ∃ o ∈ old, o.address = w.address
      · obtain ⟨o, oOld, sameAddress⟩ := matched
        left
        cases hfind : (changesFor old new).find? (·.address == o.address) with
        | none => exact absurd sameAddress.symm ((findNone o).mp hfind _ cIn)
        | some c =>
          obtain ⟨found, foundAddress⟩ := findSome o c hfind
          have same := sameChange found cIn (foundAddress.trans sameAddress)
          subst same
          refine List.mem_map.mpr ⟨{ o with key := w.key, power := w.power },
            List.mem_filterMap.mpr ⟨o, oOld, by simp only [change o _ hfind, positive, ↓reduceIte]⟩,
            ?_⟩
          simp only [strip, sameAddress]
      · right
        simp only [not_exists, not_and] at matched
        refine List.mem_map.mpr ⟨g ⟨w.key, w.address, w.power⟩, List.mem_map.mpr ⟨_, ?_, rfl⟩,
          by rw [fresh]; rfl⟩
        simp only [List.mem_filter, bne_iff_ne, ne_eq, Bool.not_eq_true', List.any_eq_false,
          beq_iff_eq]
        exact ⟨⟨cIn, positive⟩, matched⟩
    · simp only [Classical.not_forall, Classical.not_not] at changed
      obtain ⟨o, oOld, ⟨address, key⟩, power⟩ := changed
      left
      have untouched : ∀ c ∈ changesFor old new, c.address ≠ o.address := by
        intro c cIn same
        rcases (memChanges c).mp cIn with ⟨w', ⟨w'New, changed⟩, rfl⟩ | ⟨o', ⟨o'Old, unmatched⟩, rfl⟩
        · have : w' = w := inj_of_nodup_map newAddresses w'New wNew (same.trans address)
          subst this
          exact changed o oOld ⟨address, key⟩ power
        · exact unmatched w wNew (address.symm.trans same.symm)
      refine List.mem_map.mpr ⟨o, List.mem_filterMap.mpr ⟨o, oOld, keep o ((findNone o).mpr untouched)⟩, ?_⟩
      simp only [strip, address, key, power]


private theorem sum_nonzero : ∀ l : List Change,
    ((l.filter fun c ↦ c.power != 0).map Change.power).sum = (l.map Change.power).sum
  | [] => rfl
  | c :: l => by
    have := sum_nonzero l
    by_cases zero : c.power = 0
    · simp [zero, this]
    · simp [zero, this]

private theorem sum_filter_le (p : Validator → Bool) : ∀ l : List Validator,
    ((l.filter p).map Validator.power).sum ≤ (l.map Validator.power).sum
  | [] => by simp
  | v :: l => by
    have := sum_filter_le p l
    by_cases kept : p v = true <;> simp [kept] <;> omega

/-- The validator-set checks on keys, addresses and powers, which priority arithmetic keeps. -/
private def Shape (xs : List Validator) : Prop :=
  (xs.map Validator.address).Nodup ∧ (xs.map Validator.key).Nodup ∧ total xs ≤ maxPower ∧
    ∀ v ∈ xs, v.key < limit256 ∧ v.address < 2^160 ∧ 0 < v.power

/-- The priority bound every set of a node's run keeps. -/
private def bound : Int := 3 * maxPower + 1

private def Bounded (xs : List Validator) : Prop :=
  ∀ v ∈ xs, -bound ≤ v.priority ∧ v.priority ≤ bound

private theorem strip_map {α : Type} (f : Hash × Nat × Nat → α) (g : Validator → α)
    (same : ∀ v, f (strip v) = g v) (xs : List Validator) : (xs.map strip).map f = xs.map g := by
  rw [List.map_map]
  exact List.map_congr_left fun v _ ↦ same v

private theorem total_of_perm {xs ys : List Validator} (perm : (xs.map strip).Perm (ys.map strip)) :
    total xs = total ys := by
  unfold total
  rw [← strip_map (·.2.2) Validator.power (fun _ ↦ rfl) xs,
    ← strip_map (·.2.2) Validator.power (fun _ ↦ rfl) ys]
  exact (perm.map _).sum_nat

private theorem shape_of_perm {xs ys : List Validator} (perm : (xs.map strip).Perm (ys.map strip))
    (shape : Shape ys) : Shape xs := by
  obtain ⟨addresses, keys, sized, fits⟩ := shape
  refine ⟨?_, ?_, total_of_perm perm ▸ sized, fun v member ↦ ?_⟩
  · rw [← strip_map (·.2.1) Validator.address (fun _ ↦ rfl) xs, (perm.map _).nodup_iff,
      strip_map (·.2.1) Validator.address (fun _ ↦ rfl) ys]
    exact addresses
  · rw [← strip_map (·.1) Validator.key (fun _ ↦ rfl) xs, (perm.map _).nodup_iff,
      strip_map (·.1) Validator.key (fun _ ↦ rfl) ys]
    exact keys
  · obtain ⟨w, wIn, same⟩ := List.mem_map.mp (perm.mem_iff.mp (List.mem_map_of_mem member))
    simp only [strip, Prod.mk.injEq] at same
    rw [← same.1, ← same.2.1, ← same.2.2]
    exact fits w wIn

private theorem nonempty_of_perm {xs ys : List Validator} (perm : (xs.map strip).Perm (ys.map strip))
    (nonempty : ys ≠ []) : xs ≠ [] := by
  intro empty
  have := perm.length_eq
  rw [empty, List.map_nil, List.length_nil, List.length_map] at this
  exact nonempty (List.eq_nil_of_length_eq_zero this.symm)

private theorem bound_le : 2 * bound + 2 * (maxPower : Int) ≤ maxInt := by
  unfold bound maxInt
  rw [maxPower_eq]
  omega

private theorem validMembers_of {xs : List Validator} (shape : Shape xs) (nonempty : xs ≠ [])
    (bounded : Bounded xs) : validMembers xs = true := by
  obtain ⟨addresses, keys, sized, fits⟩ := shape
  have room := bound_le
  simp only [validMembers, decide_eq_true_eq]
  refine ⟨nonempty, addresses, keys, sized, fun v member ↦ ⟨(fits v member).1,
    (fits v member).2.1, (fits v member).2.2, ?_, ?_⟩⟩
  · have := bounded v member
    unfold minInt
    unfold maxInt at room
    omega
  · have := bounded v member
    unfold maxInt at room ⊢
    omega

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

private theorem merged_bounded {old : List Validator} {fresh : List Change}
    (f : Validator → Option Validator) (g : Change → Validator)
    (keepsPriority : ∀ v w, f v = some w → w.priority = v.priority) (oldBounded : Bounded old)
    (freshBounded : ∀ c, -bound ≤ (g c).priority ∧ (g c).priority ≤ bound) :
    Bounded (old.filterMap f ++ fresh.map g) := by
  intro v member
  rcases List.mem_append.mp member with kept | added
  · obtain ⟨o, oOld, found⟩ := List.mem_filterMap.mp kept
    rw [keepsPriority o v found]
    exact oldBounded o oOld
  · obtain ⟨c, _, rfl⟩ := List.mem_map.mp added
    exact freshBounded c

/-- Validation, normalization and ordering after a merge that holds exactly the target. -/
private theorem update_tail {xs new : List Validator} (proposer : Option Nat)
    (perm : (xs.map strip).Perm (new.map strip)) (bounded : Bounded xs) (newShape : Shape new)
    (newNonempty : new ≠ []) :
    ∃ u, (if (!validMembers xs) = true then none
        else (normalize xs).bind fun normalized ↦ some (⟨ordered normalized, proposer⟩ : ValSet)) = some u ∧
      (u.members.map strip).Perm (new.map strip) ∧ Bounded u.members := by
  have shape := shape_of_perm perm newShape
  have nonempty := nonempty_of_perm perm newNonempty
  have room := bound_le
  have sized := shape.2.2.1
  obtain ⟨ys, normalized, ysStrip, ysBounds⟩ := normalize_bounded (bound := bound) nonempty
    (fun v member ↦ (shape.2.2.2 v member).2.2) bounded
    (by unfold maxInt at room ⊢; omega)
  simp only [validMembers_of shape nonempty bounded, Bool.not_true, Bool.false_eq_true,
    ↓reduceIte, normalized, Option.bind_some]
  refine ⟨_, rfl, ?_, fun v member ↦ ?_⟩
  · exact ((ordered_perm ys).map strip).trans (ysStrip ▸ perm)
  · have own := ysBounds v ((ordered_perm ys).mem_iff.mp member)
    unfold bound
    omega

/-- Applying `changesFor old new` to the set `old` yields `new`'s keys, addresses and powers. -/
private theorem update_changesFor {old new : List Validator} (proposer : Option Nat)
    (oldShape : Shape old) (oldBounded : Bounded old) (newShape : Shape new)
    (newNonempty : new ≠ []) :
    ∃ u, update ⟨old, proposer⟩ (changesFor old new) = some u ∧
      (u.members.map strip).Perm (new.map strip) ∧ Bounded u.members := by
  have newPositive : ∀ w ∈ new, 0 < w.power := fun w member ↦ (newShape.2.2.2 w member).2.2
  have changeAddresses := changesFor_addresses oldShape.1 newShape.1
  have valid : changeValid (changesFor old new) = true := by
    simp only [changeValid, decide_eq_true_eq]
    refine ⟨changeAddresses, fun c member ↦ ?_⟩
    rcases (mem_changesFor c).mp member with ⟨w, ⟨wNew, _⟩, rfl⟩ | ⟨o, ⟨oOld, _⟩, rfl⟩
    · have own := newShape.2.2.2 w wNew
      exact ⟨own.1, own.2.1, Nat.le_trans (power_le_total wNew) newShape.2.2.1⟩
    · have own := oldShape.2.2.2 o oOld
      exact ⟨own.1, own.2.1, Nat.zero_le _⟩
  have removals : (changesFor old new).all
      (fun c ↦ c.power != 0 || old.any fun x ↦ x.address == c.address) = true := by
    refine List.all_eq_true.mpr fun c member ↦ ?_
    rcases (mem_changesFor c).mp member with ⟨w, ⟨wNew, _⟩, rfl⟩ | ⟨o, ⟨oOld, _⟩, rfl⟩
    · simp [Nat.ne_of_gt (newPositive w wNew)]
    · simp only [Bool.or_eq_true, List.any_eq_true, beq_iff_eq]
      exact Or.inr ⟨o, oOld, rfl⟩
  have added : (List.map Change.power ((changesFor old new).filter fun c ↦ c.power != 0)).sum ≤
      maxPower := by
    rw [sum_nonzero]
    simp only [changesFor, List.map_append, List.map_map, List.sum_append]
    have zero : ∀ l : List Validator,
        (l.map (Change.power ∘ fun v ↦ (⟨v.key, v.address, 0⟩ : Change))).sum = 0 := by
      intro l; induction l <;> simp_all
    rw [zero]
    exact Nat.le_trans (sum_filter_le _ new) newShape.2.2.1
  simp only [update]
  by_cases empty : changesFor old new = []
  · simp only [empty, ↓reduceIte, Option.pure_def]
    refine ⟨_, rfl, ?_, oldBounded⟩
    have := merged_perm (fun v ↦ some v) (fun c ↦ ⟨c.key, c.address, c.power, 0⟩) oldShape.1
      newShape.1 newPositive (fun _ _ ↦ rfl) (fun v c found ↦ by rw [empty] at found; contradiction)
      (fun _ ↦ rfl)
    simpa [empty] using this
  · simp only [empty, valid, removals, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
      Option.pure_def, Option.bind_eq_bind]
    refine update_tail proposer ?_ ?_ newShape newNonempty
    · exact merged_perm _ _ oldShape.1 newShape.1 newPositive (fun v found ↦ by simp only [found])
        (fun v c found ↦ by simp only [found]) (fun _ ↦ rfl)
    · refine merged_bounded _ _ (fun v w found ↦ ?_) oldBounded (fun c ↦ ?_)
      · split at found
        · cases Option.some.inj found
          rfl
        · split at found
          · contradiction
          · cases Option.some.inj found
            rfl
      · have oldTotal := oldShape.2.2.1
        dsimp only
        simp only [Int.ofNat_eq_natCast]
        unfold bound
        omega

/-- One proposer-priority increment keeps keys, addresses and powers within the run's bound. -/
private theorem increment_bounded {s : ValSet} (shape : Shape s.members)
    (nonempty : s.members ≠ []) (bounded : Bounded s.members) :
    ∃ next, increment s 1 = some next ∧ next.members.map strip = s.members.map strip ∧
      Bounded next.members := by
  have room := bound_le
  have sized := shape.2.2.1
  obtain ⟨ys, normalized, ysStrip, ysBounds⟩ := normalize_bounded (bound := bound) nonempty
    (fun v member ↦ (shape.2.2.2 v member).2.2) bounded (by unfold maxInt at room ⊢; omega)
  have ysNonempty := nonempty_of_perm (List.Perm.of_eq ysStrip) nonempty
  have ysTotal := total_of_perm (List.Perm.of_eq ysStrip)
  obtain ⟨next, rounded, nextStrip, nextBounds⟩ := roundStep_bounded (s := ⟨ys, s.proposer⟩)
    ysNonempty ysTotal ysBounds (by unfold maxInt; rw [maxPower_eq] at sized; omega)
  refine ⟨next, ?_, nextStrip.trans ysStrip, fun v member ↦ ?_⟩
  · simp only [increment, validMembers_of shape nonempty bounded, Nat.lt_add_one, and_self,
      ↓reduceIte, normalized, Option.bind_some]
    exact rounded
  · have own := nextBounds v member
    unfold bound
    omega

private theorem shape_nil : Shape [] :=
  ⟨List.nodup_nil, List.nodup_nil, Nat.zero_le _, fun _ absent ↦ nomatch absent⟩

/-- A commit of FinalizeBlock(H)'s update list toward `new` keeps the set scheduled for H + 1 and
schedules `new`'s keys, addresses and powers for H + 2. -/
private theorem commit_changesFor {s : CommitState} {new : List Validator}
    (shape : Shape s.next.members) (bounded : Bounded s.next.members) (newShape : Shape new)
    (newNonempty : new ≠ []) :
    ∃ t, commit s (changesFor s.next.members new) = some t ∧ t.height = s.height + 1 ∧
      t.current = s.next ∧ (t.next.members.map strip).Perm (new.map strip) ∧
      Shape t.next.members ∧ t.next.members ≠ [] ∧ Bounded t.next.members := by
  obtain ⟨height, current, ⟨members, proposer⟩, last⟩ := s
  dsimp only at shape bounded ⊢
  obtain ⟨updated, update, perm, updatedBounds⟩ :=
    update_changesFor proposer shape bounded newShape newNonempty
  have updatedShape := shape_of_perm perm newShape
  have updatedNonempty := nonempty_of_perm perm newNonempty
  obtain ⟨next, incremented, nextStrip, nextBounds⟩ :=
    increment_bounded updatedShape updatedNonempty updatedBounds
  have nextPerm := (List.Perm.of_eq nextStrip).trans perm
  refine ⟨⟨height + 1, ⟨members, proposer⟩, next, current⟩, ?_, rfl, rfl, nextPerm,
    shape_of_perm nextPerm newShape,
    nonempty_of_perm nextPerm newNonempty, nextBounds⟩
  simp only [commit, update, incremented, Option.bind_eq_bind, Option.bind_some, Option.pure_def]

/-- A genesis over `xs` schedules `xs`'s keys, addresses and powers for its first two heights. -/
private theorem genesis_changes {origin : Nat} {xs : List Validator} (shape : Shape xs)
    (nonempty : xs ≠ []) :
    ∃ g, genesis origin xs = some g ∧ g.height = origin ∧
      (g.current.members.map strip).Perm (xs.map strip) ∧
      (g.next.members.map strip).Perm (xs.map strip) ∧
      Shape g.next.members ∧ g.next.members ≠ [] ∧ Bounded g.next.members := by
  have fromEmpty : xs.map (fun v ↦ (⟨v.key, v.address, v.power⟩ : Change)) = changesFor [] xs := by
    simp [changesFor, List.filter_eq_self.mpr fun _ _ ↦ rfl]
  obtain ⟨updated, update, perm, updatedBounds⟩ :=
    update_changesFor none shape_nil (fun _ absent ↦ nomatch absent) shape nonempty
  have updatedShape := shape_of_perm perm shape
  have updatedNonempty := nonempty_of_perm perm nonempty
  obtain ⟨current, first, currentStrip, currentBounds⟩ :=
    increment_bounded updatedShape updatedNonempty updatedBounds
  have currentPerm := (List.Perm.of_eq currentStrip).trans perm
  obtain ⟨next, second, nextStrip, nextBounds⟩ := increment_bounded
    (shape_of_perm currentPerm shape) (nonempty_of_perm currentPerm nonempty) currentBounds
  have nextPerm := (List.Perm.of_eq nextStrip).trans currentPerm
  refine ⟨⟨origin, current, next, default⟩, ?_, rfl, currentPerm, nextPerm,
    shape_of_perm nextPerm shape,
    nonempty_of_perm nextPerm nonempty, nextBounds⟩
  simp only [genesis, newSet, fromEmpty, update, first, second, Option.bind_eq_bind,
    Option.bind_some, Option.pure_def]

end Etna.Design.ValidatorState

namespace Etna.Design.NodeRun
open PerBlockCommittee (DecisionInput GenerationOrigin Member Rules decision fallback signingSet
  validKey)
open L2StakingProtocol (BlockStartInput ValidatorIdentity advanceValidators blockStart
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

/-- A valid 4.3 set gives CometBFT nonempty validators with distinct keys and addresses. -/
private theorem validators_shape {rules : Rules} {identity : ValidatorIdentity}
    (identityLossless : lossless rules identity) {members : List Member}
    (valid : PerBlockCommittee.validMembers rules members = true) :
    ValidatorState.Shape (identity.validators members) ∧ identity.validators members ≠ [] := by
  simp only [PerBlockCommittee.validMembers, Bool.and_eq_true, decide_eq_true_eq,
    List.all_eq_true, bne_iff_ne, ne_eq] at valid
  obtain ⟨⟨nonempty, _, keys, sized⟩, each⟩ := valid
  have validKeys : ∀ m ∈ members, validKey rules m.key = true := fun m member ↦ (each m member).2
  have nodup := ValidatorState.nodup_of_nodup_map keys
  have injective : ∀ f : Hash → Nat, (∀ a b, validKey rules a = true → validKey rules b = true →
      f a = f b → a = b) → (members.map fun m ↦ f m.key).Nodup := fun f labels ↦
    nodup_map_of_injOn nodup fun a ha b hb same ↦ ValidatorState.inj_of_nodup_map keys ha hb
      (labels _ _ (validKeys a ha) (validKeys b hb) same)
  refine ⟨⟨?_, ?_, ?_, fun v member ↦ ?_⟩, ?_⟩
  · simp only [ValidatorIdentity.validators, List.map_map]
    exact injective identity.address fun a b ha hb ↦ (identityLossless a b ha hb).2.2.2
  · simp only [ValidatorIdentity.validators, List.map_map]
    exact injective identity.keyId fun a b ha hb ↦ (identityLossless a b ha hb).2.2.1
  · simp only [ValidatorState.total, ValidatorIdentity.validators, List.map_map]
    exact sized
  · obtain ⟨m, mIn, rfl⟩ := List.mem_map.mp member
    have labels := identityLossless m.key m.key (validKeys m mIn) (validKeys m mIn)
    exact ⟨labels.1, labels.2.1, Nat.pos_of_ne_zero (each m mIn).1⟩
  · simpa [ValidatorIdentity.validators] using nonempty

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

private theorem weights_of_strip {set : ValidatorState.ValSet} {identity : ValidatorIdentity}
    {members : List Member}
    (perm : (set.members.map ValidatorState.strip).Perm
      ((identity.validators members).map ValidatorState.strip)) :
    (cometWeights set).Perm (weights identity members) := by
  have projected := perm.map fun x : Hash × Nat × Nat ↦ (x.1, x.2.2)
  simpa [cometWeights, weights, ValidatorIdentity.validators, List.map_map, ValidatorState.strip,
    Function.comp_def] using projected

/-- At a state whose set for H + 2 the run can update, a valid target is accepted and scheduled. -/
private theorem advance_accepted {rules : Rules} {identity : ValidatorIdentity}
    (identityLossless : lossless rules identity) {s : CommitState}
    (shape : ValidatorState.Shape s.next.members)
    (bounded : ValidatorState.Bounded s.next.members) {target : List Member}
    (valid : PerBlockCommittee.validMembers rules target = true) :
    ∃ t, advanceValidators identity s target = some t ∧ t.height = s.height + 1 ∧
      t.current = s.next ∧ (cometWeights t.next).Perm (weights identity target) ∧
      ValidatorState.Shape t.next.members ∧ ValidatorState.Bounded t.next.members := by
  obtain ⟨newShape, newNonempty⟩ := validators_shape identityLossless valid
  obtain ⟨t, committed, height, current, perm, shape', -, bounded'⟩ :=
    ValidatorState.commit_changesFor shape bounded newShape newNonempty
  exact ⟨t, committed, height, current, weights_of_strip perm, shape', bounded'⟩

/-- The node's state committed at h agrees with 4.3 on the sets for h + 1 and h + 2, and its set
for h + 2 can take the next update. -/
private def Agrees (rules : Rules) (identity : ValidatorIdentity) (origin : GenerationOrigin)
    (originKeys : List Hash) (inputAt : Nat → Option DecisionInput) (s : CommitState) : Prop :=
  origin.height ≤ s.height ∧
    (∃ current, signingSet rules origin originKeys inputAt (s.height + 1) = some current ∧
      (cometWeights s.current).Perm (weights identity current)) ∧
    (∃ next, signingSet rules origin originKeys inputAt (s.height + 2) = some next ∧
      (cometWeights s.next).Perm (weights identity next)) ∧
    ValidatorState.Shape s.next.members ∧ ValidatorState.Bounded s.next.members

private theorem genesis_agrees {rules : Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {originKeys : List Hash} {genesis : CommitState}
    (identityLossless : lossless rules identity)
    (started : genesisValidators rules identity origin originKeys = some genesis)
    (inputAt : Nat → Option DecisionInput) :
    genesis.height = origin.height ∧ Agrees rules identity origin originKeys inputAt genesis := by
  unfold genesisValidators at started
  obtain ⟨members, opened, made⟩ := Option.bind_eq_some_iff.mp started
  obtain ⟨shape, nonempty⟩ := validators_shape identityLossless (fallback_valid opened)
  obtain ⟨g, made', height, current, next, shape', -, bounded'⟩ :=
    ValidatorState.genesis_changes (origin := origin.height) shape nonempty
  rw [made] at made'
  cases Option.some.inj made'
  have firstTwo := PerBlockCommittee.signingSet_first_two rules origin originKeys inputAt
  rw [opened] at firstTwo
  refine ⟨height, by omega, ⟨members, ?_, weights_of_strip current⟩,
    ⟨members, ?_, weights_of_strip next⟩, shape', bounded'⟩
  · rw [height]; exact firstTwo.1
  · rw [height]; exact firstTwo.2

private theorem step_agrees {rules : Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    (identityLossless : lossless rules identity) {inputAt : Nat → Option DecisionInput}
    {staking : L2Staking.State} {validators next : CommitState} {block : BlockStartInput}
    {result : L2StakingProtocol.BlockStartResult}
    (agrees : Agrees rules identity origin originKeys inputAt validators)
    (started : blockStart rules staking origin validators chainGeneration block = some result)
    (advanced : advanceValidators identity validators result.target = some next)
    (recorded : inputAt next.height =
      some ⟨snapshotWords result.staking.snapshot, block.anchor, block.fallbackKeys⟩) :
    next.height = validators.height + 1 ∧ Agrees rules identity origin originKeys inputAt next := by
  obtain ⟨after, -, ⟨scheduled, atNext, weightsNext⟩, shape, bounded⟩ := agrees
  have decided := blockStart_decides started
  obtain ⟨t, advanced', height, current, weightsTarget, shape', bounded'⟩ :=
    advance_accepted identityLossless shape bounded (decision_valid decided)
  rw [advanced] at advanced'
  cases Option.some.inj advanced'
  refine ⟨height, by omega, ⟨scheduled, ?_, by rw [current]; exact weightsNext⟩,
    ⟨result.target, ?_, weightsTarget⟩, shape', bounded'⟩
  · rw [height]; exact atNext
  · rw [PerBlockCommittee.signingSet_at_hplus2 _ _ _ _ (by omega), recorded]
    rw [height]
    exact decided

private theorem run_heights {rules : Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {chainGeneration : Nat} :
    ∀ {blocks : List BlockStartInput} {staking : L2Staking.State} {validators : CommitState}
      {trace : List NodeBlock},
    nodeRun rules identity origin chainGeneration staking validators blocks = some trace →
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

private theorem run_agrees {rules : Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    (identityLossless : lossless rules identity) {inputAt : Nat → Option DecisionInput} :
    ∀ {blocks : List BlockStartInput} {staking : L2Staking.State} {validators : CommitState}
      {trace : List NodeBlock},
    nodeRun rules identity origin chainGeneration staking validators blocks = some trace →
    Agrees rules identity origin originKeys inputAt validators →
    (∀ b ∈ trace, inputAt b.validators.height = some b.input) →
    ∀ b ∈ trace, Agrees rules identity origin originKeys inputAt b.validators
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
    have nextAgrees := (step_agrees identityLossless agrees started advanced
      (recorded _ List.mem_cons_self)).2
    intro b listed
    rcases List.mem_cons.mp listed with same | inLater
    · rw [same]; exact nextAgrees
    · exact run_agrees identityLossless ranLater nextAgrees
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
private theorem node_agrees {rules : Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {staking : L2Staking.State} {genesis : CommitState} {blocks : List BlockStartInput}
    {trace : List NodeBlock} (identityLossless : lossless rules identity)
    (started : genesisValidators rules identity origin originKeys = some genesis)
    (ran : nodeRun rules identity origin chainGeneration staking genesis blocks = some trace) :
    (genesis :: trace.map NodeBlock.validators).map CommitState.height =
        List.range' origin.height (trace.length + 1) ∧
      ∀ s ∈ genesis :: trace.map NodeBlock.validators,
        Agrees rules identity origin originKeys (nodeInput trace) s := by
  obtain ⟨height, agrees⟩ := genesis_agrees identityLossless started (nodeInput trace)
  have heights := run_heights ran
  rw [height] at heights
  have nodup : (trace.map (·.validators.height)).Nodup := heights ▸ List.nodup_range'
  refine ⟨?_, fun s listed ↦ ?_⟩
  · rw [List.map_cons, List.map_map, List.range'_succ, height]
    exact congrArg _ heights
  · rcases List.mem_cons.mp listed with same | later
    · rw [same]; exact agrees
    · obtain ⟨b, member, rfl⟩ := List.mem_map.mp later
      exact run_agrees identityLossless ran agrees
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

/-- With lossless key labels, CometBFT accepts the generation's genesis: the origin fallback set
at power 1 is both the set for o + 1 and the set for o + 2 (COMM-4.3-9). -/
theorem node_genesis_accepted {rules : Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {originKeys : List Hash} {members : List Member}
    (identityLossless : lossless rules identity)
    (opened : fallback rules origin.fallbackKeysHash originKeys = some members) :
    ∃ genesis, genesisValidators rules identity origin originKeys = some genesis ∧
      genesis.height = origin.height ∧
      (cometWeights genesis.current).Perm (weights identity members) ∧
      (cometWeights genesis.next).Perm (weights identity members) := by
  obtain ⟨shape, nonempty⟩ := validators_shape identityLossless (fallback_valid opened)
  obtain ⟨g, made, height, current, next, -, -, -⟩ :=
    ValidatorState.genesis_changes (origin := origin.height) shape nonempty
  refine ⟨g, ?_, height, weights_of_strip current, weights_of_strip next⟩
  unfold genesisValidators
  rw [opened]
  exact made

/-- At every validator state a node's run reaches, a target that passes `validMembers` is
accepted: FinalizeBlock's update list commits, and the CometBFT set it schedules for H + 2 has
exactly the target's keys and powers, whether it changes some members or replaces all of them
(COMM-4.3-8, COMM-4.3-13, COMM-4.3-13a). -/
theorem node_update_accepted {rules : Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {staking : L2Staking.State} {genesis validators : CommitState}
    {blocks : List BlockStartInput} {trace : List NodeBlock} {target : List Member}
    (identityLossless : lossless rules identity)
    (started : genesisValidators rules identity origin originKeys = some genesis)
    (ran : nodeRun rules identity origin chainGeneration staking genesis blocks = some trace)
    (reached : validators ∈ genesis :: trace.map NodeBlock.validators)
    (valid : PerBlockCommittee.validMembers rules target = true) :
    ∃ next, advanceValidators identity validators target = some next ∧
      next.height = validators.height + 1 ∧ next.current = validators.next ∧
      (cometWeights next.next).Perm (weights identity target) := by
  obtain ⟨-, -, -, shape, bounded⟩ := (node_agrees identityLossless started ran).2 validators reached
  obtain ⟨next, advanced, height, current, perm, -, -⟩ :=
    advance_accepted identityLossless shape bounded valid
  exact ⟨next, advanced, height, current, perm⟩

/-- A node's run of one generation signs every height it reaches with the 4.3 set. The run's
states sit at o through o + n. The state at H − 1 holds the CometBFT set that signs H, and its
keys and powers are those of `signingSet` at H, read over the decision words of the run's own
post-states: the origin fallback for o + 1 and o + 2, then H − 2's decision for each later H,
candidate or fallback (COMM-4.3-1, COMM-4.3-8, COMM-4.3-9, COMM-4.3-16). -/
theorem node_signs_4_3 {rules : Rules} {identity : ValidatorIdentity}
    {origin : GenerationOrigin} {originKeys : List Hash} {chainGeneration : Nat}
    {staking : L2Staking.State} {genesis : CommitState} {blocks : List BlockStartInput}
    {trace : List NodeBlock} (identityLossless : lossless rules identity)
    (started : genesisValidators rules identity origin originKeys = some genesis)
    (ran : nodeRun rules identity origin chainGeneration staking genesis blocks = some trace) :
    (genesis :: trace.map NodeBlock.validators).map CommitState.height =
        List.range' origin.height (trace.length + 1) ∧
      ∀ height, origin.height < height → height ≤ origin.height + trace.length + 1 →
        ∃ s ∈ genesis :: trace.map NodeBlock.validators, s.height + 1 = height ∧
          ∃ members, signingSet rules origin originKeys (nodeInput trace) height = some members ∧
            (cometWeights s.current).Perm (weights identity members) := by
  obtain ⟨heights, agrees⟩ := node_agrees identityLossless started ran
  refine ⟨heights, fun height after within ↦ ?_⟩
  have listed : height - 1 ∈ (genesis :: trace.map NodeBlock.validators).map CommitState.height := by
    rw [heights, List.mem_range'_1]
    omega
  obtain ⟨s, member, sHeight⟩ := List.mem_map.mp listed
  obtain ⟨-, ⟨members, decided, perm⟩, -⟩ := agrees s member
  refine ⟨s, member, by omega, members, ?_, perm⟩
  rw [show height = s.height + 1 by omega]
  exact decided

/-- Under execution equivalence, the guest and the node agree at every landed height: the set
the guest checks at H, read over the landed post-states, is the node's 4.3 set at H, and the
node signed H with a CometBFT set of exactly those keys and powers. Execution equivalence says
each landed block carries the decision words of the node's post-state at its height. The guest
premises are those of `landed_run_covered`. -/
theorem node_signs_landed {rules : PerBlockGuest.BoundaryRules} {verify : PerBlockGuest.VerifyVote}
    {chainId : String} {identity : ValidatorIdentity} {origin : GenerationOrigin}
    {originKeys : List Hash} {chainGeneration : Nat} {staking : L2Staking.State}
    {genesis : CommitState} {blocks : List BlockStartInput} {trace : List NodeBlock}
    {start : LandingSegment.Segment} {run : List LandingSegment.Segment}
    (identityLossless : lossless rules.committee identity)
    (started : genesisValidators rules.committee identity origin originKeys = some genesis)
    (ran : nodeRun rules.committee identity origin chainGeneration staking genesis blocks =
      some trace)
    (setHashInjective : ∀ members others,
      PerBlockCommittee.validMembers rules.committee members = true →
      PerBlockCommittee.validMembers rules.committee others = true →
      rules.hashValidatorSet members = rules.hashValidatorSet others → members = others)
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
          (cometWeights s.current).Perm (weights identity members) := by
  obtain ⟨⟨members, -, guestSet, -⟩, -⟩ := LandingSegment.landed_run_covered setHashInjective
    postStateOpening fromOrigin chained accepted landed
  have nodeSet := signingSet_input guestSet fun input read ↦ by
    obtain ⟨b, member, height, rfl⟩ := landedInput_some read
    rw [← height]
    exact sameExecution b member
  obtain ⟨c, cIn, cHeight⟩ := nodeInput_some (sameExecution blk landed)
  obtain ⟨heights, signs⟩ := node_signs_4_3 identityLossless started ran
  have listed : c.validators.height ∈ (trace.map NodeBlock.validators).map CommitState.height :=
    List.mem_map_of_mem (List.mem_map_of_mem cIn)
  rw [List.map_cons, List.range'_succ] at heights
  rw [(List.cons.inj heights).2, List.mem_range'_1] at listed
  obtain ⟨s, member, sHeight, others, decided, perm⟩ :=
    signs blk.header.height (by omega) (by omega)
  rw [nodeSet] at decided
  cases Option.some.inj decided
  exact ⟨members, guestSet, nodeSet, s, member, sHeight, perm⟩

end Etna.Design.NodeRun
