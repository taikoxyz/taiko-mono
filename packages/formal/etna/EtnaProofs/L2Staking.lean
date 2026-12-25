import EtnaModel.L2Staking

namespace Etna.Design.L2Staking

/-- A miss penalty or forfeiture rounds the exact fixed-rate fraction upwards. -/
theorem rounded_penalty_ceiling (balance bps : Nat) :
    balance * bps ≤ roundedPenalty balance bps * 10000 ∧
      roundedPenalty balance bps * 10000 < balance * bps + 10000 := by
  have rem := Nat.mod_lt (balance * bps + 9999) (by decide : 0 < 10000)
  have div := Nat.mod_add_div (balance * bps + 9999) 10000
  unfold roundedPenalty
  omega

theorem rounded_penalty_bounded (balance bps : Nat) (cap : bps ≤ 10000) :
    roundedPenalty balance bps ≤ balance := by
  have mul := Nat.mul_le_mul_left balance cap
  have ceiling := rounded_penalty_ceiling balance bps
  omega

/-- A validated deployment has a positive penalty interval no larger than the release limit. -/
theorem valid_miss_parameters (config : Config) (unsettled evidenceWindow : Nat)
    (accepted : config.valid unsettled evidenceWindow = true) :
    1 ≤ config.missLimit ∧ config.missLimit ≤ config.missReleaseLimit ∧
      config.missReleaseLimit ≤ 65535 ∧ 0 < config.missSlashBps ∧ config.missSlashBps ≤ 10000 := by
  simp only [Config.valid, decide_eq_true_eq] at accepted
  omega

/-- A successful block start stamps H. A full store captures all 128 seats after penalties
and releases. Otherwise only the height changes. Even a late retry cannot let H select a
snapshot more than 127 blocks old (STAKE-4.2-7, STAKE-4.2-7a). -/
theorem successful_block_start_snapshot {s : State} {height caller generation missBitmap : Nat}
    {systemSucceeded : Bool} {result : Result}
    (ok : blockStartTransition s height caller generation missBitmap systemSucceeded =
      some result) :
    result.state.snapshot.height = height ∧ height < limit48 ∧
      (0 < height → 0 < result.state.snapshot.lastFullStoreHeight) ∧
      height < result.state.snapshot.lastFullStoreHeight + storeInterval ∧
      (if fullStoreDue s height generation then
        result.state.snapshot = buildSnapshot result.state height ∧
          result.state.snapshot.seats.length = seatLimit
       else result.state.snapshot = { s.snapshot with height }) := by
  unfold blockStartTransition at ok
  split at ok
  next checks =>
    simp only [Bool.and_eq_true, decide_eq_true_eq] at checks
    dsimp only at ok
    split at ok
    · cases Option.some.inj ok
      cases due : fullStoreDue s height generation with
      | true =>
        refine ⟨rfl, checks.2.2.1, id,
          Nat.lt_add_of_pos_right (by decide : 0 < storeInterval), rfl, ?_⟩
        simp [updateSnapshot, buildSnapshot, Nat.add_sub_of_le (Nat.min_le_right _ _)]
      | false =>
        unfold fullStoreDue at due
        have within := of_decide_eq_false due
        refine ⟨rfl, checks.2.2.1, fun _ ↦ Nat.pos_of_ne_zero (fun h ↦ within (.inl h)),
          ?_, rfl⟩
        show height < s.snapshot.lastFullStoreHeight + storeInterval
        unfold storeInterval at within ⊢
        omega
    · cases ok
  · cases ok

/-- A successful transaction changes the live ledger while retaining the block-start view. -/
theorem transaction_preserves_snapshot {s : State} {adapters : Adapters} {ctx : Context}
    {action : Action} {result : Result} (ok : execute s adapters ctx action = some result) :
    result.state.snapshot = s.snapshot ∧ result.state.generation = s.generation := by
  unfold execute at ok
  split at ok
  · cases ok
  · obtain ⟨_, _, applied⟩ := Option.bind_eq_some_iff.mp ok
    split at applied
    · cases Option.some.inj applied
      exact ⟨rfl, rfl⟩
    · cases applied

/-- A registrar update writes just the requested flag and emits the requested value, even
when that value was already stored (STAKE-4.1-40b). -/
theorem set_key_allowed_effects {s : State} {adapters : Adapters} {ctx : Context}
    {ckAddr : Nat} {allowed : Bool} {result : Result}
    (ok : execute s adapters ctx (.setKeyAllowed ckAddr allowed) = some result) :
    s.config.registrar ≠ 0 ∧ ctx.caller = s.config.registrar ∧
      result.keyAllowedSet = some (ckAddr, allowed) ∧ result.transfers = [] ∧
      result.state.bonds = s.bonds ∧ result.state.seats = s.seats ∧
      result.state.snapshot = s.snapshot ∧ result.state.minStake = s.minStake ∧
      ∀ addr, keyAllowed result.state addr =
        if addr = ckAddr then allowed else keyAllowed s addr := by
  simp only [execute, transact] at ok
  split at ok
  · cases ok
  split at ok
  next permitted =>
    cases Option.some.inj ok
    refine ⟨permitted.1, permitted.2, rfl, rfl, rfl, rfl, rfl, rfl, fun addr ↦ ?_⟩
    apply Bool.eq_iff_iff.mpr
    cases allowed <;> by_cases same : addr = ckAddr <;> simp [keyAllowed, same]
  · cases ok

/-- A key off the allowlist cannot register or regain a seat by topping up (STAKE-4.1-14a). -/
theorem unlisted_key_cannot_take_seat {s : State} {adapters : Adapters} {ctx : Context}
    {key : Key} (enabled : s.config.registrar ≠ 0) (denied : keyAllowed s key.ckAddr = false) :
    (∀ amount pop, execute s adapters ctx (.register key amount pop) = none) ∧
      ∀ id bond amount, bondAt s id = some bond → bond.key = key → bond.seat = none →
        s.minStake ≤ bond.effStake + amount → execute s adapters ctx (.topUp id amount) = none := by
  constructor
  · intro amount pop
    simp only [execute, transact]
    split
    · rfl
    split
    · rfl
    next valid =>
      have enough := Nat.le_of_not_lt (show ¬ amount < s.minStake from fun low ↦ by
        simp [low] at valid)
      have owner : ctx.caller ≠ 0 := fun zero ↦ by simp [zero] at valid
      simp [keyAllowed] at denied
      simp [seatEligibleBond, eligible, Bond.withdrawn, owner, enough, enabled, keyAllowed, denied]
  · intro id bond amount found same vacant enough
    simp only [execute, transact, found, Option.bind_eq_bind, Option.bind_some]
    split
    · rfl
    split
    next valid =>
      have owner : bond.owner ≠ 0 := by simpa [Bond.withdrawn] using valid.2.1
      simp [seatEligibleBond, eligible, Bond.withdrawn, owner, valid.2.2.1, enough, vacant,
        enabled, same, denied]
    · rfl

/-- The initializer checks the same bounds as genesis and emits the update event. -/
theorem initialize_min_stake (config : Config) (genesis : Bool) :
    initializeStaking config genesis =
      if config.vpUnit ≤ config.minStake ∧ config.minStake < limit256 then
        some {
          state := { config, seats := Array.replicate config.nMax none,
                     minStake := config.minStake }
          minStakeEvents := if genesis then [] else [.minStakeUpdated config.minStake] }
      else none := rfl

/-- Only the DAO can set a uint256 minimum at or above the voting power unit. -/
theorem execute_set_min_stake (s : State) (adapters : Adapters) (ctx : Context) (value : Nat) :
    execute s adapters ctx (.setMinStake value) =
      if ctx.entered = false ∧ ctx.caller = s.config.dao ∧ s.config.vpUnit ≤ value ∧
        value < limit256 then some (applyMinimum s value) else none := by
  simp only [execute, transact]
  cases ctx.entered
  · simp only [Bool.false_eq_true, ite_false, true_and]
    split <;> rfl
  · simp

private theorem stake_bond (s : State) (value id : Nat) :
    (applyMinimum s value).state.bonds[id]? = s.bonds[id]?.map (trimBond value) :=
  Array.getElem?_map

private theorem stake_seat (s : State) (value seat : Nat) :
    liveSeat (applyMinimum s value).state seat =
      (liveSeat s seat).filter fun live ↦ !belowMinimum s value live.bondId := by
  simp only [liveSeat, applyMinimum, Array.getElem?_map]
  cases s.seats[seat]? <;> rfl

/-- A minimum change removes exactly the underfunded seats. Every bond keeps its principal,
key and exit, and the old snapshot outlives the transaction (STAKE-4.1-40a). -/
theorem set_min_stake_effects {s : State} {adapters : Adapters} {ctx : Context}
    {value : Nat} {result : Result}
    (ok : execute s adapters ctx (.setMinStake value) = some result) :
    ctx.caller = s.config.dao ∧ s.config.vpUnit ≤ value ∧ value < limit256 ∧
      result.state.minStake = value ∧ result.state.snapshot = s.snapshot ∧
      result.transfers = [] ∧
      result.minStakeEvents = .minStakeUpdated value ::
        (List.range s.config.nMax).filterMap (fun seat ↦ do
          let id ← bondInSeat s seat
          if belowMinimum s value id then some (.seatReleased id seat) else none) ∧
      (∀ id bond, bondAt s id = some bond → bondAt result.state id =
        some (if bond.effStake < value then { bond with seat := none } else bond)) ∧
      ∀ seat, liveSeat result.state seat =
        (liveSeat s seat).filter fun live ↦ !belowMinimum s value live.bondId := by
  rw [execute_set_min_stake] at ok
  split at ok
  next allowed =>
    obtain ⟨-, caller, lower, upper⟩ := allowed
    cases Option.some.inj ok
    refine ⟨caller, lower, upper, rfl, rfl, rfl, rfl, fun id bond found ↦ ?_,
      stake_seat s value⟩
    change (applyMinimum s value).state.bonds[id]? = _
    rw [stake_bond, show s.bonds[id]? = some bond from found]
    rfl
  · cases ok

/-! ### The ledger along any run of calls -/

private theorem index_lt {α : Type} {xs : Array α} {i : Nat} {a : α} (found : xs[i]? = some a) :
    i < xs.size :=
  (Array.getElem?_eq_some_iff.mp found).1

private theorem set_self {bonds : Array Bond} {id : Nat} {placed : Bond}
    (inside : id < bonds.size) :
    (bonds.setIfInBounds id placed)[id]? = some placed := by
  rw [Array.getElem?_setIfInBounds, ite_eq_left rfl, ite_eq_left inside]

private theorem set_other {bonds : Array Bond} {id other : Nat} {placed : Bond}
    (differ : id ≠ other) :
    (bonds.setIfInBounds id placed)[other]? = bonds[other]? := by
  rw [Array.getElem?_setIfInBounds, ite_eq_right differ]

/-- A bond read after a write of bond `id` is the written one or another id's old bond. -/
private theorem set_cases {bonds : Array Bond} {id other : Nat} {placed bond : Bond}
    (read : (bonds.setIfInBounds id placed)[other]? = some bond) :
    (other = id ∧ bond = placed) ∨ (other ≠ id ∧ bonds[other]? = some bond) := by
  by_cases same : id = other
  · subst same
    rw [Array.getElem?_setIfInBounds, ite_eq_left rfl] at read
    by_cases inside : id < bonds.size
    · rw [ite_eq_left inside] at read
      exact Or.inl ⟨rfl, (Option.some.inj read).symm⟩
    · rw [ite_eq_right inside] at read
      cases read
  · rw [set_other same] at read
    exact Or.inr ⟨fun equal ↦ same equal.symm, read⟩

private theorem liveSeat_lt {s : State} {seat : Nat} {occupant : LiveSeat}
    (live : liveSeat s seat = some occupant) : seat < s.seats.size := by
  unfold liveSeat at live
  cases found : s.seats[seat]? with
  | none => rw [found] at live; cases live
  | some _ => exact index_lt found

private theorem liveSeat_writeSeat (s : State) (k seat : Nat) (occupant : Option LiveSeat) :
    liveSeat (writeSeat s k occupant) seat =
      if k = seat then (if k < s.seats.size then occupant else none) else liveSeat s seat := by
  unfold liveSeat writeSeat
  rw [Array.getElem?_setIfInBounds]
  by_cases same : k = seat
  · subst same
    by_cases inside : k < s.seats.size <;> simp [inside]
  · simp [same]

private theorem releaseSeat_frame (s : State) (id : Nat) (bond : Bond) :
    (releaseSeat s id bond).bonds = s.bonds.setIfInBounds id { bond with seat := none } ∧
      (releaseSeat s id bond).seats.size = s.seats.size ∧
      (releaseSeat s id bond).config = s.config ∧ (releaseSeat s id bond).snapshot = s.snapshot ∧
      (releaseSeat s id bond).generation = s.generation := by
  unfold releaseSeat
  split <;> simp [writeSeat, writeBond]

private theorem releaseSeat_minStake (s : State) (id : Nat) (bond : Bond) :
    (releaseSeat s id bond).minStake = s.minStake := by
  unfold releaseSeat
  split <;> rfl

