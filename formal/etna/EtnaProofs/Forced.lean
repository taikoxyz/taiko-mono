import EtnaModel.Forced
import EtnaModel.L2StakingProtocol

/-! Forced-inclusion guarantees over `step` and over runs of blocks of one generation, with due
evaluated under the generation's origin record. The witness's entry is the queue entry under
the block's anchor only through the storage-proof adapter (`storageAuthenticated`); canonical
parsing, the raw bytes' hash and the given-list build result are adapter outputs as well. -/
namespace Etna.Design.Forced

open PerBlockCommittee (GenerationOrigin)
open L2StakingProtocol (anchorFresh)

/-- Each block consumes at most one entry, and only entry c (FI-7.2-1, FI-7.3-4): an accepted
block leaves the cursor at c, or moves it to c + 1 with c below the tail and the authenticated
witness of entry c. -/
theorem step_consumes_head {origin : GenerationOrigin} {c tail anchor next : Nat}
    {w : Option Witness} {x : Singleton} (ok : step origin c tail anchor w x = .accepted next) :
    next = c ∨ (next = c + 1 ∧ c < tail ∧
      ∃ wit, w = some wit ∧ wit.index = c ∧ wit.storageAuthenticated = true) := by
  cases x <;> simp only [step] at ok <;> (repeat' split at ok) <;> simp_all <;> omega

/-- The witness follows the queue under the block's anchor (FI-7.2-2): with c ≥ tail an
accepted block carries no witness and keeps c; otherwise it carries entry c's authenticated
witness. -/
theorem step_witness_matches_queue {origin : GenerationOrigin} {c tail anchor next : Nat}
    {w : Option Witness} {x : Singleton} (ok : step origin c tail anchor w x = .accepted next) :
    (tail ≤ c ∧ w = none ∧ next = c) ∨
      (c < tail ∧ ∃ wit, w = some wit ∧ wit.index = c ∧ wit.storageAuthenticated = true) := by
  cases x <;> simp only [step] at ok <;> (repeat' split at ok) <;> simp_all <;> omega

/-- An entry that is transaction 0 is consumed, before or after due (FI-7.2-5), whenever the
witness of entry c passes the storage and raw-byte checks. -/
theorem step_inclusion_advances {origin : GenerationOrigin} {c tail anchor : Nat} {wit : Witness}
    {x : Singleton} (nonempty : c < tail) (index : wit.index = c)
    (authenticated : wit.storageAuthenticated = true) (size : wit.rawBytes ≤ 8192)
    (raw : wit.rawBytes = 0 ∨ wit.rawHash = wit.stored.txHash) (first : included wit = true) :
    step origin c tail anchor (some wit) x = .accepted (c + 1) := by
  have guard : ¬(wit.index ≠ c ∨ !wit.storageAuthenticated ∨ wit.rawBytes > 8192 ∨
      (wit.rawBytes ≠ 0 ∧ wit.rawHash ≠ wit.stored.txHash)) := by
    rw [index, authenticated]
    rcases raw with h | h <;> simp [h] <;> omega
  unfold step
  split
  · omega
  · dsimp only
    rw [ite_eq_right guard, ite_eq_left first]

/-- Before due the cursor moves only by inclusion (FI-7.2-6): a block that moves it
to c + 1 while entry c is not due has the entry as transaction 0. -/
theorem step_advance_before_due {origin : GenerationOrigin} {c tail anchor : Nat}
    {wit : Witness} {x : Singleton}
    (ok : step origin c tail anchor (some wit) x = .accepted (c + 1))
    (early : due origin anchor wit.stored.timestamp = false) :
    wit.firstHash = some wit.stored.txHash ∧ wit.firstCanonical = true ∧
      wit.firstBytes ≤ 8192 := by
  have : included wit = true := by
    cases x <;> simp only [step, early] at ok <;> (repeat' split at ok) <;> simp_all
  simpa [included, and_assoc] using this

/-- A due head entry must move (FI-7.2-10, FI-7.3-1): with c below the tail and entry c due
under the generation's origin record (FI-7.2-3), no block keeps the cursor at c. -/
theorem step_due_head_moves {origin : GenerationOrigin} {c tail anchor : Nat} {wit : Witness}
    {x : Singleton} (nonempty : c < tail) (isDue : due origin anchor wit.stored.timestamp = true) :
    step origin c tail anchor (some wit) x ≠ .accepted c := by
  intro ok
  have hc : ¬c ≥ tail := Nat.not_le.mpr nonempty
  cases x <;> simp only [step, isDue, hc, ↓reduceIte] at ok <;> (repeat' split at ok) <;> simp_all

/-- A skip is legal only under 7.2 (FI-7.2-7, FI-7.2-8, FI-7.2-11, FI-7.2-13): a block that
moves the cursor without including entry c does so only when entry c is due, the witness's raw
bytes hash to the entry and fit 8,192 bytes, and they are ineligible or the given-list build
completed empty. Age alone never removes an entry (FI-7.3-1). -/
theorem step_skip_requires {origin : GenerationOrigin} {c tail anchor : Nat} {wit : Witness}
    {x : Singleton} (ok : step origin c tail anchor (some wit) x = .accepted (c + 1))
    (skipped : included wit = false) :
    due origin anchor wit.stored.timestamp = true ∧ wit.rawHash = wit.stored.txHash ∧
      wit.rawBytes ≤ 8192 ∧ (wit.canonical = false ∨ x = .completedEmpty) := by
  cases x <;> simp only [step, skipped] at ok <;> (repeat' split at ok) <;> simp_all <;> omega

/-- An ineligible due entry is skipped whatever the build returns, so no EL is needed
(FI-7.2-7, FI-7.2-13), once the witness of entry c carries raw bytes of the stored hash. -/
theorem step_ineligible_due_skipped {origin : GenerationOrigin} {c tail anchor : Nat}
    {wit : Witness} {x : Singleton} (nonempty : c < tail) (index : wit.index = c)
    (authenticated : wit.storageAuthenticated = true) (size : wit.rawBytes ≤ 8192)
    (raw : wit.rawHash = wit.stored.txHash) (skipped : included wit = false)
    (isDue : due origin anchor wit.stored.timestamp = true) (ineligible : wit.canonical = false) :
    step origin c tail anchor (some wit) x = .accepted (c + 1) := by
  have : ¬c ≥ tail := by omega
  simp [step, this, index, authenticated, raw, skipped, isDue, ineligible]
  omega

/-- A block waits exactly when entry c is due, not included and eligible, the witness passes
the storage and raw-byte checks, and the given-list build is unavailable (FI-7.2-9). -/
theorem step_waiting_iff {origin : GenerationOrigin} {c tail anchor : Nat} {w : Option Witness}
    {x : Singleton} :
    step origin c tail anchor w x = .waiting ↔
      x = .unavailable ∧ c < tail ∧ ∃ wit, w = some wit ∧ wit.index = c ∧
        wit.storageAuthenticated = true ∧ wit.rawBytes ≤ 8192 ∧
        wit.rawHash = wit.stored.txHash ∧ included wit = false ∧
        due origin anchor wit.stored.timestamp = true ∧ wit.canonical = true := by
  constructor
  · intro ok
    cases x <;> simp only [step] at ok <;> (repeat' split at ok) <;> simp_all <;> omega
  · rintro ⟨rfl, nonempty, wit, rfl, index, authenticated, size, raw, skipped, isDue, eligible⟩
    have : ¬c ≥ tail := by omega
    simp [step, this, index, authenticated, raw, skipped, isDue, eligible]
    omega

/-- A transient build failure never decides (FI-7.2-9): with the build unavailable a block
either waits or gets the result every completed build would give it. -/
theorem step_unavailable_never_decides {origin : GenerationOrigin} {c tail anchor : Nat}
    {w : Option Witness} :
    step origin c tail anchor w .unavailable = .waiting ∨
      ∀ y, step origin c tail anchor w y = step origin c tail anchor w .unavailable := by
  have each : ∀ y, step origin c tail anchor w y = step origin c tail anchor w .unavailable ∨
      step origin c tail anchor w .unavailable = .waiting := by
    intro y
    cases w <;> cases y <;> simp only [step] <;> (repeat' split) <;> simp
  by_cases h : step origin c tail anchor w .unavailable = .waiting
  · exact .inl h
  · exact .inr fun y => (each y).resolve_right h

/-- For the head entry, a block whose timestamp reaches entry.timestamp + forcedInclusionDelay +
maxAnchorAge sees it as due (FI-7.2-3, FI-7.3-2) under a fresh anchor, both values from the
same origin record (RECOV-8.4-3). This bounds block time, not wall-clock time. -/
theorem due_at_block_time {origin : GenerationOrigin} {blockTime anchorTime submittedAt : Nat}
    (fresh : anchorFresh origin blockTime anchorTime = true)
    (late : submittedAt + origin.timing.forcedInclusionDelay + origin.timing.maxAnchorAge ≤
      blockTime) :
    due origin anchorTime submittedAt = true := by
  simp only [anchorFresh, due, decide_eq_true_eq] at *
  omega

private theorem run_cons {origin : GenerationOrigin} {c : Nat} {b : Block} {blocks : List Block}
    {cursors : List Nat} (ok : run origin c (b :: blocks) = some cursors) :
    ∃ next rest, step origin c b.tail b.anchorTime b.witness b.execution = .accepted next ∧
      run origin next blocks = some rest ∧ cursors = next :: rest := by
  simp only [run] at ok
  split at ok
  · rename_i next h
    cases hr : run origin next blocks with
    | none => simp [hr] at ok
    | some rest => exact ⟨next, rest, h, hr, by simpa [hr] using ok.symm⟩
  · simp at ok

/-- Along a run of one generation, cursors never decrease and move by 0 or 1 per block
(FI-7.2-1, FI-7.3-4): one cursor per block, each equal to the one before it or one more. -/
theorem run_cursor_steps {origin : GenerationOrigin} {c : Nat} {blocks : List Block}
    {cursors : List Nat} (ok : run origin c blocks = some cursors) :
    cursors.length = blocks.length ∧
      ∀ (i before after : Nat), (c :: cursors)[i]? = some before → cursors[i]? = some after →
        after = before ∨ after = before + 1 := by
  induction blocks generalizing c cursors with
  | nil =>
    simp only [run, Option.some.injEq] at ok
    subst ok
    simp
  | cons b blocks ih =>
    obtain ⟨next, rest, h, hr, rfl⟩ := run_cons ok
    obtain ⟨len, steps⟩ := ih hr
    refine ⟨by simp [len], fun i before after hb ha => ?_⟩
    cases i with
    | zero =>
      simp only [List.getElem?_cons_zero, Option.some.injEq] at hb ha
      subst hb ha
      rcases step_consumes_head h with e | ⟨e, -⟩ <;> omega
    | succ i => exact steps i before after (by simpa using hb) (by simpa using ha)

private theorem run_last_ge {origin : GenerationOrigin} {c : Nat} {blocks : List Block}
    {cursors : List Nat} (ok : run origin c blocks = some cursors) : c ≤ cursors.getLastD c := by
  induction blocks generalizing c cursors with
  | nil =>
    simp only [run, Option.some.injEq] at ok
    subst ok
    simp
  | cons b blocks ih =>
    obtain ⟨next, rest, h, hr, rfl⟩ := run_cons ok
    have := ih hr
    rw [List.getLastD_cons]
    rcases step_consumes_head h with e | ⟨e, -⟩ <;> omega

/-- A run of one generation consumes exactly the entries c₀, c₀ + 1, … below its last cursor,
each once and in queue order (FI-7.2-1). -/
theorem run_consumes_in_order {origin : GenerationOrigin} {c : Nat} {blocks : List Block}
    {cursors : List Nat} (ok : run origin c blocks = some cursors) :
    consumed c blocks cursors = List.range' c (cursors.getLastD c - c) := by
  induction blocks generalizing c cursors with
  | nil =>
    simp only [run, Option.some.injEq] at ok
    subst ok
    simp [consumed]
  | cons b blocks ih =>
    obtain ⟨next, rest, h, hr, rfl⟩ := run_cons ok
    have last := run_last_ge hr
    simp only [consumed, ih hr, List.getLastD_cons]
    rcases step_consumes_head h with e | ⟨e, -, wit, hw, index, -⟩
    · subst e
      simp
    · subst e
      have : rest.getLastD (c + 1) - c = (rest.getLastD (c + 1) - (c + 1)) + 1 := by omega
      rw [this, List.range'_succ]
      simp [hw, index]

/-- A validated FI trace can resume after any cut, using the cursor at that cut. -/
theorem run_drop {origin : GenerationOrigin} {cursor : Nat} {blocks : List Block}
    {cursors : List Nat} (ok : run origin cursor blocks = some cursors)
    {count after : Nat} (atCut : (cursor :: cursors)[count]? = some after) :
    run origin after (blocks.drop count) = some (cursors.drop count) := by
  induction count generalizing cursor blocks cursors with
  | zero =>
    have same : cursor = after := by simpa using atCut
    simpa [same] using ok
  | succ count ih =>
    cases blocks with
    | nil =>
      have empty : cursors = [] := by simpa [run] using ok.symm
      simp [empty] at atCut
    | cons b rest =>
      obtain ⟨next, tail, _, restOK, rfl⟩ := run_cons ok
      simpa only [List.drop_succ_cons] using ih restOK (by simpa using atCut)

/-- Every block of a run whose anchor shows the head entry due under the generation's origin
record, with the head below the tail, consumes that entry (FI-7.3-1, FI-7.2-10). -/
theorem run_serves_due_head {origin : GenerationOrigin} {c : Nat} {blocks : List Block}
    {cursors : List Nat} (ok : run origin c blocks = some cursors) :
    ∀ (i : Nat) (b : Block) (before : Nat) (wit : Witness), blocks[i]? = some b →
      (c :: cursors)[i]? = some before → before < b.tail → b.witness = some wit →
      due origin b.anchorTime wit.stored.timestamp = true → cursors[i]? = some (before + 1) := by
  induction blocks generalizing c cursors with
  | nil => simp
  | cons b blocks ih =>
    obtain ⟨next, rest, h, hr, rfl⟩ := run_cons ok
    intro i blk before wit hb hc nonempty hw isDue
    cases i with
    | zero =>
      simp only [List.getElem?_cons_zero, Option.some.injEq] at hb hc ⊢
      subst hb hc
      rw [hw] at h
      rcases step_consumes_head h with e | ⟨e, -⟩
      · subst e
        exact absurd h (step_due_head_moves nonempty isDue)
      · exact e
    | succ i =>
      exact ih hr i blk before wit (by simpa using hb) (by simpa using hc) nonempty hw isDue

/-- Accepted decoded Rust classification plus the matched singleton result yields the spec cursor. -/
theorem clientCursor_refines_step {origin : GenerationOrigin} {cursor after : Nat} {block : Block}
    (accepted : clientCursor origin cursor block = some after) :
    step origin cursor block.tail block.anchorTime block.witness block.execution = .accepted after := by
  by_cases empty : block.tail ≤ cursor
  · by_cases absent : block.witness.isNone = true <;>
      simp_all [clientCursor, clientCheck, step]
  · cases opened : block.witness with
    | none => simp [clientCursor, clientCheck, empty, opened] at accepted
    | some w =>
      simp only [clientCursor, clientCheck, step, empty, ite_false, opened] at accepted ⊢
      by_cases invalid : w.index ≠ cursor ∨ (!w.storageAuthenticated) = true ∨
          w.rawBytes > 8192 ∨ (w.rawBytes ≠ 0 ∧ w.rawHash ≠ w.stored.txHash)
      · simp only [invalid, ite_true, reduceCtorEq] at accepted
      · simp only [invalid, ite_false] at accepted ⊢
        by_cases retain : included w = true
        · simp only [retain, ite_true, Option.some.injEq, Result.accepted.injEq] at accepted ⊢
          exact accepted
        · rw [ite_eq_right retain] at accepted ⊢
          by_cases early : (!due origin block.anchorTime w.stored.timestamp) = true
          · simp only [early, ite_true, Option.some.injEq, Result.accepted.injEq] at accepted ⊢
            exact accepted
          · rw [ite_eq_right early] at accepted ⊢
            by_cases changed : w.rawHash ≠ w.stored.txHash
            · rw [ite_eq_left changed] at accepted
              contradiction
            · simp only [changed, ite_false] at accepted ⊢
              cases h : w.canonical <;> cases result : block.execution <;> simp_all

/-- A trace of committed client FI decisions yields exactly the specification's cursor trace. -/
theorem clientRun_refines_run {origin : GenerationOrigin} {cursor : Nat} {blocks : List Block}
    {cursors : List Nat} (accepted : clientRun origin cursor blocks = some cursors) :
    run origin cursor blocks = some cursors := by
  induction blocks generalizing cursor cursors with
  | nil => simpa only [run, clientRun] using accepted
  | cons block rest ih =>
    change (clientCursor origin cursor block).bind (fun after ↦
      (clientRun origin after rest).map (after :: ·)) = some cursors at accepted
    obtain ⟨after, checked, result⟩ := Option.bind_eq_some_iff.mp accepted
    obtain ⟨tail, remaining, rfl⟩ := Option.map_eq_some_iff.mp result
    simp only [run, clientCursor_refines_step checked, ih remaining, Option.map_some]

private theorem cursorSteps_last_ge {cursor : Nat} {cursors : List Nat}
    (steps : CursorSteps cursor cursors) : cursor ≤ cursors.getLastD cursor := by
  induction cursors generalizing cursor with
  | nil => simp
  | cons after rest ih =>
    rw [List.getLastD_cons]
    exact Nat.le_trans (by rcases steps.1 with h | h <;> omega) (ih steps.2)

private theorem phaseOne_stationary {cursor : Nat} {cursors : List Nat}
    (steps : CursorSteps cursor cursors) (terminal : cursors.getLastD cursor = cursor) :
    cursors = List.replicate cursors.length cursor := by
  induction cursors generalizing cursor with
  | nil => rfl
  | cons after rest ih =>
    have lower := cursorSteps_last_ge steps.2
    rw [List.getLastD_cons] at terminal
    have unchanged : after = cursor := by rcases steps.1 with h | h <;> omega
    subst after
    rw [List.length_cons, List.replicate_succ]
    exact congrArg (List.cons cursor) (ih steps.2 terminal)

private theorem run_no_pending {origin : GenerationOrigin} {cursor : Nat} {blocks : List Block}
    (idle : ∀ block ∈ blocks, block.tail ≤ cursor ∧ block.witness = none) :
    run origin cursor blocks = some (List.replicate blocks.length cursor) := by
  induction blocks with
  | nil => rfl
  | cons block rest ih =>
    obtain ⟨bound, absent⟩ := idle block (by simp)
    rw [run]
    simp only [step, bound, ite_true, absent, Option.isNone_none]
    rw [ih (fun b member ↦ idle b (List.mem_cons_of_mem _ member))]
    rfl

/-- Raiko2's matched block and cursor checks discharge FI for its no-pending-queue fragment. -/
theorem phaseOne_refines_run {origin : GenerationOrigin} {cursor : Nat} {blocks : List Block}
    {cursors : List Nat} (checked : PhaseOneChecks cursor blocks cursors) :
    run origin cursor blocks = some cursors := by
  obtain ⟨count, steps, terminal, idle⟩ := checked
  rw [phaseOne_stationary steps terminal, count]
  exact run_no_pending idle

end Etna.Design.Forced