private theorem liveSeat_releaseSeat (s : State) (id : Nat) (bond : Bond) (seat : Nat) :
    liveSeat (releaseSeat s id bond) seat =
      if bond.seat = some seat then none else liveSeat s seat := by
  cases held : bond.seat with
  | none =>
    simp only [releaseSeat, held, reduceCtorEq, ite_false]
    rfl
  | some k =>
    simp only [releaseSeat, held, liveSeat_writeSeat, Option.some.injEq]
    by_cases same : k = seat
    · rw [ite_eq_left same, ite_eq_left same]
      split <;> rfl
    · rw [ite_eq_right same, ite_eq_right same]
      rfl

private theorem bondForKey_view (s : State) (address : Nat) :
    bondForKey s address = (s.bonds.map Bond.key).findIdx? (·.ckAddr == address) := by
  rw [Array.findIdx?_map]
  rfl

private theorem keys_set {bonds : Array Bond} {id : Nat} {placed : Bond}
    (sameKey : ∀ old, bonds[id]? = some old → placed.key = old.key) :
    (bonds.setIfInBounds id placed).map Bond.key = bonds.map Bond.key := by
  apply Array.ext_getElem?
  intro i
  simp only [Array.getElem?_map, Array.getElem?_setIfInBounds]
  by_cases same : id = i
  · subst same
    by_cases inside : id < bonds.size
    · rw [ite_eq_left rfl, ite_eq_left inside, Array.getElem?_eq_getElem inside]
      simp [sameKey _ (Array.getElem?_eq_getElem inside)]
    · simp [inside]
  · simp [same]

/-- A write of bond `id` that keeps its key keeps every key lookup. -/
private theorem bondForKey_set {s t : State} {id : Nat} {old placed : Bond}
    (found : s.bonds[id]? = some old) (sameKey : placed.key = old.key)
    (bonds : t.bonds = s.bonds.setIfInBounds id placed) (address : Nat) :
    bondForKey t address = bondForKey s address := by
  rw [bondForKey_view, bondForKey_view, bonds,
    keys_set fun other read ↦ by rw [found] at read; cases read; exact sameKey]

/-- A sound ledger. The seat table has `n_max` entries. A live seat's bond exists, records that
seat and is eligible, and a bond that records a seat holds it there. A withdrawn bond holds
nothing. Every bond was created by a registration the adapter accepted, and its key looks up
its own id. -/
private structure Core (adapters : Adapters) (s : State) : Prop where
  size : s.seats.size = s.config.nMax
  occupied : ∀ (seat : Nat) (occupant : LiveSeat), liveSeat s seat = some occupant →
    ∃ bond : Bond, s.bonds[occupant.bondId]? = some bond ∧ bond.seat = some seat ∧
      eligible s.minStake bond = true
  recorded : ∀ (id : Nat) (bond : Bond) (seat : Nat), s.bonds[id]? = some bond →
    bond.seat = some seat → ∃ occupant : LiveSeat, liveSeat s seat = some occupant ∧
      occupant.bondId = id
  drained : ∀ (id : Nat) (bond : Bond), s.bonds[id]? = some bond → bond.withdrawn = true →
    bond.effStake = 0
  keys : ∀ (id : Nat) (bond : Bond), s.bonds[id]? = some bond →
    (∃ caller pop, adapters.registerOK caller bond.key pop = true) ∧
      bondForKey s bond.key.ckAddr = some id
  minimum : s.minStake = s.config.minStake ∨
    (s.config.vpUnit ≤ s.minStake ∧ s.minStake < limit256)

private theorem core_frame {adapters : Adapters} {s t : State} (core : Core adapters s)
    (config : t.config = s.config) (bonds : t.bonds = s.bonds) (seats : t.seats = s.seats)
    (minimum : t.minStake = s.minStake) : Core adapters t := by
  obtain ⟨tc, tb, ts, tg, tn, tm, ta⟩ := t
  obtain ⟨sc, sb, ss, sg, sn, sm, sa⟩ := s
  simp only at config bonds seats minimum
  subst config bonds seats minimum
  exact ⟨core.size, core.occupied, core.recorded, core.drained, core.keys, core.minimum⟩

/-- The bond a live seat holds is the stored bond that records the seat. -/
private theorem seated_bond {adapters : Adapters} {s : State} {id seat : Nat} {bond : Bond}
    (core : Core adapters s) (found : s.bonds[id]? = some bond) (held : bond.seat = some seat) :
    eligible s.minStake bond = true := by
  obtain ⟨occupant, live, own⟩ := core.recorded id bond seat found held
  obtain ⟨other, at', -, ok⟩ := core.occupied seat occupant live
  rw [own, found] at at'
  cases at'
  exact ok

private theorem keys_written {adapters : Adapters} {s t : State} {id : Nat} {old placed : Bond}
    (core : Core adapters s) (found : s.bonds[id]? = some old) (sameKey : placed.key = old.key)
    (bonds : t.bonds = s.bonds.setIfInBounds id placed) :
    ∀ j bond, t.bonds[j]? = some bond →
      (∃ caller pop, adapters.registerOK caller bond.key pop = true) ∧
        bondForKey t bond.key.ckAddr = some j := by
  intro j bond read
  rw [bondForKey_set found sameKey bonds]
  rw [bonds] at read
  rcases set_cases read with ⟨rfl, rfl⟩ | ⟨-, read⟩
  · rw [sameKey]
    exact core.keys _ _ found
  · exact core.keys _ _ read

private theorem core_writeBond {adapters : Adapters} {s : State} {id : Nat} {old bond : Bond}
    (core : Core adapters s) (found : s.bonds[id]? = some old) (sameKey : bond.key = old.key)
    (sameSeat : bond.seat = old.seat)
    (stays : ∀ seat, bond.seat = some seat → eligible s.minStake bond = true)
    (drained : bond.withdrawn = true → bond.effStake = 0) :
    Core adapters (writeBond s id bond) := by
  have inside := index_lt found
  refine ⟨core.size, fun seat occupant live ↦ ?_, fun j b seat read held ↦ ?_,
    fun j b read withdrawn ↦ ?_, keys_written core found sameKey rfl, core.minimum⟩
  · obtain ⟨b, read, held, ok⟩ := core.occupied seat occupant live
    by_cases same : id = occupant.bondId
    · subst same
      rw [found] at read
      cases read
      exact ⟨bond, set_self inside, sameSeat.trans held, stays seat (sameSeat.trans held)⟩
    · exact ⟨b, (set_other same).trans read, held, ok⟩
  · rcases set_cases read with ⟨rfl, rfl⟩ | ⟨-, read⟩
    · exact core.recorded _ _ seat found (sameSeat ▸ held)
    · exact core.recorded _ _ seat read held
  · rcases set_cases read with ⟨rfl, rfl⟩ | ⟨-, read⟩
    · exact drained withdrawn
    · exact core.drained _ _ read withdrawn

private theorem core_releaseSeat {adapters : Adapters} {s : State} {id : Nat} {old bond : Bond}
    (core : Core adapters s) (found : s.bonds[id]? = some old) (sameKey : bond.key = old.key)
    (sameSeat : bond.seat = old.seat) (drained : bond.withdrawn = true → bond.effStake = 0) :
    Core adapters (releaseSeat s id bond) := by
  obtain ⟨bonds, size, config, -, -⟩ := releaseSeat_frame s id bond
  have otherSeat : ∀ seat occupant, liveSeat s seat = some occupant → occupant.bondId ≠ id →
      bond.seat ≠ some seat := by
    intro seat occupant live other held
    obtain ⟨own, ownLive, ownId⟩ := core.recorded id old seat found (sameSeat ▸ held)
    rw [live] at ownLive
    cases ownLive
    exact other ownId
  refine ⟨by rw [size, config]; exact core.size, fun seat occupant live ↦ ?_,
    fun j b seat read held ↦ ?_, fun j b read withdrawn ↦ ?_,
    keys_written (placed := { bond with seat := none }) core found sameKey bonds,
    by rw [releaseSeat_minStake, config]; exact core.minimum⟩
  · rw [liveSeat_releaseSeat] at live
    by_cases cleared : bond.seat = some seat
    · rw [ite_eq_left cleared] at live
      cases live
    · rw [ite_eq_right cleared] at live
      obtain ⟨b, read, held, ok⟩ := core.occupied seat occupant live
      have other : id ≠ occupant.bondId := by
        intro same
        subst same
        rw [found] at read
        cases read
        exact cleared (sameSeat.trans held)
      exact ⟨b, by rw [bonds, set_other other]; exact read, held,
        by rw [releaseSeat_minStake]; exact ok⟩
  · rw [bonds] at read
    rcases set_cases read with ⟨rfl, rfl⟩ | ⟨other, read⟩
    · cases held
    · obtain ⟨occupant, live, own⟩ := core.recorded j b seat read held
      refine ⟨occupant, ?_, own⟩
      rw [liveSeat_releaseSeat, ite_eq_right (otherSeat seat occupant live (own ▸ other))]
      exact live
  · rw [bonds] at read
    rcases set_cases read with ⟨rfl, rfl⟩ | ⟨-, read⟩
    · exact drained withdrawn
    · exact core.drained _ _ read withdrawn

/-- Taking a seat keeps a sound ledger sound. The result writes bond `id` with only its seat
changed, and every live seat is one the ledger had or is new with no misses. -/
private theorem core_seatEligibleBond {adapters : Adapters} {s t : State} {id : Nat}
    {old bond : Bond} (core : Core adapters s) (found : s.bonds[id]? = some old)
    (sameKey : bond.key = old.key) (sameSeat : bond.seat = old.seat)
    (stays : ∀ seat, bond.seat = some seat → eligible s.minStake bond = true)
    (drained : bond.withdrawn = true → bond.effStake = 0)
    (seated : seatEligibleBond s id bond = some t) :
    Core adapters t ∧ t.config = s.config ∧ t.snapshot = s.snapshot ∧
      t.generation = s.generation ∧
      (∃ slot, t.bonds = s.bonds.setIfInBounds id { bond with seat := slot }) ∧
      ∀ seat occupant, liveSeat t seat = some occupant →
        liveSeat s seat = some occupant ∨ occupant.misses = 0 := by
  have inside := index_lt found
  unfold seatEligibleBond at seated
  split at seated
  next admitted =>
    split at seated
    · cases seated
    obtain ⟨k, vacant, seated⟩ := Option.bind_eq_some_iff.mp seated
    cases Option.some.inj seated
    simp only [Bool.and_eq_true, Option.isNone_iff_eq_none] at admitted
    obtain ⟨ok, unseated⟩ := admitted
    obtain ⟨kInside, kVacant, -⟩ := Array.findIdx?_eq_some_iff_getElem.mp vacant
    have empty : liveSeat s k = none := by
      unfold liveSeat
      rw [Array.getElem?_eq_getElem kInside]
      cases slot : s.seats[k] with
      | none => rfl
      | some _ => rw [slot] at kVacant; cases kVacant
    have noOccupant : ∀ seat occupant, liveSeat s seat = some occupant → occupant.bondId ≠ id := by
      intro seat occupant live same
      obtain ⟨b, read, held, -⟩ := core.occupied seat occupant live
      rw [same, found] at read
      cases read
      rw [← sameSeat, unseated] at held
      cases held
    have liveAt : ∀ seat, liveSeat (writeSeat (writeBond s id { bond with seat := some k }) k
        (some ⟨id, 0⟩)) seat = if k = seat then some ⟨id, 0⟩ else liveSeat s seat := by
      intro seat
      rw [liveSeat_writeSeat]
      by_cases same : k = seat
      · rw [ite_eq_left same, ite_eq_left same]
        exact ite_eq_left kInside
      · rw [ite_eq_right same, ite_eq_right same]
        rfl
    refine ⟨⟨by simpa [writeSeat, writeBond] using core.size, fun seat occupant live ↦ ?_,
      fun j b seat read held ↦ ?_, fun j b read withdrawn ↦ ?_,
      keys_written (placed := { bond with seat := some k }) core found sameKey rfl,
      core.minimum⟩, rfl, rfl, rfl, ⟨some k, rfl⟩,
      fun seat occupant live ↦ ?_⟩
    · rw [liveAt] at live
      by_cases same : k = seat
      · rw [ite_eq_left same] at live
        cases live
        subst same
        exact ⟨{ bond with seat := some k }, set_self inside, rfl, ok⟩
      · rw [ite_eq_right same] at live
        obtain ⟨b, read, held, ok'⟩ := core.occupied seat occupant live
        exact ⟨b, (set_other (noOccupant seat occupant live).symm).trans read, held, ok'⟩
    · rcases set_cases read with ⟨rfl, rfl⟩ | ⟨other, read⟩
      · cases held
        exact ⟨⟨j, 0⟩, by rw [liveAt, ite_eq_left rfl], rfl⟩
      · obtain ⟨occupant, live, own⟩ := core.recorded j b seat read held
        have differ : k ≠ seat := by
          intro same
          subst same
          rw [empty] at live
          cases live
        exact ⟨occupant, by rw [liveAt, ite_eq_right differ]; exact live, own⟩
    · rcases set_cases read with ⟨rfl, rfl⟩ | ⟨-, read⟩
      · exact drained withdrawn
      · exact core.drained _ _ read withdrawn
    · rw [liveAt] at live
      by_cases same : k = seat
      · rw [ite_eq_left same] at live
        cases live
        exact Or.inr rfl
      · rw [ite_eq_right same] at live
        exact Or.inl live
  next =>
    cases Option.some.inj seated
    exact ⟨core_writeBond core found sameKey sameSeat stays drained, rfl, rfl, rfl,
      ⟨bond.seat, rfl⟩, fun seat occupant live ↦ Or.inl live⟩

private theorem core_push {adapters : Adapters} {s : State} {bond : Bond} {caller pop : Nat}
    (core : Core adapters s) (unseated : bond.seat = none) (unwithdrawn : bond.withdrawn = false)
    (fresh : bondForKey s bond.key.ckAddr = none)
    (accepted : adapters.registerOK caller bond.key pop = true) :
    Core adapters { s with bonds := s.bonds.push bond } := by
  have lookup : ∀ address, bondForKey { s with bonds := s.bonds.push bond } address =
      (bondForKey s address).or
        (if bond.key.ckAddr == address then some s.bonds.size else none) := by
    intro address
    unfold bondForKey
    rw [Array.findIdx?_push]
  have before : ∀ (j : Nat) (b : Bond), s.bonds[j]? = some b →
      (s.bonds.push bond)[j]? = some b := by
    intro j b read
    rw [Array.getElem?_push, ite_eq_right (Nat.ne_of_lt (index_lt read))]
    exact read
  have cases' : ∀ (j : Nat) (b : Bond), (s.bonds.push bond)[j]? = some b →
      (j = s.bonds.size ∧ b = bond) ∨ s.bonds[j]? = some b := by
    intro j b read
    rw [Array.getElem?_push] at read
    by_cases last : j = s.bonds.size
    · rw [ite_eq_left last] at read
      exact Or.inl ⟨last, (Option.some.inj read).symm⟩
    · rw [ite_eq_right last] at read
      exact Or.inr read
  refine ⟨core.size, fun seat occupant live ↦ ?_, fun j b seat read held ↦ ?_,
    fun j b read withdrawn ↦ ?_, fun j b read ↦ ?_, core.minimum⟩
  · obtain ⟨b, read, held, ok⟩ := core.occupied seat occupant live
    exact ⟨b, before _ _ read, held, ok⟩
  · rcases cases' j b read with ⟨-, rfl⟩ | read
    · rw [unseated] at held
      cases held
    · exact core.recorded j b seat read held
  · rcases cases' j b read with ⟨-, rfl⟩ | read
    · rw [unwithdrawn] at withdrawn
      cases withdrawn
    · exact core.drained j b read withdrawn
  · rcases cases' j b read with ⟨rfl, rfl⟩ | read
    · refine ⟨⟨caller, pop, accepted⟩, ?_⟩
      rw [lookup, fresh]
      simp
    · obtain ⟨registered, own⟩ := core.keys j b read
      refine ⟨registered, ?_⟩
      rw [lookup, own]
      rfl

/-- `old`'s key stays. Its exit stays or becomes the lower of the old one and `height`. The
forfeiture flag is never reset and is set only with that exit. A withdrawal is never undone,
and a new one keeps the exit and comes `delay` blocks or more after it. -/
private def Moves (delay height : Nat) (old new : Bond) : Prop :=
  new.key = old.key ∧
    (new.exitHeight = old.exitHeight ∨ new.exitHeight = min old.exitHeight height) ∧
    (old.forfeited = true → new.forfeited = true) ∧
    (new.forfeited = true → old.forfeited = true ∨ new.exitHeight = min old.exitHeight height) ∧
    (old.withdrawn = true → new.withdrawn = true) ∧
    (new.withdrawn = true → old.withdrawn = true ∨
      new.exitHeight = old.exitHeight ∧ old.exitHeight + delay ≤ height)

/-- Every bond of `before` is in `after` at its id, moved by `Moves`, and every bond `after` adds
is unforfeited. -/
private def Grows (delay height : Nat) (before after : Array Bond) : Prop :=
  (∀ (id : Nat) old, before[id]? = some old →
    ∃ new, after[id]? = some new ∧ Moves delay height old new) ∧
  ∀ (id : Nat) bond, after[id]? = some bond → before.size ≤ id → bond.forfeited = false

private theorem moves_of {delay height : Nat} {old new : Bond} (key : new.key = old.key)
    (exit : new.exitHeight = old.exitHeight ∨ new.exitHeight = min old.exitHeight height)
    (forfeited : new.forfeited = old.forfeited ∨
      new.forfeited = true ∧ new.exitHeight = min old.exitHeight height)
    (withdrawn : new.withdrawn = old.withdrawn) : Moves delay height old new := by
  refine ⟨key, exit, fun was ↦ ?_, fun now ↦ ?_, fun was ↦ by rw [withdrawn]; exact was,
    fun now ↦ Or.inl (by rw [← withdrawn]; exact now)⟩
  · rcases forfeited with same | ⟨set, -⟩
    · rw [same]; exact was
    · exact set
  · rcases forfeited with same | ⟨-, exitIs⟩
    · exact Or.inl (by rw [← same]; exact now)
    · exact Or.inr exitIs

private theorem grows_set {delay height : Nat} {bonds : Array Bond} {id : Nat} {old placed : Bond}
    (found : bonds[id]? = some old) (moved : Moves delay height old placed) :
    Grows delay height bonds (bonds.setIfInBounds id placed) := by
  refine ⟨fun i prior read ↦ ?_, fun i bond read late ↦ ?_⟩
  · by_cases same : id = i
    · subst same
      rw [found] at read
      cases read
      exact ⟨placed, set_self (index_lt found), moved⟩
    · exact ⟨prior, (set_other same).trans read, moves_of rfl (Or.inl rfl) (Or.inl rfl) rfl⟩
  · have := index_lt read
    simp only [Array.size_setIfInBounds] at this
    omega

private theorem grows_refl (delay height : Nat) (bonds : Array Bond) :
    Grows delay height bonds bonds :=
  ⟨fun _ old read ↦ ⟨old, read, moves_of rfl (Or.inl rfl) (Or.inl rfl) rfl⟩,
    fun _ _ read late ↦ absurd (index_lt read) (Nat.not_lt_of_le late)⟩

private theorem stake_set : ∀ (bonds : List Bond) (id : Nat) (old placed : Bond),
    bonds[id]? = some old →
      ((bonds.set id placed).map Bond.effStake).sum + old.effStake =
        (bonds.map Bond.effStake).sum + placed.effStake
  | [], _, _, _, found => by simp at found
  | head :: tail, 0, old, placed, found => by
    simp only [List.getElem?_cons_zero, Option.some.injEq] at found
    subst found
    simp only [List.set_cons_zero, List.map_cons, List.sum_cons]
    omega
  | head :: tail, id + 1, old, placed, found => by
    simp only [List.getElem?_cons_succ] at found
    have := stake_set tail id old placed found
    simp only [List.set_cons_succ, List.map_cons, List.sum_cons]
    omega

private theorem principal_set {s t : State} {id : Nat} {old placed : Bond}
    (found : s.bonds[id]? = some old) (bonds : t.bonds = s.bonds.setIfInBounds id placed) :
    principal t + old.effStake = principal s + placed.effStake := by
  unfold principal
  rw [bonds, Array.toList_setIfInBounds]
  exact stake_set _ _ _ _ (by rw [Array.getElem?_toList]; exact found)

private theorem paidOut_append : ∀ (first second : List Transfer),
    paidOut (first ++ second) = paidOut first + paidOut second
  | [], _ => by simp [paidOut]
  | .pay _ amount :: rest, second => by
    simp only [List.cons_append, paidOut, paidOut_append rest second]
    omega
  | .receive _ _ :: rest, second => by
    simp only [List.cons_append, paidOut, paidOut_append rest second]

private theorem paidIn_append : ∀ (first second : List Transfer),
    paidIn (first ++ second) = paidIn first + paidIn second
  | [], _ => by simp [paidIn]
  | .receive _ amount :: rest, second => by
    simp only [List.cons_append, paidIn, paidIn_append rest second]
    omega
  | .pay _ _ :: rest, second => by
    simp only [List.cons_append, paidIn, paidIn_append rest second]

private theorem paidOut_reverse : ∀ transfers : List Transfer,
    paidOut transfers.reverse = paidOut transfers
  | [] => rfl
  | transfer :: rest => by
    rw [List.reverse_cons, paidOut_append, paidOut_reverse rest]
    cases transfer <;> simp only [paidOut] <;> omega

private theorem paidIn_reverse : ∀ transfers : List Transfer,
    paidIn transfers.reverse = paidIn transfers
  | [] => rfl
  | transfer :: rest => by
    rw [List.reverse_cons, paidIn_append, paidIn_reverse rest]
    cases transfer <;> simp only [paidIn] <;> omega

/-- The rates that deduct from a bond never take more than it holds. -/
private def Bounded (c : Config) : Prop :=
  c.slashBountyBps ≤ 10000 ∧ c.forfeitBps ≤ 10000 ∧ c.missSlashBps ≤ 10000

private theorem frame_eq {s t : State} (config : t.config = s.config)
    (generation : t.generation = s.generation) (snapshot : t.snapshot = s.snapshot) :
    { s with bonds := t.bonds, seats := t.seats, minStake := t.minStake,
             allowedKeys := t.allowedKeys } = t := by
  obtain ⟨tc, tb, ts, tg, tn, tm, ta⟩ := t
  obtain ⟨sc, sb, ss, sg, sn, sm, sa⟩ := s
  simp only at config generation snapshot
  subst config generation snapshot
  rfl

private theorem trimmed_fields (value : Nat) (bond : Bond) :
    (trimBond value bond).key = bond.key ∧
      (trimBond value bond).effStake = bond.effStake ∧
      (trimBond value bond).exitHeight = bond.exitHeight ∧
      (trimBond value bond).forfeited = bond.forfeited ∧
      (trimBond value bond).withdrawn = bond.withdrawn := by
  unfold trimBond
  split <;> exact ⟨rfl, rfl, rfl, rfl, rfl⟩

private theorem core_applyMinimum {adapters : Adapters} {s : State} {value : Nat}
    (core : Core adapters s) (bounds : s.config.vpUnit ≤ value ∧ value < limit256) :
    Core adapters (applyMinimum s value).state := by
  refine ⟨by simpa [applyMinimum] using core.size, fun seat occupant live ↦ ?_,
    fun id bond seat read held ↦ ?_, fun id bond read withdrawn ↦ ?_, fun id bond read ↦ ?_,
    Or.inr bounds⟩
  · rw [stake_seat] at live
    obtain ⟨prior, keep⟩ := Option.filter_eq_some_iff.mp live
    obtain ⟨bond, found, held, ok⟩ := core.occupied seat occupant prior
    simp [belowMinimum, bondAt, found] at keep
    refine ⟨bond, ?_, held, ?_⟩
    · rw [stake_bond, found]
      simp [trimBond, Nat.not_lt.mpr keep]
    · simp only [eligible, decide_eq_true_eq] at ok ⊢
      exact ⟨ok.1, ok.2.1, keep⟩
  · rw [stake_bond] at read
    obtain ⟨old, found, rfl⟩ := Option.map_eq_some_iff.mp read
    unfold trimBond at held
    split at held
    · cases held
    next enough =>
      obtain ⟨occupant, live, own⟩ := core.recorded id old seat found held
      refine ⟨occupant, ?_, own⟩
      rw [stake_seat]
      exact Option.filter_eq_some_iff.mpr ⟨live, by simp [belowMinimum, own, bondAt, found, enough]⟩
  · rw [stake_bond] at read
    obtain ⟨old, found, rfl⟩ := Option.map_eq_some_iff.mp read
    obtain ⟨-, stake, -, -, status⟩ := trimmed_fields value old
    rw [status] at withdrawn
    exact stake.trans (core.drained _ _ found withdrawn)
  · rw [stake_bond] at read
    obtain ⟨old, found, rfl⟩ := Option.map_eq_some_iff.mp read
    rw [(trimmed_fields value old).1, bondForKey_view]
    have keys : (applyMinimum s value).state.bonds.map Bond.key = s.bonds.map Bond.key := by
      simp only [applyMinimum, Array.map_map]
      exact congrArg (fun f ↦ s.bonds.map f) (funext fun bond ↦ (trimmed_fields value bond).1)
    rw [keys, ← bondForKey_view]
    exact core.keys id old found

/-- What one successful transaction does to a sound ledger. -/
private theorem transact_spec {adapters : Adapters} {s : State} {ctx : Context}
    {action : Action} {result : Result} (core : Core adapters s)
    (done : transact s adapters ctx action = some result) :
    Core adapters result.state ∧ result.state.config = s.config ∧
      result.state.snapshot = s.snapshot ∧ result.state.generation = s.generation ∧
      Grows s.config.withdrawalDelay ctx.height s.bonds result.state.bonds ∧
      (Bounded s.config → paidOut result.transfers + principal result.state =
        paidIn result.transfers + principal s) ∧
      ∀ seat occupant, liveSeat result.state seat = some occupant →
        liveSeat s seat = some occupant ∨ occupant.misses = 0 := by
  cases action with
  | setKeyAllowed ckAddr allowed =>
    simp only [transact] at done
    split at done
    · cases Option.some.inj done
      exact ⟨core_frame core rfl rfl rfl rfl, rfl, rfl, rfl, grows_refl _ _ _, fun _ ↦ rfl,
        fun _ _ live ↦ Or.inl live⟩
    · cases done
  | setMinStake value =>
    simp only [transact] at done
    split at done
    next allowed =>
      cases Option.some.inj done
      refine ⟨core_applyMinimum core allowed.2, rfl, rfl, rfl,
        ⟨fun id old read ↦ ?_, fun id bond read late ↦ ?_⟩, fun _ ↦ ?_, fun seat occupant live ↦ ?_⟩
      · obtain ⟨key, -, exit, flag, status⟩ := trimmed_fields value old
        exact ⟨trimBond value old, by rw [stake_bond, read]; rfl,
          moves_of key (Or.inl exit) (Or.inl flag) status⟩
      · have inside := index_lt read
        simp only [applyMinimum, Array.size_map] at inside
        omega
      · simp only [applyMinimum, paidOut, paidIn, principal, Array.toList_map, List.map_map]
        have same : Bond.effStake ∘ trimBond value = Bond.effStake :=
          funext fun bond ↦ (trimmed_fields value bond).2.1
        rw [same]
      · rw [stake_seat] at live
        exact Or.inl (Option.filter_eq_some_iff.mp live).1
    · cases done
  | register key amount pop =>
    unfold transact at done
    dsimp only at done
    split at done
    · cases done
    next rejected =>
      obtain ⟨updated, seated, done⟩ := Option.bind_eq_some_iff.mp done
      cases Option.some.inj done
      have fresh : bondForKey s key.ckAddr = none := by
        cases found : bondForKey s key.ckAddr with
        | none => rfl
        | some _ => simp [found] at rejected
      have registered : adapters.registerOK ctx.caller key pop = true := by
        cases ok : adapters.registerOK ctx.caller key pop with
        | true => rfl
        | false => simp [ok] at rejected
      have owner : (ctx.caller == 0) = false := by
        cases zero : ctx.caller == 0 with
        | false => rfl
        | true => simp [zero] at rejected
      have pushed := core_push (bond := { key, owner := ctx.caller, effStake := amount })
        core rfl owner fresh registered
      obtain ⟨updatedCore, updatedConfig, updatedSnapshot, updatedGeneration, ⟨slot, updatedBonds⟩,
        updatedSeats⟩ := core_seatEligibleBond pushed Array.getElem?_push_size rfl rfl
          (fun _ held ↦ by cases held) (fun withdrawn ↦ by cases owner.symm.trans withdrawn) seated
      refine ⟨updatedCore, updatedConfig, updatedSnapshot, updatedGeneration,
        ⟨fun i old read ↦ ?_, fun i bond read late ↦ ?_⟩, fun _ ↦ ?_, updatedSeats⟩
      · refine ⟨old, ?_, moves_of rfl (Or.inl rfl) (Or.inl rfl) rfl⟩
        rw [updatedBonds, set_other (Nat.ne_of_gt (index_lt read))]
        exact (Array.getElem?_push (xs := s.bonds)).trans
          (by rw [ite_eq_right (Nat.ne_of_lt (index_lt read))]; exact read)
      · rw [updatedBonds] at read
        rcases set_cases read with ⟨-, rfl⟩ | ⟨other, read⟩
        · rfl
        · have := index_lt read
          simp only [Array.size_push] at this
          omega
      · have balance := principal_set (t := updated) Array.getElem?_push_size updatedBonds
        have pushedStake : principal { s with
            bonds := s.bonds.push ({ key, owner := ctx.caller, effStake := amount } : Bond) } =
              principal s + amount := by
          simp [principal]
        simp only [paidOut, paidIn] at balance ⊢
        omega
  | topUp id amount =>
    unfold transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      obtain ⟨updated, seated, done⟩ := Option.bind_eq_some_iff.mp done
      cases Option.some.inj done
      obtain ⟨-, unwithdrawn, open', -, -⟩ := allowed
      obtain ⟨updatedCore, updatedConfig, updatedSnapshot, updatedGeneration, ⟨slot, updatedBonds⟩,
        updatedSeats⟩ := core_seatEligibleBond
          (bond := { bond with effStake := bond.effStake + amount }) core found rfl rfl
          (fun seat held ↦ by
            have ok := seated_bond core found (show bond.seat = some seat from held)
            simp only [eligible, decide_eq_true_eq] at ok ⊢
            exact ⟨unwithdrawn, open', Nat.le_trans ok.2.2 (Nat.le_add_right _ _)⟩)
          (fun withdrawn ↦ by cases unwithdrawn.symm.trans withdrawn) seated
      refine ⟨updatedCore, updatedConfig, updatedSnapshot, updatedGeneration, ?_, fun _ ↦ ?_,
        updatedSeats⟩
      · rw [updatedBonds]
        exact grows_set found (moves_of rfl (Or.inl rfl) (Or.inl rfl) rfl)
      · have balance := principal_set found updatedBonds
        simp only [paidOut, paidIn] at balance ⊢
        omega
    · cases done
  | requestExit id =>
    unfold transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      cases Option.some.inj done
      obtain ⟨-, unwithdrawn, open', below⟩ := allowed
      obtain ⟨bonds, -, config, snapshot, generation⟩ :=
        releaseSeat_frame s id { bond with exitHeight := ctx.height }
      refine ⟨core_releaseSeat core found rfl rfl
          (fun withdrawn ↦ by cases unwithdrawn.symm.trans withdrawn),
        config, snapshot, generation, ?_, fun _ ↦ ?_, fun seat occupant live ↦ ?_⟩
      · rw [bonds]
        refine grows_set found (moves_of rfl (Or.inr ?_) (Or.inl rfl) rfl)
        rw [open']
        exact (Nat.min_eq_right (Nat.le_of_lt below)).symm
      · have balance := principal_set found bonds
        simp only [paidOut, paidIn] at balance ⊢
        omega
      · rw [liveSeat_releaseSeat] at live
        split at live
        · cases live
        · exact Or.inl live
    · cases done
  | withdraw id recipient =>
    unfold transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      cases Option.some.inj done
      obtain ⟨unwithdrawn, exited, late, -⟩ := allowed
      refine ⟨core_writeBond core found rfl rfl (fun seat held ↦ ?_) (fun _ ↦ rfl), rfl, rfl, rfl,
        grows_set found ⟨rfl, Or.inl rfl, fun was ↦ was, fun now ↦ Or.inl now, fun _ ↦ rfl,
          fun _ ↦ Or.inr ⟨rfl, late⟩⟩, fun _ ↦ ?_, fun seat occupant live ↦ Or.inl live⟩
      · have ok := seated_bond core found held
        simp only [eligible, decide_eq_true_eq] at ok
        exact absurd ok.2.1 exited
      · have balance := principal_set (t := writeBond s id
          { bond with owner := 0, effStake := 0 }) found rfl
        dsimp only at balance ⊢
        split <;> simp only [paidOut, paidIn] at balance ⊢ <;> omega
    · cases done
  | slashDoubleSign generation a b sigA sigB =>
    unfold transact at done
    dsimp only at done
    obtain ⟨id, -, done⟩ := Option.bind_eq_some_iff.mp done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next =>
      cases Option.some.inj done
      obtain ⟨bonds, -, config, snapshot, generation⟩ := releaseSeat_frame s id
        { bond with effStake := 0, exitHeight := min bond.exitHeight ctx.height }
      refine ⟨core_releaseSeat core found rfl rfl (fun _ ↦ rfl),
        config, snapshot, generation, ?_, fun bounded ↦ ?_, fun seat occupant live ↦ ?_⟩
      · rw [bonds]
        exact grows_set found (moves_of rfl (Or.inr rfl) (Or.inl rfl) rfl)
      · have balance := principal_set found bonds
        have bountyLe : bond.effStake * s.config.slashBountyBps / 10000 ≤ bond.effStake :=
          Nat.div_le_of_le_mul (Nat.mul_comm 10000 bond.effStake ▸
            Nat.mul_le_mul_left _ bounded.1)
        dsimp only at balance ⊢
        generalize bond.effStake * s.config.slashBountyBps / 10000 = bounty at bountyLe ⊢
        rw [paidOut_append, paidIn_append]
        split <;> simp only [paidOut, paidIn] at balance ⊢ <;> omega
      · rw [liveSeat_releaseSeat] at live
        split at live
        · cases live
        · exact Or.inl live
    · cases done
  | forfeit id incidentId validUntil =>
    unfold transact at done
    dsimp only at done
    obtain ⟨bond, found, done⟩ := Option.bind_eq_some_iff.mp done
    have found : s.bonds[id]? = some bond := found
    split at done
    next allowed =>
      cases Option.some.inj done
      obtain ⟨-, unwithdrawn, -, -, -⟩ := allowed
      obtain ⟨bonds, -, config, snapshot, generation⟩ := releaseSeat_frame s id
        { bond with
          effStake := bond.effStake - roundedPenalty bond.effStake s.config.forfeitBps
          exitHeight := min bond.exitHeight ctx.height
          forfeited := true }
      refine ⟨core_releaseSeat core found rfl rfl
          (fun withdrawn ↦ by cases unwithdrawn.symm.trans withdrawn),
        config, snapshot, generation, ?_, fun bounded ↦ ?_, fun seat occupant live ↦ ?_⟩
      · rw [bonds]
        exact grows_set found (moves_of rfl (Or.inr rfl) (Or.inr ⟨rfl, rfl⟩) rfl)
      · have balance := principal_set found bonds
        have bounded := rounded_penalty_bounded bond.effStake s.config.forfeitBps bounded.2.1
        dsimp only at balance ⊢
        simp only [paidOut, paidIn] at balance ⊢
        omega
      · rw [liveSeat_releaseSeat] at live
        split at live
        · cases live
        · exact Or.inl live
    · cases done

private theorem execute_spec {adapters : Adapters} {s : State} {ctx : Context}
    {action : Action} {result : Result} (core : Core adapters s)
    (done : execute s adapters ctx action = some result) :
    Core adapters result.state ∧ result.state.config = s.config ∧
      result.state.snapshot = s.snapshot ∧
      Grows s.config.withdrawalDelay ctx.height s.bonds result.state.bonds ∧
      (Bounded s.config → paidOut result.transfers + principal result.state =
        paidIn result.transfers + principal s) ∧
      ∀ seat occupant, liveSeat result.state seat = some occupant →
        liveSeat s seat = some occupant ∨ occupant.misses = 0 := by
  unfold execute at done
  split at done
  · cases done
  · obtain ⟨inner, transacted, done⟩ := Option.bind_eq_some_iff.mp done
    split at done
    · cases Option.some.inj done
      obtain ⟨innerCore, config, snapshot, generation, grows, balance, seats⟩ :=
        transact_spec core transacted
      dsimp only
      rw [frame_eq config generation snapshot]
      exact ⟨innerCore, rfl, rfl, grows, balance, seats⟩
    · cases done

/-- Bonds keep their keys, exits, forfeiture flags and withdrawals, and their number. -/
private def Kept (before after : Array Bond) : Prop :=
  after.size = before.size ∧ ∀ (id : Nat) old, before[id]? = some old →
    ∃ new, after[id]? = some new ∧ new.key = old.key ∧ new.exitHeight = old.exitHeight ∧
      new.forfeited = old.forfeited ∧ new.withdrawn = old.withdrawn

private theorem kept_refl (bonds : Array Bond) : Kept bonds bonds :=
  ⟨rfl, fun _ old read ↦ ⟨old, read, rfl, rfl, rfl, rfl⟩⟩

private theorem kept_trans {first second third : Array Bond} (one : Kept first second)
    (two : Kept second third) : Kept first third := by
  refine ⟨two.1.trans one.1, fun id old read ↦ ?_⟩
  obtain ⟨middle, middleAt, key, exit, forfeited, withdrawn⟩ := one.2 id old read
  obtain ⟨new, newAt, key', exit', forfeited', withdrawn'⟩ := two.2 id middle middleAt
  exact ⟨new, newAt, key'.trans key, exit'.trans exit, forfeited'.trans forfeited,
    withdrawn'.trans withdrawn⟩

private theorem kept_set {bonds : Array Bond} {id : Nat} {old placed : Bond}
    (found : bonds[id]? = some old) (key : placed.key = old.key)
    (exit : placed.exitHeight = old.exitHeight) (forfeited : placed.forfeited = old.forfeited)
    (withdrawn : placed.withdrawn = old.withdrawn) :
    Kept bonds (bonds.setIfInBounds id placed) := by
  refine ⟨Array.size_setIfInBounds, fun i prior read ↦ ?_⟩
  by_cases same : id = i
  · subst same
    rw [found] at read
    cases read
    exact ⟨placed, set_self (index_lt found), key, exit, forfeited, withdrawn⟩
  · exact ⟨prior, (set_other same).trans read, rfl, rfl, rfl, rfl⟩

private theorem grows_of_kept {delay height : Nat} {before after : Array Bond}
    (kept : Kept before after) : Grows delay height before after := by
  refine ⟨fun id old read ↦ ?_, fun id bond read late ↦ ?_⟩
  · obtain ⟨new, newAt, key, exit, forfeited, withdrawn⟩ := kept.2 id old read
    exact ⟨new, newAt, moves_of key (Or.inl exit) (Or.inl forfeited) withdrawn⟩
  · have := index_lt read
    rw [kept.1] at this
    omega

private theorem foldl_invariant {α β : Type} (f : β → α → β) (P : β → Prop)
    (step : ∀ b a, P b → P (f b a)) : ∀ (xs : List α) (b : β), P b → P (xs.foldl f b)
  | [], _, holds => holds
  | x :: xs, b, holds => foldl_invariant f P step xs (f b x) (step b x holds)

private theorem countMiss_spec {adapters : Adapters} (bitmap : Nat) (s : State) (seat : Nat)
    (core : Core adapters s) :
    Core adapters (countMiss bitmap s seat) ∧ (countMiss bitmap s seat).bonds = s.bonds ∧
      (countMiss bitmap s seat).config = s.config := by
  unfold countMiss
  split
  · exact ⟨core, rfl, rfl⟩
  next occupant live =>
    refine ⟨⟨by simpa [writeSeat] using core.size, fun k counted found ↦ ?_,
      fun j b k read held ↦ ?_, core.drained, core.keys, core.minimum⟩, rfl, rfl⟩
    · rw [liveSeat_writeSeat] at found
      by_cases same : seat = k
      · subst same
        rw [ite_eq_left rfl, ite_eq_left (liveSeat_lt live)] at found
        cases found
        exact core.occupied seat occupant live
      · rw [ite_eq_right same] at found
        exact core.occupied k counted found
    · obtain ⟨other, otherLive, own⟩ := core.recorded j b k read held
      by_cases same : seat = k
      · subst same
        rw [live] at otherLive
        cases otherLive
        exact ⟨{ occupant with misses := if bitmap.testBit seat then occupant.misses + 1 else 0 },
          by rw [liveSeat_writeSeat, ite_eq_left rfl, ite_eq_left (liveSeat_lt live)], own⟩
      · exact ⟨other, by rw [liveSeat_writeSeat, ite_eq_right same]; exact otherLive, own⟩

/-- A penalty keeps a sound ledger sound and moves its deduction to the transfers. -/
private theorem penalize_spec {adapters : Adapters} (prior : State × List Transfer) (seat : Nat)
    (core : Core adapters prior.1) :
    Core adapters (penalize prior seat).1 ∧ (penalize prior seat).1.config = prior.1.config ∧
      Kept prior.1.bonds (penalize prior seat).1.bonds ∧
      (prior.1.config.missSlashBps ≤ 10000 → paidOut (penalize prior seat).2 +
        principal (penalize prior seat).1 = paidOut prior.2 + principal prior.1) ∧
      paidIn (penalize prior seat).2 = paidIn prior.2 := by
  obtain ⟨s, transfers⟩ := prior
  unfold penalize
  dsimp only at core ⊢
  split
  · exact ⟨core, rfl, kept_refl _, fun _ ↦ rfl, rfl⟩
  next occupant live =>
    split
    · exact ⟨core, rfl, kept_refl _, fun _ ↦ rfl, rfl⟩
    · split
      · exact ⟨core, rfl, kept_refl _, fun _ ↦ rfl, rfl⟩
      next bond found =>
        have found : s.bonds[occupant.bondId]? = some bond := found
        have drained : ∀ penalty, bond.withdrawn = true → bond.effStake - penalty = 0 := by
          intro penalty withdrawn
          rw [core.drained _ _ found withdrawn]
          exact Nat.zero_sub penalty
        dsimp only
        split
        next ok =>
          refine ⟨core_writeBond core found rfl rfl (fun _ _ ↦ ok) (drained _),
            rfl, kept_set found rfl rfl rfl rfl, fun bounded ↦ ?_, rfl⟩
          have balance := principal_set (t := writeBond s occupant.bondId _)
            (placed := { bond with
              effStake := bond.effStake - roundedPenalty bond.effStake s.config.missSlashBps })
            found rfl
          have bounded := rounded_penalty_bounded bond.effStake s.config.missSlashBps bounded
          dsimp only at balance ⊢
          simp only [paidOut]
          omega
        next =>
          obtain ⟨bonds, -, config, -, -⟩ := releaseSeat_frame s occupant.bondId
            { bond with
              effStake := bond.effStake - roundedPenalty bond.effStake s.config.missSlashBps }
          refine ⟨core_releaseSeat core found rfl rfl (drained _), config,
            by rw [bonds]; exact kept_set found rfl rfl rfl rfl, fun bounded ↦ ?_, rfl⟩
          have balance := principal_set found bonds
          have bounded := rounded_penalty_bounded bond.effStake s.config.missSlashBps bounded
          dsimp only at balance ⊢
          simp only [paidOut]
          omega

/-- A release at seat `k` keeps a sound ledger sound, only empties seats and leaves seat `k`
empty or below `missReleaseLimit`. -/
private theorem releaseMissedSeat_spec {adapters : Adapters} (s : State) (k : Nat)
    (core : Core adapters s) :
    Core adapters (releaseMissedSeat s k) ∧ (releaseMissedSeat s k).config = s.config ∧
      Kept s.bonds (releaseMissedSeat s k).bonds ∧ principal (releaseMissedSeat s k) = principal s ∧
      (∀ seat occupant, liveSeat (releaseMissedSeat s k) seat = some occupant →
        liveSeat s seat = some occupant) ∧
      ∀ occupant, liveSeat (releaseMissedSeat s k) k = some occupant →
        occupant.misses < s.config.missReleaseLimit := by
  have unchanged : Core adapters s ∧ s.config = s.config ∧ Kept s.bonds s.bonds ∧
      principal s = principal s ∧
      ∀ seat occupant, liveSeat s seat = some occupant → liveSeat s seat = some occupant :=
    ⟨core, rfl, kept_refl _, rfl, fun _ _ live ↦ live⟩
  unfold releaseMissedSeat
  split
  next occupant live =>
    split
    next reached =>
      split
      next bond found =>
        have found : s.bonds[occupant.bondId]? = some bond := found
        obtain ⟨b, read, held, -⟩ := core.occupied k occupant live
        rw [found] at read
        cases read
        obtain ⟨bonds, -, config, -, -⟩ := releaseSeat_frame s occupant.bondId bond
        refine ⟨core_releaseSeat core found rfl rfl (core.drained _ _ found), config,
          by rw [bonds]; exact kept_set found rfl rfl rfl rfl, ?_, fun seat other cleared ↦ ?_,
          fun other cleared ↦ ?_⟩
        · have balance := principal_set found bonds
          dsimp only at balance
          omega
        · rw [liveSeat_releaseSeat] at cleared
          split at cleared
          · cases cleared
          · exact cleared
        · rw [liveSeat_releaseSeat, ite_eq_left held] at cleared
          cases cleared
      next missing =>
        obtain ⟨b, read, -, -⟩ := core.occupied k occupant live
        have read : bondAt s occupant.bondId = some b := read
        rw [read] at missing
        cases missing
    next below =>
      refine ⟨core, rfl, kept_refl _, rfl, fun _ _ live ↦ live, fun other found ↦ ?_⟩
      rw [live] at found
      cases found
      omega
  next empty =>
    refine ⟨core, rfl, kept_refl _, rfl, fun _ _ live ↦ live, fun other found ↦ ?_⟩
    rw [empty] at found
    cases found

private theorem release_fold {adapters : Adapters} (s : State) (core : Core adapters s) :
    ∀ n, Core adapters ((List.range n).foldl releaseMissedSeat s) ∧
      ((List.range n).foldl releaseMissedSeat s).config = s.config ∧
      Kept s.bonds ((List.range n).foldl releaseMissedSeat s).bonds ∧
      principal ((List.range n).foldl releaseMissedSeat s) = principal s ∧
      (∀ seat occupant, liveSeat ((List.range n).foldl releaseMissedSeat s) seat = some occupant →
        liveSeat s seat = some occupant) ∧
      ∀ seat occupant, seat < n →
        liveSeat ((List.range n).foldl releaseMissedSeat s) seat = some occupant →
          occupant.misses < s.config.missReleaseLimit
  | 0 => ⟨core, rfl, kept_refl _, rfl, fun _ _ live ↦ live, fun _ _ below ↦ absurd below (by omega)⟩
  | n + 1 => by
    obtain ⟨foldCore, foldConfig, foldKept, foldStake, foldSeats, foldMisses⟩ :=
      release_fold s core n
    obtain ⟨nextCore, nextConfig, nextKept, nextStake, nextSeats, nextMisses⟩ :=
      releaseMissedSeat_spec _ n foldCore
    simp only [List.range_succ, List.foldl_append, List.foldl_cons, List.foldl_nil]
    refine ⟨nextCore, nextConfig.trans foldConfig, kept_trans foldKept nextKept,
      nextStake.trans foldStake, fun seat occupant live ↦ foldSeats _ _ (nextSeats _ _ live),
      fun seat occupant below live ↦ ?_⟩
    by_cases last : seat = n
    · subst last
      rw [← foldConfig]
      exact nextMisses occupant live
    · exact foldMisses seat occupant (by omega) (nextSeats _ _ live)

/-- Every member a snapshot records is a seated bond's key with that bond's power, and its power
fits its field. -/
private def SnapshotOK (s : State) : Prop :=
  ∀ member, some member ∈ s.snapshot.seats →
    (∃ stake, min s.config.minStake s.config.vpUnit ≤ stake ∧
      member.power = stake / s.config.vpUnit) ∧
      member.power < powerLimit

/-- Every occupied seat is new or below `missReleaseLimit`. -/
private def MissesOK (s : State) : Prop :=
  ∀ seat occupant, liveSeat s seat = some occupant →
    occupant.misses = 0 ∨ occupant.misses < s.config.missReleaseLimit

/-- What one successful block start does to a sound ledger. -/
private theorem blockStart_spec {adapters : Adapters} {s : State}
    {height caller generation bitmap : Nat} {ok : Bool} {result : Result}
    (core : Core adapters s)
    (started : blockStartTransition s height caller generation bitmap ok = some result) :
    Core adapters result.state ∧ result.state.config = s.config ∧
      Kept s.bonds result.state.bonds ∧
      (s.config.missSlashBps ≤ 10000 →
        paidOut result.transfers + principal result.state = principal s) ∧
      paidIn result.transfers = 0 ∧
      (∀ seat occupant, liveSeat result.state seat = some occupant →
        occupant.misses < s.config.missReleaseLimit) ∧
      (SnapshotOK s → SnapshotOK result.state) := by
  unfold blockStartTransition at started
  split at started
  next checks =>
    dsimp only at started
    split at started
    next fits =>
      cases Option.some.inj started
      have counted := foldl_invariant (countMiss bitmap)
        (fun t ↦ Core adapters t ∧ t.bonds = s.bonds ∧ t.config = s.config)
        (fun t seat held ↦ by
          obtain ⟨next, bonds, config⟩ := countMiss_spec bitmap t seat held.1
          exact ⟨next, bonds.trans held.2.1, config.trans held.2.2⟩)
        (List.range s.config.nMax) { s with generation }
        ⟨core_frame core rfl rfl rfl rfl, rfl, rfl⟩
      have penalized := foldl_invariant penalize
        (fun prior ↦ Core adapters prior.1 ∧ prior.1.config = s.config ∧
          Kept s.bonds prior.1.bonds ∧
          (s.config.missSlashBps ≤ 10000 → paidOut prior.2 + principal prior.1 = principal s) ∧
          paidIn prior.2 = 0)
        (fun prior seat held ↦ by
          obtain ⟨next, config, kept, balance, received⟩ := penalize_spec prior seat held.1
          refine ⟨next, config.trans held.2.1, kept_trans held.2.2.1 kept, fun bounded ↦ ?_,
            received.trans held.2.2.2.2⟩
          rw [balance (held.2.1 ▸ bounded)]
          exact held.2.2.2.1 bounded)
        (List.range s.config.nMax) (_, [])
        ⟨counted.1, counted.2.2, by rw [counted.2.1]; exact kept_refl _,
          fun _ ↦ by simp only [paidOut, principal, counted.2.1, Nat.zero_add], rfl⟩
      obtain ⟨penalizedCore, penalizedConfig, penalizedKept, penalizedBalance,
        penalizedReceived⟩ := penalized
      obtain ⟨releasedCore, releasedConfig, releasedKept, releasedStake, -, releasedMisses⟩ :=
        release_fold _ penalizedCore s.config.nMax
      refine ⟨core_frame releasedCore rfl rfl rfl rfl, releasedConfig.trans penalizedConfig,
        kept_trans penalizedKept releasedKept, fun bounded ↦ ?_, ?_,
        fun seat occupant live ↦ ?_, fun previous member listed ↦ ?_⟩
      · rw [paidOut_reverse]
        show _ + principal (List.foldl releaseMissedSeat _ _) = _
        rw [releasedStake]
        exact penalizedBalance bounded
      · rw [paidIn_reverse]
        exact penalizedReceived
      · have below := liveSeat_lt live
        rw [releasedCore.size, releasedConfig, penalizedConfig] at below
        rw [← penalizedConfig]
        exact releasedMisses seat occupant below live
      · cases due : fullStoreDue s height generation
        · simp only [due, updateSnapshot, Bool.false_eq_true, ite_false] at listed
          rw [releasedConfig, penalizedConfig]
          exact previous member listed
        simp only [due, updateSnapshot, ite_true] at listed
        simp only [due, Bool.not_true, Bool.false_or, updateSnapshot, ite_true, Snapshot.fits,
          List.all_eq_true] at fits
        have fitsMember := fits (some member) listed
        simp only [Option.all_some, decide_eq_true_eq] at fitsMember
        refine ⟨?_, fitsMember⟩
        unfold buildSnapshot at listed
        dsimp only at listed
        rcases List.mem_append.mp listed with inRecords | inPadding
        · obtain ⟨slot, slotIn, recordIs⟩ := List.mem_map.mp inRecords
          obtain ⟨seat, -, rfl⟩ := List.mem_map.mp slotIn
          obtain ⟨bond, bondIs, rfl⟩ := Option.map_eq_some_iff.mp recordIs
          obtain ⟨id, idIs, found⟩ := Option.bind_eq_some_iff.mp bondIs
          have found : (List.foldl releaseMissedSeat _ _).bonds[id]? = some bond := found
          obtain ⟨occupant, live, rfl⟩ := Option.map_eq_some_iff.mp idIs
          obtain ⟨other, read, -, eligibleBond⟩ := releasedCore.occupied seat occupant live
          rw [found] at read
          cases read
          simp only [eligible, decide_eq_true_eq] at eligibleBond
          refine ⟨bond.effStake, Nat.le_trans ?_ eligibleBond.2.2, rfl⟩
          rcases releasedCore.minimum with initial | ⟨bound, -⟩
          · rw [initial]
            exact Nat.min_le_left _ _
          · exact Nat.le_trans (Nat.min_le_right _ _) bound
        · cases List.eq_of_mem_replicate inPadding
    · cases started
  · cases started

/-- The ledger invariant: a sound ledger, miss counts below the release limit and a snapshot of
seated bonds whose powers fit their field. -/
private def LedgerSound (adapters : Adapters) (s : State) : Prop :=
  Core adapters s ∧ MissesOK s ∧ SnapshotOK s

/-- What one call does to a sound ledger. -/
private theorem call_spec {adapters : Adapters} {s : State} (call : Nat × Call)
    (core : Core adapters s) :
    Core adapters (applyCall adapters s call) ∧ (applyCall adapters s call).config = s.config ∧
      Grows s.config.withdrawalDelay call.1 s.bonds (applyCall adapters s call).bonds ∧
      (Bounded s.config → paidOut (callResult adapters s call).transfers +
        principal (applyCall adapters s call) =
          paidIn (callResult adapters s call).transfers + principal s) ∧
      (MissesOK s → MissesOK (applyCall adapters s call)) ∧
      (SnapshotOK s → SnapshotOK (applyCall adapters s call)) := by
  obtain ⟨height, call⟩ := call
  cases call with
  | blockStart generation bitmap ok =>
    simp only [applyCall, callResult]
    cases started : blockStartTransition s height systemCaller generation bitmap ok with
    | none =>
      exact ⟨core, rfl, grows_refl _ _ _, fun _ ↦ rfl, id, id⟩
    | some result =>
      simp only [Option.getD_some]
      obtain ⟨resultCore, config, kept, balance, received, misses, snapshot⟩ :=
        blockStart_spec core started
      refine ⟨resultCore, config, grows_of_kept kept, fun bounded ↦ ?_,
        fun _ seat occupant live ↦ Or.inr (config ▸ misses seat occupant live), snapshot⟩
      rw [received, balance bounded.2.2]
      omega
  | transaction timestamp caller action =>
    simp only [applyCall, callResult]
    cases done : execute s adapters ⟨height, timestamp, caller, false⟩ action with
    | none =>
      exact ⟨core, rfl, grows_refl _ _ _, fun _ ↦ rfl, id, id⟩
    | some result =>
      simp only [Option.getD_some]
      obtain ⟨resultCore, config, snapshot, grows, balance, seats⟩ := execute_spec core done
      refine ⟨resultCore, config, grows, balance, fun misses seat occupant live ↦ ?_,
        fun ok member listed ↦ ?_⟩
      · rw [config]
        rcases seats seat occupant live with before | fresh
        · exact misses seat occupant before
        · exact Or.inl fresh
      · rw [snapshot] at listed
        rw [config]
        exact ok member listed

private theorem empty_inv (adapters : Adapters) (config : Config) :
    LedgerSound adapters (State.empty config) := by
  have noSeat : ∀ seat occupant, liveSeat (State.empty config) seat ≠ some occupant := by
    intro seat occupant live
    unfold liveSeat State.empty at live
    rw [Array.getElem?_replicate] at live
    split at live <;> cases live
  refine ⟨⟨by simp [State.empty], fun seat occupant live ↦ absurd live (noSeat _ _),
    fun _ _ _ found ↦ by simp [State.empty] at found,
    fun _ _ found ↦ by simp [State.empty] at found,
    fun _ _ found ↦ by simp [State.empty] at found, Or.inl rfl⟩,
    fun seat occupant live ↦ absurd live (noSeat _ _), fun member listed ↦ ?_⟩
  cases List.eq_of_mem_replicate listed

private theorem runCalls_cons (adapters : Adapters) (s : State) (call : Nat × Call)
    (rest : List (Nat × Call)) :
    runCalls adapters s (call :: rest) = runCalls adapters (applyCall adapters s call) rest :=
  rfl

private theorem reachable_inv {adapters : Adapters} {s : State}
    (reachable : Reachable adapters s) : LedgerSound adapters s := by
  obtain ⟨config, calls, rfl⟩ := reachable
  exact foldl_invariant (applyCall adapters) (LedgerSound adapters)
    (fun t call held ↦ let next := call_spec call held.1; ⟨next.1, next.2.2.2.2.1 held.2.1,
      next.2.2.2.2.2 held.2.2⟩)
    calls _ (empty_inv adapters config)

/-- Valid deployments keep a uint256 minimum at least as large as the voting power unit. -/
theorem reachable_min_stake {adapters : Adapters} {s : State} {unsettled evidenceWindow : Nat}
    (reachable : Reachable adapters s)
    (valid : s.config.valid unsettled evidenceWindow = true) :
    s.config.vpUnit ≤ s.minStake ∧ s.minStake < limit256 := by
  rcases (reachable_inv reachable).1.minimum with initial | updated
  · rw [initial]
    simp only [Config.valid, decide_eq_true_eq] at valid
    omega
  · exact updated

private theorem mem_members {snapshot : Snapshot} {seat : Nat} {member : SeatMember}
    (listed : (seat, member) ∈ snapshot.members) : some member ∈ snapshot.seats := by
  unfold Snapshot.members at listed
  obtain ⟨⟨record, index⟩, inZip, mapped⟩ := List.mem_filterMap.mp listed
  obtain ⟨found, rfl, pair⟩ := Option.map_eq_some_iff.mp mapped
  cases pair
  obtain ⟨inside, recordIs⟩ := List.mem_zipIdx' inZip
  rw [recordIs]
  exact List.getElem_mem inside

/-- One call from a reachable ledger keeps its configuration and every issued bond with its key
(STAKE-4.1-13a, STAKE-4.1-28). A bond's exit stays or becomes the lower of the old exit and the
call's height, so it only moves earlier (STAKE-4.1-24). Its forfeiture flag is never reset and is
set only with such an exit (FORF-4.4-11, FORF-4.4-12). A withdrawal is never undone, and a new
one keeps the exit and comes at least `withdrawalDelay` blocks after it (STAKE-4.1-27). -/
theorem reachable_call_bond_step {adapters : Adapters} {s : State}
    (reachable : Reachable adapters s) (call : Nat × Call) :
    (applyCall adapters s call).config = s.config ∧
    ∀ id old, bondAt s id = some old → ∃ new, bondAt (applyCall adapters s call) id = some new ∧
      new.key = old.key ∧
      (new.exitHeight = old.exitHeight ∨ new.exitHeight = min old.exitHeight call.1) ∧
      (old.forfeited = true → new.forfeited = true) ∧
      (new.forfeited = true → old.forfeited = true ∨
        new.exitHeight = min old.exitHeight call.1) ∧
      (old.withdrawn = true → new.withdrawn = true) ∧
      (new.withdrawn = true → old.withdrawn = true ∨
        new.exitHeight = old.exitHeight ∧ old.exitHeight + s.config.withdrawalDelay ≤ call.1) := by
  obtain ⟨-, config, grows, -⟩ := call_spec call (reachable_inv reachable).1
  exact ⟨config, fun id old found ↦ grows.1 id old found⟩

/-- Every bond of a reachable ledger was created by a registration the adapter accepted, and the
lifetime key lookup returns its own id, so no two bonds share a key (STAKE-4.1-4,
STAKE-4.1-13a). -/
theorem reachable_keys_registered {adapters : Adapters} {s : State}
    (reachable : Reachable adapters s) {id : Nat} {bond : Bond} (found : bondAt s id = some bond) :
    (∃ caller pop, adapters.registerOK caller bond.key pop = true) ∧
      bondForKey s bond.key.ckAddr = some id :=
  (reachable_inv reachable).1.keys id bond found

/-- The live seat lookups of a reachable ledger agree. Seat `seat` holds bond `id` exactly when
bond `id` holds seat `seat`, every held seat is below `n_max`, and no bond holds two seats
(STAKE-4.1-13b, STAKE-4.1-14d). -/
theorem reachable_seat_bijection {adapters : Adapters} {s : State}
    (reachable : Reachable adapters s) :
    (∀ seat id, bondInSeat s seat = some id ↔ seatOfBond s id = some seat) ∧
    (∀ id seat, seatOfBond s id = some seat → seat < s.config.nMax) ∧
    ∀ first second id, bondInSeat s first = some id → bondInSeat s second = some id →
      first = second := by
  have core := (reachable_inv reachable).1
  have agree : ∀ seat id, bondInSeat s seat = some id ↔ seatOfBond s id = some seat := by
    intro seat id
    constructor
    · intro inSeat
      obtain ⟨occupant, live, rfl⟩ := Option.map_eq_some_iff.mp inSeat
      obtain ⟨bond, found, held, -⟩ := core.occupied seat occupant live
      exact Option.bind_eq_some_iff.mpr ⟨bond, found, held⟩
    · intro seated
      obtain ⟨bond, found, held⟩ := Option.bind_eq_some_iff.mp seated
      obtain ⟨occupant, live, own⟩ := core.recorded id bond seat found held
      exact Option.map_eq_some_iff.mpr ⟨occupant, live, own⟩
  refine ⟨agree, fun id seat seated ↦ ?_, fun first second id one two ↦ ?_⟩
  · obtain ⟨occupant, live, -⟩ := Option.map_eq_some_iff.mp ((agree seat id).mpr seated)
    rw [← core.size]
    exact liveSeat_lt live
  · have one := (agree first id).mp one
    rw [(agree second id).mp two] at one
    exact (Option.some.inj one).symm

/-- A bond that holds a seat in a reachable ledger is issued, unwithdrawn and has no exit, and it
holds at least `minStake` (STAKE-4.1-13b, STAKE-4.1-14c). -/
theorem reachable_seated_eligible {adapters : Adapters} {s : State}
    (reachable : Reachable adapters s) {id seat : Nat} {bond : Bond}
    (seated : seatOfBond s id = some seat) (found : bondAt s id = some bond) :
    bond.withdrawn = false ∧ bond.exitHeight = noExit ∧ s.minStake ≤ bond.effStake := by
  have core := (reachable_inv reachable).1
  obtain ⟨stored, storedAt, held⟩ := Option.bind_eq_some_iff.mp seated
  rw [found] at storedAt
  cases storedAt
  have ok := seated_bond core found held
  simp only [eligible, decide_eq_true_eq] at ok
  exact ok

/-- Release events match the seat lookup for each previously seated bond, including the
case where the new minimum equals the bond's balance. -/
theorem set_min_stake_release_iff {adapters : Adapters} {s : State} {ctx : Context}
    {value id seat : Nat} {bond : Bond} {result : Result} (reachable : Reachable adapters s)
    (ok : execute s adapters ctx (.setMinStake value) = some result)
    (held : seatOfBond s id = some seat) (found : bondAt s id = some bond) :
    (.seatReleased id seat ∈ result.minStakeEvents ↔ bond.effStake < value) ∧
    seatOfBond result.state id = (if bond.effStake < value then none else some seat) ∧
    (value ≤ s.minStake → seatOfBond result.state id = some seat) := by
  obtain ⟨-, -, -, -, -, -, events, bonds, -⟩ := set_min_stake_effects ok
  obtain ⟨agree, bounded, -⟩ := reachable_seat_bijection reachable
  have occupied := (agree seat id).mpr held
  have eligibleStake := (reachable_seated_eligible reachable held found).2.2
  have stored : bond.seat = some seat := by simpa [seatOfBond, found] using held
  have lookup : seatOfBond result.state id = (if bond.effStake < value then none else some seat) := by
    rw [seatOfBond, bonds id bond found]
    split <;> simp [stored]
  refine ⟨?_, lookup, fun lower ↦ lookup.trans (ite_eq_right (by omega))⟩
  rw [events, List.mem_cons]
  simp only [reduceCtorEq, false_or, List.mem_filterMap, List.mem_range]
  constructor
  · rintro ⟨k, _, event⟩
    cases read : bondInSeat s k with
    | none => simp [read] at event
    | some j =>
      simp only [read, Option.bind_eq_bind, Option.bind_some] at event
      split at event
      next below =>
        cases event
        simpa [belowMinimum, found] using below
      next => cases event
  · intro below
    exact ⟨seat, bounded id seat held, by simp [occupied, belowMinimum, found, below]⟩

/-- After a successful block start on a reachable ledger, no occupied seat's miss count reaches
`missReleaseLimit`: a seat whose count reaches it is released in the call (STAKE-4.2-6a). -/
theorem block_start_releases_missed {adapters : Adapters} {parent : State} {result : Result}
    {height caller generation missBitmap : Nat} {systemSucceeded : Bool}
    (reachable : Reachable adapters parent)
    (started : blockStartTransition parent height caller generation missBitmap systemSucceeded =
      some result)
    {seat : Nat} {occupant : LiveSeat} (live : liveSeat result.state seat = some occupant) :
    occupant.misses < result.state.config.missReleaseLimit := by
  obtain ⟨-, config, -, -, -, misses, -⟩ := blockStart_spec (reachable_inv reachable).1 started
  rw [config]
  exact misses seat occupant live

/-- Every member of a reachable ledger's snapshot has power at least 1 under a validated
deployment, since it held at least `minStake ≥ vp_unit` when the snapshot was taken
(STAKE-4.1-14e, STAKE-4.2-7). Its power fits the 64-bit field, because the block start that
would write a wider one fails (STOR-B-24, STOR-B-25). -/
theorem reachable_snapshot_power {adapters : Adapters} {s : State}
    {unsettled evidenceWindow : Nat} (reachable : Reachable adapters s)
    (valid : s.config.valid unsettled evidenceWindow = true) {seat : Nat} {member : SeatMember}
    (listed : (seat, member) ∈ s.snapshot.members) :
    0 < member.power ∧ member.power < powerLimit := by
  obtain ⟨⟨stake, enough, powerIs⟩, fits⟩ :=
    (reachable_inv reachable).2.2 member (mem_members listed)
  simp only [Config.valid, decide_eq_true_eq] at valid
  refine ⟨?_, fits⟩
  rw [powerIs]
  exact Nat.div_pos (by omega) (by omega)

private theorem run_forfeited {adapters : Adapters} : ∀ (calls : List (Nat × Call)) (s : State),
    Core adapters s → (∀ call ∈ calls, call.1 < noExit) →
    (∀ (id : Nat) (bond : Bond), s.bonds[id]? = some bond → bond.forfeited = true →
      bond.exitHeight < noExit) →
    ∀ (id : Nat) (bond : Bond), (runCalls adapters s calls).bonds[id]? = some bond →
      bond.forfeited = true →
      bond.exitHeight < noExit
  | [], _, _, _, held => held
  | call :: rest, s, core, below, held => by
    obtain ⟨next, -, grows, -⟩ := call_spec call core
    have early := below call List.mem_cons_self
    refine run_forfeited rest (applyCall adapters s call) next
      (fun other listed ↦ below other (List.mem_cons_of_mem _ listed)) fun id bond read flag ↦ ?_
    cases prior : s.bonds[id]? with
    | none =>
      have late : s.bonds.size ≤ id := by
        rw [Array.getElem?_eq_none_iff] at prior
        exact prior
      rw [grows.2 id bond read late] at flag
      cases flag
    | some old =>
      obtain ⟨new, newAt, -, exit, -, setWith, -, -⟩ := grows.1 id old prior
      rw [read] at newAt
      cases newAt
      have := Nat.min_le_left old.exitHeight call.1
      have := Nat.min_le_right old.exitHeight call.1
      rcases setWith flag with was | exitIs
      · have := held id old prior was
        omega
      · omega

/-- A forfeited bond never holds a seat again (FORF-4.4-11, FORF-4.4-21). Take a run of calls
from the empty ledger, each at a height below 2^48 − 1. Every forfeited bond then has an exit
set, and a bond with an exit holds no seat (STAKE-4.1-13b). At height 2^48 − 1 a forfeiture sets
no exit, and a top-up in that block seats the bond again. -/
theorem forfeited_never_seated {adapters : Adapters} {config : Config}
    {calls : List (Nat × Call)} (below : ∀ call ∈ calls, call.1 < noExit) {id : Nat} {bond : Bond}
    (found : bondAt (runCalls adapters (State.empty config) calls) id = some bond)
    (forfeited : bond.forfeited = true) :
    bond.exitHeight < noExit ∧
      seatOfBond (runCalls adapters (State.empty config) calls) id = none := by
  have exited := run_forfeited calls _ (empty_inv adapters config).1 below
    (fun _ _ found ↦ by simp [State.empty] at found) id bond found forfeited
  refine ⟨exited, ?_⟩
  cases seated : seatOfBond (runCalls adapters (State.empty config) calls) id with
  | none => rfl
  | some seat =>
    have := (reachable_seated_eligible ⟨config, calls, rfl⟩ seated found).2.1
    omega

private theorem run_balance {adapters : Adapters} : ∀ (calls : List (Nat × Call)) (s : State),
    Core adapters s → Bounded s.config →
    paidOut (runTransfers adapters s calls) + principal (runCalls adapters s calls) =
      paidIn (runTransfers adapters s calls) + principal s
  | [], _, _, _ => by simp [runTransfers, runCalls, paidOut, paidIn]
  | call :: rest, s, core, bounded => by
    obtain ⟨next, config, -, balance, -⟩ := call_spec call core
    have later := run_balance rest (applyCall adapters s call) next (config ▸ bounded)
    have now := balance bounded
    rw [runCalls_cons]
    simp only [runTransfers, paidOut_append, paidIn_append]
    omega

/-- Every token the staking contract takes in is paid out or held as some bond's principal. Over
any run of calls from the empty ledger of a validated deployment, the transfers in equal the
transfers out plus the principal of all bonds, and a withdrawn bond holds none (STAKE-4.1-16,
STAKE-4.1-27, STAKE-4.1-28, STAKE-4.1-34, STAKE-4.2-6, FORF-4.4-9). The contract holds at least
the principal of its unwithdrawn bonds, as far as its own transfers go: tokens sent to it
outside these calls only add to its balance. -/
theorem run_conserves_principal {adapters : Adapters} {config : Config}
    {unsettled evidenceWindow : Nat} (valid : config.valid unsettled evidenceWindow = true)
    (calls : List (Nat × Call)) :
    paidOut (runTransfers adapters (State.empty config) calls) +
        principal (runCalls adapters (State.empty config) calls) =
      paidIn (runTransfers adapters (State.empty config) calls) ∧
    ∀ id bond, bondAt (runCalls adapters (State.empty config) calls) id = some bond →
      bond.withdrawn = true → bond.effStake = 0 := by
  have bounds := valid
  simp only [Config.valid, decide_eq_true_eq] at bounds
  have balance := run_balance calls _ (empty_inv adapters config).1
    ⟨by show config.slashBountyBps ≤ 10000; omega, by show config.forfeitBps ≤ 10000; omega,
      by show config.missSlashBps ≤ 10000; omega⟩
  have empty : principal (State.empty config) = 0 := rfl
  refine ⟨by omega, fun id bond found withdrawn ↦ ?_⟩
  exact (reachable_inv ⟨config, calls, rfl⟩).1.drained id bond found withdrawn

/-! ### What takes a bond's principal -/

/-- A write of one bond lowers only that bond's stake. -/
private theorem set_lowers {bonds : Array Bond} {id other : Nat} {held placed old new : Bond}
    (found : bonds[id]? = some held) (before : bonds[other]? = some old)
    (after : (bonds.setIfInBounds id placed)[other]? = some new)
    (lost : new.effStake < old.effStake) : other = id ∧ old = held ∧ new = placed := by
  rcases set_cases after with ⟨rfl, rfl⟩ | ⟨-, same⟩
  · exact ⟨rfl, Option.some.inj (before.symm.trans found), rfl⟩
  · rw [before] at same
    cases same
    omega

/-- Seating a bond writes that bond alone and keeps the stake it is given. -/
private theorem seated_bonds {s t : State} {id : Nat} {bond : Bond}
    (seated : seatEligibleBond s id bond = some t) :
    ∃ placed, t.bonds = s.bonds.setIfInBounds id placed ∧ placed.effStake = bond.effStake := by
  unfold seatEligibleBond at seated
  split at seated
  · split at seated
    · cases seated
    · obtain ⟨_, -, equal⟩ := Option.bind_eq_some_iff.mp seated
      cases equal
      exact ⟨_, rfl, rfl⟩
  · cases seated
    exact ⟨_, rfl, rfl⟩

private theorem transact_loss {adapters : Adapters} {s : State} {height timestamp caller id : Nat}
    {action : Action} {result : Result} {old new : Bond}
    (done : transact s adapters ⟨height, timestamp, caller, false⟩ action = some result)
    (before : s.bonds[id]? = some old) (after : result.state.bonds[id]? = some new)
    (lost : new.effStake < old.effStake) :
    PrincipalLoss adapters s id old (height, .transaction timestamp caller action)
      new.effStake := by
  cases action with
  | setKeyAllowed ckAddr allowed =>
    simp only [transact] at done
    split at done
    · cases done
      rw [before] at after
      cases after
      omega
    · cases done
  | setMinStake value =>
    simp only [transact] at done
    split at done
    · cases done
      rw [stake_bond, before] at after
      cases after
      rw [(trimmed_fields value old).2.1] at lost
      omega
    · cases done
  | register key amount pop =>
    simp only [transact] at done
    split at done
    · cases done
    · obtain ⟨updated, seated, equal⟩ := Option.bind_eq_some_iff.mp done
      cases equal
      obtain ⟨placed, bonds, -⟩ := seated_bonds seated
      have inside := index_lt before
      rw [bonds, set_other (by omega), Array.getElem?_push, ite_eq_right (by omega), before]
        at after
      cases after
      omega
  | topUp bondId amount =>
    obtain ⟨bond, found, rest⟩ := Option.bind_eq_some_iff.mp done
    dsimp only at rest
    split at rest
    · obtain ⟨updated, seated, equal⟩ := Option.bind_eq_some_iff.mp rest
      cases equal
      obtain ⟨placed, bonds, stake⟩ := seated_bonds seated
      rw [bonds] at after
      obtain ⟨-, rfl, rfl⟩ := set_lowers found before after lost
      dsimp only at stake
      omega
    · cases rest
  | requestExit bondId =>
    obtain ⟨bond, found, rest⟩ := Option.bind_eq_some_iff.mp done
    split at rest
    · cases rest
      rw [(releaseSeat_frame _ _ _).1] at after
      obtain ⟨-, rfl, rfl⟩ := set_lowers found before after lost
      exact absurd lost (Nat.lt_irrefl _)
    · cases rest
  | withdraw bondId recipient =>
    obtain ⟨bond, found, rest⟩ := Option.bind_eq_some_iff.mp done
    split at rest
    next checks =>
      cases rest
      obtain ⟨rfl, rfl, rfl⟩ := set_lowers found before after lost
      obtain ⟨-, exited, late, owner⟩ := checks
      have owner : caller = old.owner := owner.resolve_left (Nat.ne_of_gt lost)
      subst owner
      exact .withdrawn exited late
    · cases rest
  | slashDoubleSign generation a b sigA sigB =>
    obtain ⟨bondId, evidence, rest⟩ := Option.bind_eq_some_iff.mp done
    obtain ⟨bond, found, rest⟩ := Option.bind_eq_some_iff.mp rest
    split at rest
    · cases rest
      rw [(releaseSeat_frame _ _ _).1] at after
      obtain ⟨rfl, rfl, rfl⟩ := set_lowers found before after lost
      exact .doubleSigned evidence
    · cases rest
  | forfeit bondId incidentId validUntil =>
    obtain ⟨bond, found, rest⟩ := Option.bind_eq_some_iff.mp done
    split at rest
    next checks =>
      cases rest
      rw [(releaseSeat_frame _ _ _).1] at after
      obtain ⟨rfl, rfl, rfl⟩ := set_lowers found before after lost
      obtain ⟨dao, -, once, inTime, -⟩ := checks
      cases dao
      exact .forfeited once inTime
    · cases rest

/-- Counting the first `n` seats updates their miss counts and nothing else. -/
private theorem counted_seats (bitmap : Nat) (s : State) : ∀ n seat,
    liveSeat ((List.range n).foldl (countMiss bitmap) s) seat =
      if seat < n then (liveSeat s seat).map fun live ↦
        { live with misses := if bitmap.testBit seat then live.misses + 1 else 0 }
      else liveSeat s seat
  | 0, seat => by simp
  | n + 1, seat => by
    have prior := counted_seats bitmap s n
    simp only [List.range_succ, List.foldl_append, List.foldl_cons, List.foldl_nil]
    generalize (List.range n).foldl (countMiss bitmap) s = t at prior
    have own := prior n
    rw [ite_eq_right (Nat.lt_irrefl n)] at own
    by_cases same : seat = n
    · subst same
      rw [ite_eq_left (Nat.lt_succ_self _)]
      unfold countMiss
      split
      next empty => rw [empty, ← own, empty]; rfl
      next live found =>
        rw [liveSeat_writeSeat, ite_eq_left rfl, ite_eq_left (liveSeat_lt found), ← own, found]
        rfl
    · have unchanged : liveSeat (countMiss bitmap t n) seat = liveSeat t seat := by
        unfold countMiss
        split
        · rfl
        · rw [liveSeat_writeSeat, ite_eq_right (Ne.symm same)]
      rw [unchanged, prior seat]
      by_cases below : seat < n
      · rw [ite_eq_left below, ite_eq_left (by omega)]
      · rw [ite_eq_right below, ite_eq_right (by omega)]

/-- Penalizing the first `n` seats of a sound ledger lowers a bond's stake only by one miss penalty,
for the seat it holds. Later seats and the bonds of the first `n` seats' other occupants stay. -/
private theorem penalized_bonds {adapters : Adapters} {s : State} (core : Core adapters s)
    (transfers : List Transfer) : ∀ n,
    let t := ((List.range n).foldl penalize (s, transfers)).1
    t.config = s.config ∧ (∀ seat, n ≤ seat → liveSeat t seat = liveSeat s seat) ∧
      ∀ (id : Nat) old, s.bonds[id]? = some old →
        (∀ seat < n, old.seat ≠ some seat) ∧ t.bonds[id]? = some old ∨
        ∃ seat live new, seat < n ∧ liveSeat s seat = some live ∧ live.bondId = id ∧
          t.bonds[id]? = some new ∧ (new.effStake = old.effStake ∨
            live.misses ≠ 0 ∧ live.misses % s.config.missLimit = 0 ∧
              new.effStake = old.effStake - roundedPenalty old.effStake s.config.missSlashBps)
  | 0 => ⟨rfl, fun _ _ ↦ rfl, fun _ old found ↦ .inl ⟨fun _ below ↦ absurd below (by omega), found⟩⟩
  | n + 1 => by
    obtain ⟨config, seats, bonds⟩ := penalized_bonds core transfers n
    simp only [List.range_succ, List.foldl_append, List.foldl_cons, List.foldl_nil]
    generalize (List.range n).foldl penalize (s, transfers) = prior at config seats bonds
    obtain ⟨t, moved⟩ := prior
    dsimp only at config seats bonds ⊢
    have own := seats n (Nat.le_refl n)
    -- The bond in seat `n` is still untouched when the fold reaches that seat.
    have untouched : ∀ live, liveSeat s n = some live →
        ∃ old, s.bonds[live.bondId]? = some old ∧ old.seat = some n ∧
          t.bonds[live.bondId]? = some old := by
      intro live found
      obtain ⟨old, oldAt, held, -⟩ := core.occupied n live found
      refine ⟨old, oldAt, held, ?_⟩
      rcases bonds _ old oldAt with ⟨-, same⟩ | ⟨seat, other, _, below, otherAt, sameBond, -⟩
      · exact same
      · obtain ⟨bond, bondAt, otherHeld, -⟩ := core.occupied seat other otherAt
        rw [sameBond, oldAt] at bondAt
        cases bondAt
        rw [held] at otherHeld
        cases otherHeld
        omega
    -- A seat that costs nothing extends the claim by itself.
    have free : (∀ live, liveSeat s n = some live → ∀ old, s.bonds[live.bondId]? = some old →
        ∃ new, (penalize (t, moved) n).1.bonds[live.bondId]? = some new ∧
          (new.effStake = old.effStake ∨ live.misses ≠ 0 ∧ live.misses % s.config.missLimit = 0 ∧
            new.effStake = old.effStake - roundedPenalty old.effStake s.config.missSlashBps)) →
        (∀ (id : Nat), (∀ live, liveSeat s n = some live → live.bondId ≠ id) →
          (penalize (t, moved) n).1.bonds[id]? = t.bonds[id]?) →
        ∀ (id : Nat) old, s.bonds[id]? = some old →
          (∀ seat < n + 1, old.seat ≠ some seat) ∧
            (penalize (t, moved) n).1.bonds[id]? = some old ∨
          ∃ seat live new, seat < n + 1 ∧ liveSeat s seat = some live ∧ live.bondId = id ∧
            (penalize (t, moved) n).1.bonds[id]? = some new ∧ (new.effStake = old.effStake ∨
              live.misses ≠ 0 ∧ live.misses % s.config.missLimit = 0 ∧
                new.effStake = old.effStake - roundedPenalty old.effStake s.config.missSlashBps) := by
      intro here elsewhere id old found
      by_cases holds : old.seat = some n
      · obtain ⟨live, liveAt, rfl⟩ := core.recorded id old n found holds
        obtain ⟨new, newAt, change⟩ := here live liveAt old found
        exact .inr ⟨n, live, new, by omega, liveAt, rfl, newAt, change⟩
      · have same := elsewhere id fun live liveAt sameBond ↦ by
          obtain ⟨bond, bondAt, held, -⟩ := core.occupied n live liveAt
          rw [sameBond, found] at bondAt
          cases bondAt
          exact holds held
        rw [same]
        rcases bonds id old found with ⟨unseated, kept⟩ | ⟨seat, live, new, below, rest⟩
        · refine .inl ⟨fun seat below held ↦ ?_, kept⟩
          rcases Nat.lt_succ_iff_lt_or_eq.mp below with lower | rfl
          · exact unseated seat lower held
          · exact holds held
        · exact .inr ⟨seat, live, new, by omega, rest⟩
    unfold penalize at free ⊢
    dsimp only at free ⊢
    rw [own] at free ⊢
    cases liveAt : liveSeat s n with
    | none =>
      rw [liveAt] at free
      exact ⟨config, fun seat late ↦ seats seat (by omega),
        free (fun _ found ↦ by cases found) fun _ _ ↦ rfl⟩
    | some live =>
      obtain ⟨old, oldAt, held, kept⟩ := untouched live liveAt
      rw [liveAt] at free
      dsimp only at free ⊢
      have only : ∀ other, some live = some other → other = live := fun _ same ↦
        (Option.some.inj same).symm
      split
      next idle =>
        rw [ite_eq_left idle] at free
        refine ⟨config, fun seat late ↦ seats seat (by omega), free (fun other same prior found ↦ ?_)
          fun _ _ ↦ rfl⟩
        obtain rfl := only other same
        rw [oldAt] at found
        cases found
        exact ⟨_, kept, .inl rfl⟩
      next due =>
        rw [ite_eq_right due] at free
        have keptAt : bondAt t live.bondId = some old := kept
        rw [keptAt] at free ⊢
        dsimp only at free ⊢
        simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, ne_eq, not_or,
          Decidable.not_not, config] at due
        have inside := index_lt kept
        split
        next ok =>
          rw [ite_eq_left ok] at free
          refine ⟨config, fun seat late ↦ seats seat (by omega), free
            (fun other same prior found ↦ ?_) fun id differs ↦ set_other (differs live rfl)⟩
          obtain rfl := only other same
          rw [oldAt] at found
          cases found
          exact ⟨_, set_self inside, .inr ⟨due.1, due.2, by rw [config]⟩⟩
        next poor =>
          rw [ite_eq_right poor] at free
          obtain ⟨written, -, sameConfig, -⟩ := releaseSeat_frame t live.bondId
            { old with effStake :=
              old.effStake - roundedPenalty old.effStake t.config.missSlashBps }
          refine ⟨sameConfig.trans config, fun seat late ↦ ?_, free
            (fun other same prior found ↦ ?_) fun id differs ↦ ?_⟩
          · rw [liveSeat_releaseSeat, ite_eq_right (by rw [held]; simp; omega)]
            exact seats seat (by omega)
          · obtain rfl := only other same
            rw [oldAt] at found
            cases found
            rw [written]
            exact ⟨_, set_self inside, .inr ⟨due.1, due.2, by rw [config]⟩⟩
          · rw [written]
            exact set_other (differs live rfl)

/-- Principal leaves a bond only for a stated cause. When one call on a reachable ledger lowers a
bond's stake, it is the block start that counts the bond's seat a further missed signature at a
multiple of `missLimit`, the owner's withdrawal after the delay, a double sign by the bond's key, or
the DAO's one forfeiture, and `PrincipalLoss` gives the balance left. So principal that is neither
withdrawn nor forfeited falls only after a missed signature or a double sign. -/
theorem principal_loss_has_cause {adapters : Adapters} {s : State}
    (reachable : Reachable adapters s) (call : Nat × Call) {id : Nat} {old new : Bond}
    (before : bondAt s id = some old) (after : bondAt (applyCall adapters s call) id = some new)
    (lost : new.effStake < old.effStake) :
    PrincipalLoss adapters s id old call new.effStake := by
  have core := (reachable_inv reachable).1
  unfold bondAt at before after
  have unchanged : ∀ {t : State}, t = s → t.bonds[id]? = some new → False := by
    rintro _ rfl same
    rw [before] at same
    cases same
    omega
  obtain ⟨height, call⟩ := call
  cases call with
  | transaction timestamp caller action =>
    simp only [applyCall, callResult] at after
    cases done : execute s adapters ⟨height, timestamp, caller, false⟩ action with
    | none =>
      rw [done] at after
      exact (unchanged rfl after).elim
    | some result =>
      rw [done] at after
      unfold execute at done
      obtain ⟨inner, transacted, done⟩ := Option.bind_eq_some_iff.mp done
      split at done
      · cases done
        exact transact_loss transacted before after lost
      · cases done
  | blockStart generation bitmap ok =>
    simp only [applyCall, callResult] at after
    cases started : blockStartTransition s height systemCaller generation bitmap ok with
    | none =>
      rw [started] at after
      exact (unchanged rfl after).elim
    | some result =>
      rw [started] at after
      unfold blockStartTransition at started
      split at started
      next checks =>
        dsimp only at started
        split at started
        · cases started
          simp only [Bool.and_eq_true] at checks
          obtain ⟨rfl, -⟩ := checks
          have counted := foldl_invariant (countMiss bitmap)
            (fun t ↦ Core adapters t ∧ t.bonds = s.bonds ∧ t.config = s.config)
            (fun t seat held ↦ by
              obtain ⟨next, bonds, config⟩ := countMiss_spec bitmap t seat held.1
              exact ⟨next, bonds.trans held.2.1, config.trans held.2.2⟩)
            (List.range s.config.nMax) { s with generation }
            ⟨core_frame core rfl rfl rfl rfl, rfl, rfl⟩
          have seats := counted_seats bitmap { s with generation } s.config.nMax
          obtain ⟨-, -, penalized⟩ := penalized_bonds counted.1 [] s.config.nMax
          obtain ⟨-, countedBonds, countedConfig⟩ := counted
          -- A release keeps every stake.
          have released := foldl_invariant releaseMissedSeat
            (fun t ↦ (t.bonds[id]?).map Bond.effStake = some new.effStake →
              ((((List.range s.config.nMax).foldl penalize ((List.range s.config.nMax).foldl
                (countMiss bitmap) { s with generation }, [])).1.bonds[id]?).map Bond.effStake) =
                  some new.effStake)
            (fun t seat held stake ↦ held (by
              unfold releaseMissedSeat at stake
              split at stake
              · split at stake
                · split at stake
                  next bond found =>
                    have found : t.bonds[_]? = some bond := found
                    rw [(releaseSeat_frame _ _ _).1, Array.getElem?_setIfInBounds] at stake
                    split at stake
                    next same =>
                      subst same
                      rw [ite_eq_left (index_lt found)] at stake
                      rw [found]
                      exact stake
                    · exact stake
                  · exact stake
                · exact stake
              · exact stake))
            (List.range s.config.nMax) _ (fun same ↦ same)
          have stake := released (by
            simp only [Option.getD_some] at after
            rw [after]
            rfl)
          obtain ⟨paid, paidAt, paidStake⟩ := Option.map_eq_some_iff.mp stake
          rcases penalized id old (by rw [countedBonds]; exact before) with
            ⟨-, same⟩ | ⟨seat, live, other, below, liveAt, own, otherAt, change⟩
          · rw [paidAt] at same
            cases same
            omega
          · rw [paidAt] at otherAt
            cases otherAt
            rcases change with same | ⟨positive, multiple, left⟩
            · omega
            · rw [seats seat, ite_eq_left below] at liveAt
              obtain ⟨parent, parentAt, rfl⟩ := Option.map_eq_some_iff.mp liveAt
              rw [countedConfig] at multiple left
              dsimp only at positive multiple own
              by_cases hit : bitmap.testBit seat = true
              · rw [ite_eq_left hit] at multiple
                rw [← paidStake, left]
                exact .missed parentAt own hit multiple
              · rw [ite_eq_right hit] at positive
                exact absurd rfl positive
        · cases started
      · cases started

end Etna.Design.L2Staking
