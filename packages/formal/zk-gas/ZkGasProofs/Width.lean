import ZkGasStatements

/-!
# Width agreement proofs

The headline `width_agrees_when_operands_fit`, whose type is exactly the statement
`WidthAgreesWhenOperandsFit` in `ZkGasStatements/Claims.lean`. A build enters the step model only
through `usizeBound`, `satUsize` (in `resizeMemory` and RETURNDATACOPY's source range) and, on
`alethia32`, `widenLength`. Values below 2^32 are below every build's `usizeBound` and never
saturate, and `widenLength` acts only on a length above `u32Max`; so each instruction body whose
operands fit computes the same result on every build. The lemmas below show that per body, with
the operands as the step's recorded stack items, then per category.
-/
namespace TaikoSpec.ZkGas.Proofs

open Statements

/-- A memory range of `len` bytes at `offset` that fits a 32-bit `usize`: its length, and when the
length is not zero its end. -/
def RangeFits (offset len : Nat) : Prop := len < 2 ^ 32 ∧ (len ≠ 0 → offset + len < 2 ^ 32)

theorem two32_le_usizeBound (t : Target) : 2 ^ 32 ≤ usizeBound t := by
  cases t <;> simp [usizeBound, Target.usizeBits]

theorem not_ge_usizeBound {x : Nat} (h : x < 2 ^ 32) (t : Target) : ¬x ≥ usizeBound t := by
  have := two32_le_usizeBound t
  omega

theorem usizeBound_ne_zero (t : Target) : usizeBound t ≠ 0 := by
  have := two32_le_usizeBound t
  omega

theorem satUsize_of_lt {x : Nat} (h : x < 2 ^ 32) (t : Target) : satUsize t x = x := by
  have := two32_le_usizeBound t
  simp only [satUsize, usizeMax]
  omega

theorem resizeMemory_width (t : Target) {current gas offset len : Nat}
    (h : offset + len < 2 ^ 32) :
    resizeMemory t current gas offset len = resizeMemory .usize64 current gas offset len := by
  simp only [resizeMemory, satUsize_of_lt h]

theorem expandMemory_width (t : Target) {pre : Pre} {gas offset len : Nat}
    (h : offset + len < 2 ^ 32) :
    expandMemory t pre gas offset len = expandMemory .usize64 pre gas offset len := by
  simp only [expandMemory, resizeMemory_width t h]

/-- Stack item `i` that the step records is `pre.stack.getD i 0`. -/
theorem getD_of_getElem? {pre : Pre} {i v : Nat} (h : pre.stack[i]? = some v) :
    pre.stack.getD i 0 = v := by
  simp [List.getD_eq_getElem?_getD, h]

/-! ## Instruction bodies -/

theorem memoryAccessStep_width (t : Target) (pre : Pre) (gas len : Nat)
    (h : pre.stack.getD 0 0 + len < 2 ^ 32) :
    memoryAccessStep t pre gas len = memoryAccessStep .usize64 pre gas len := by
  unfold memoryAccessStep
  rcases h0 : pre.stack[0]? with _ | offset
  · simp [stackItem, h0, bind, Except.bind]
  · rw [getD_of_getElem? h0] at h
    simp [stackItem, h0, bind, Except.bind, not_ge_usizeBound (by omega : offset < 2 ^ 32),
      expandMemory_width t h]

theorem keccakStep_width (t : Target) (pre : Pre) (gas : Nat)
    (h : RangeFits (pre.stack.getD 0 0) (pre.stack.getD 1 0)) :
    keccakStep t pre gas = keccakStep .usize64 pre gas := by
  unfold keccakStep
  rcases h0 : pre.stack[0]? with _ | offset
  · simp [stackItem, h0, bind, Except.bind]
  rcases h1 : pre.stack[1]? with _ | len
  · simp [stackItem, h0, h1, bind, Except.bind]
  rw [getD_of_getElem? h0, getD_of_getElem? h1] at h
  obtain ⟨hl, ho⟩ := h
  by_cases hz : len = 0
  · simp [stackItem, h0, h1, bind, Except.bind, hz, usizeBound_ne_zero]
  · have hs := ho hz
    simp [stackItem, h0, h1, bind, Except.bind, hz, not_ge_usizeBound hl,
      not_ge_usizeBound (by omega : offset < 2 ^ 32), expandMemory_width t hs]

theorem mcopyStep_width (t : Target) (pre : Pre) (gas : Nat)
    (h : RangeFits (max (pre.stack.getD 0 0) (pre.stack.getD 1 0)) (pre.stack.getD 2 0)) :
    mcopyStep t pre gas = mcopyStep .usize64 pre gas := by
  unfold mcopyStep
  rcases h0 : pre.stack[0]? with _ | dst
  · simp [stackItem, h0, bind, Except.bind]
  rcases h1 : pre.stack[1]? with _ | src
  · simp [stackItem, h0, h1, bind, Except.bind]
  rcases h2 : pre.stack[2]? with _ | len
  · simp [stackItem, h0, h1, h2, bind, Except.bind]
  rw [getD_of_getElem? h0, getD_of_getElem? h1, getD_of_getElem? h2] at h
  obtain ⟨hl, ho⟩ := h
  by_cases hz : len = 0
  · simp [stackItem, h0, h1, h2, bind, Except.bind, hz, usizeBound_ne_zero]
  · have hs := ho hz
    have hd : dst < 2 ^ 32 := by omega
    have hr : src < 2 ^ 32 := by omega
    simp [stackItem, h0, h1, h2, bind, Except.bind, hz, not_ge_usizeBound hl,
      not_ge_usizeBound hd, not_ge_usizeBound hr, expandMemory_width t hs]

theorem copyCostAndResize_width (t : Target) (pre : Pre) (gas memOffset len : Nat)
    (b : CopyBranches) (h : len ≠ 0 → memOffset + len < 2 ^ 32) :
    copyCostAndResize t pre gas memOffset len b =
      copyCostAndResize .usize64 pre gas memOffset len b := by
  unfold copyCostAndResize
  by_cases hz : len = 0
  · simp [hz]
  · have hs := h hz
    simp [hz, not_ge_usizeBound (by omega : memOffset < 2 ^ 32), expandMemory_width t hs]

theorem dataCopyStep_width (t : Target) (pre : Pre) (gas : Nat)
    (h : RangeFits (pre.stack.getD 0 0) (pre.stack.getD 2 0)) :
    dataCopyStep t pre gas = dataCopyStep .usize64 pre gas := by
  unfold dataCopyStep
  rcases h0 : pre.stack[0]? with _ | memOffset
  · simp [stackItem, h0, bind, Except.bind]
  rcases h2 : pre.stack[2]? with _ | len
  · simp [stackItem, h0, h2, bind, Except.bind]
  rw [getD_of_getElem? h0, getD_of_getElem? h2] at h
  obtain ⟨hl, ho⟩ := h
  simp [stackItem, h0, h2, bind, Except.bind, not_ge_usizeBound hl,
    copyCostAndResize_width t pre _ memOffset len _ ho]

theorem returndatacopyStep_width (t : Target) (pre : Pre) (gas : Nat)
    (h : RangeFits (pre.stack.getD 0 0) (pre.stack.getD 2 0))
    (hsrc : pre.stack.getD 1 0 + pre.stack.getD 2 0 < 2 ^ 32) :
    returndatacopyStep t pre gas = returndatacopyStep .usize64 pre gas := by
  unfold returndatacopyStep
  rcases h0 : pre.stack[0]? with _ | memOffset
  · simp [stackItem, h0, bind, Except.bind]
  rcases h1 : pre.stack[1]? with _ | dataOffset
  · simp [stackItem, h0, h1, bind, Except.bind]
  rcases h2 : pre.stack[2]? with _ | len
  · simp [stackItem, h0, h1, h2, bind, Except.bind]
  rw [getD_of_getElem? h0, getD_of_getElem? h2] at h
  rw [getD_of_getElem? h1, getD_of_getElem? h2] at hsrc
  obtain ⟨hl, ho⟩ := h
  have hd : dataOffset < 2 ^ 32 := by omega
  simp [stackItem, h0, h1, h2, bind, Except.bind, not_ge_usizeBound hl, satUsize_of_lt hd,
    satUsize_of_lt hsrc, copyCostAndResize_width t pre _ memOffset len _ ho]

theorem extcodecopyStep_width (t : Target) (pre : Pre) (gas : Nat)
    (h : RangeFits (pre.stack.getD 1 0) (pre.stack.getD 3 0)) :
    extcodecopyStep t pre gas = extcodecopyStep .usize64 pre gas := by
  unfold extcodecopyStep
  rcases h1 : pre.stack[1]? with _ | memOffset
  · simp [stackItem, h1, bind, Except.bind]
  rcases h3 : pre.stack[3]? with _ | len
  · simp [stackItem, h1, h3, bind, Except.bind]
  rw [getD_of_getElem? h1, getD_of_getElem? h3] at h
  obtain ⟨hl, ho⟩ := h
  by_cases hz : len = 0
  · simp [stackItem, h1, h3, bind, Except.bind, hz, usizeBound_ne_zero]
  · have hs := ho hz
    simp [stackItem, h1, h3, bind, Except.bind, hz, not_ge_usizeBound hl,
      not_ge_usizeBound (by omega : memOffset < 2 ^ 32), expandMemory_width t hs]

theorem returnStep_width (t : Target) (pre : Pre) (gas : Nat) (revert : Bool)
    (h : RangeFits (pre.stack.getD 0 0) (pre.stack.getD 1 0)) :
    returnStep t pre gas revert = returnStep .usize64 pre gas revert := by
  unfold returnStep
  rcases h0 : pre.stack[0]? with _ | offset
  · simp [stackItem, h0, bind, Except.bind]
  rcases h1 : pre.stack[1]? with _ | len
  · simp [stackItem, h0, h1, bind, Except.bind]
  rw [getD_of_getElem? h0, getD_of_getElem? h1] at h
  obtain ⟨hl, ho⟩ := h
  by_cases hz : len = 0
  · simp [stackItem, h0, h1, bind, Except.bind, hz, usizeBound_ne_zero]
  · have hs := ho hz
    simp [stackItem, h0, h1, bind, Except.bind, hz, not_ge_usizeBound hl,
      not_ge_usizeBound (by omega : offset < 2 ^ 32), expandMemory_width t hs]

theorem logStep_width (t : Target) (pre : Pre) (gas n : Nat)
    (h : RangeFits (pre.stack.getD 0 0) (pre.stack.getD 1 0)) :
    logStep t pre gas n = logStep .usize64 pre gas n := by
  unfold logStep
  rcases h0 : pre.stack[0]? with _ | offset
  · simp [stackItem, h0, bind, Except.bind]
  rcases h1 : pre.stack[1]? with _ | len
  · simp [stackItem, h0, h1, bind, Except.bind]
  rw [getD_of_getElem? h0, getD_of_getElem? h1] at h
  obtain ⟨hl, ho⟩ := h
  by_cases hz : len = 0
  · simp [stackItem, h0, h1, bind, Except.bind, hz, usizeBound_ne_zero]
  · have hs := ho hz
    simp [stackItem, h0, h1, bind, Except.bind, hz, not_ge_usizeBound hl,
      not_ge_usizeBound (by omega : offset < 2 ^ 32), expandMemory_width t hs]

theorem callRange_width (t : Target) (gas words offset len : Nat) (a b c : BranchId)
    (h : RangeFits offset len) :
    callRange t gas words offset len a b c = callRange .usize64 gas words offset len a b c := by
  obtain ⟨hl, ho⟩ := h
  unfold callRange
  by_cases hz : len = 0
  · simp [hz, usizeBound_ne_zero]
  · have hs := ho hz
    simp [hz, not_ge_usizeBound hl, not_ge_usizeBound (by omega : offset < 2 ^ 32),
      resizeMemory_width t hs]

theorem callRanges_width (t : Target) (gas words inOffset inLen outOffset outLen : Nat)
    (hi : RangeFits inOffset inLen) (ho : RangeFits outOffset outLen) :
    callRanges t gas words inOffset inLen outOffset outLen =
      callRanges .usize64 gas words inOffset inLen outOffset outLen := by
  unfold callRanges
  simp only [callRange_width t _ _ _ _ _ _ _ hi, callRange_width t _ _ _ _ _ _ _ ho]

theorem callStep_width (t : Target) (pre : Pre) (gas : Nat)
    (h : let k := if pre.op = 0xf1 ∨ pre.op = 0xf2 then 3 else 2
      RangeFits (pre.stack.getD k 0) (pre.stack.getD (k + 1) 0) ∧
        RangeFits (pre.stack.getD (k + 2) 0) (pre.stack.getD (k + 3) 0)) :
    callStep t pre gas = callStep .usize64 pre gas := by
  unfold callStep
  generalize hk : (if pre.op = 0xf1 ∨ pre.op = 0xf2 then 3 else 2) = k at h ⊢
  obtain ⟨hi, ho⟩ := h
  rcases h0 : pre.stack[k]? with _ | inOffset
  · simp [stackItem, h0, bind, Except.bind]
  rcases h1 : pre.stack[k + 1]? with _ | inLen
  · simp [stackItem, h0, h1, bind, Except.bind]
  rcases h2 : pre.stack[k + 2]? with _ | outOffset
  · simp [stackItem, h0, h1, h2, bind, Except.bind]
  rcases h3 : pre.stack[k + 3]? with _ | outLen
  · simp [stackItem, h0, h1, h2, h3, bind, Except.bind]
  rw [getD_of_getElem? h0, getD_of_getElem? h1] at hi
  rw [getD_of_getElem? h2, getD_of_getElem? h3] at ho
  simp [stackItem, h0, h1, h2, h3, bind, Except.bind, callRanges_width t _ _ _ _ _ _ hi ho]

theorem createInitcode_width (t : Target) (pre : Pre) (gas offset len : Nat)
    (h : len ≠ 0 → offset + len < 2 ^ 32) :
    createInitcode t pre gas offset len = createInitcode .usize64 pre gas offset len := by
  unfold createInitcode
  by_cases hz : len = 0
  · simp [hz]
  · have hs := h hz
    simp [hz, not_ge_usizeBound (by omega : offset < 2 ^ 32), expandMemory_width t hs]

theorem createStep_width (t : Target) (pre : Pre) (gas : Nat) (create2 : Bool)
    (h : RangeFits (pre.stack.getD 1 0) (pre.stack.getD 2 0)) :
    createStep t pre gas create2 = createStep .usize64 pre gas create2 := by
  unfold createStep
  rcases h1 : pre.stack[1]? with _ | offset
  · simp [stackItem, h1, bind, Except.bind]
  rcases h2 : pre.stack[2]? with _ | len
  · simp [stackItem, h1, h2, bind, Except.bind]
  rw [getD_of_getElem? h1, getD_of_getElem? h2] at h
  obtain ⟨hl, ho⟩ := h
  simp [stackItem, h1, h2, bind, Except.bind, not_ge_usizeBound hl,
    createInitcode_width t pre _ offset len ho]

/-! ## Every category -/

/-- The values of one range of `usizeOperands` fit exactly when the range does. -/
theorem rangeFits_of {offset len : Nat}
    (h : ∀ v ∈ (if len = 0 then [] else [len, offset + len]), v < 2 ^ 32) :
    RangeFits offset len := by
  by_cases hz : len = 0
  · exact ⟨by omega, fun h' => absurd hz h'⟩
  · simp only [hz, ite_false, List.mem_cons, List.not_mem_nil, or_false] at h
    exact ⟨h len (Or.inl rfl), fun _ => h _ (Or.inr rfl)⟩

theorem fits_left {a b : List Nat} (h : ∀ v ∈ a ++ b, v < 2 ^ 32) : ∀ v ∈ a, v < 2 ^ 32 :=
  fun v hv => h v (List.mem_append_left _ hv)

theorem fits_right {a b : List Nat} (h : ∀ v ∈ a ++ b, v < 2 ^ 32) : ∀ v ∈ b, v < 2 ^ 32 :=
  fun v hv => h v (List.mem_append_right _ hv)

/-- Every instruction whose `usizeOperands` fit computes the same result on every build. -/
theorem instruction_width (t : Target) (pre : Pre) (gas : Nat)
    (h : ∀ v ∈ usizeOperands pre, v < 2 ^ 32) :
    instruction t pre gas (classify pre.op) = instruction .usize64 pre gas (classify pre.op) := by
  unfold usizeOperands at h
  generalize classify pre.op = c at h ⊢
  cases c
  case memoryAccess len =>
    exact memoryAccessStep_width t pre gas len (h _ (List.mem_singleton.2 rfl))
  case mcopy => exact mcopyStep_width t pre gas (rangeFits_of h)
  case keccak => exact keccakStep_width t pre gas (rangeFits_of h)
  case dataCopy => exact dataCopyStep_width t pre gas (rangeFits_of h)
  case returndatacopy =>
    exact returndatacopyStep_width t pre gas (rangeFits_of (fits_left h))
      (fits_right h _ (List.mem_singleton.2 rfl))
  case extcodecopy => exact extcodecopyStep_width t pre gas (rangeFits_of h)
  case ret revert => exact returnStep_width t pre gas revert (rangeFits_of h)
  case log n => exact logStep_width t pre gas n (rangeFits_of h)
  case call =>
    exact callStep_width t pre gas ⟨rangeFits_of (fits_left h), rangeFits_of (fits_right h)⟩
  case create create2 => exact createStep_width t pre gas create2 (rangeFits_of h)
  all_goals rfl

/-- alethia-reth's adapter leaves the instruction's result alone when the length fits 32 bits. -/
theorem widenLength_of_fits {pre : Pre} {gas : Nat} {w : WideLength}
    (h : pre.stack.getD w.index 0 < 2 ^ 32) (r : StepResult) : widenLength pre gas w r = r := by
  unfold widenLength
  split
  · rename_i len hlen
    rw [getD_of_getElem? hlen] at h
    have : ¬u32Max < len := by simp only [u32Max]; omega
    simp [this]
  · rfl

/-- The length an adapted instruction reads is one of its `usizeOperands`' range lengths. -/
theorem wideLength_fits {pre : Pre} {w : WideLength}
    (hw : wideLength (classify pre.op) = some w) (h : ∀ v ∈ usizeOperands pre, v < 2 ^ 32) :
    pre.stack.getD w.index 0 < 2 ^ 32 := by
  unfold usizeOperands at h
  generalize classify pre.op = c at h hw
  cases c <;> simp only [wideLength, reduceCtorEq, Option.some.injEq] at hw <;> subst hw
  all_goals exact (rangeFits_of h).1

/-- Every body whose `usizeOperands` fit computes the same result on every build. -/
theorem body_width (t : Target) (pre : Pre) (gas : Nat)
    (h : ∀ v ∈ usizeOperands pre, v < 2 ^ 32) :
    body t pre gas (classify pre.op) = body .usize64 pre gas (classify pre.op) := by
  unfold body
  rw [instruction_width t pre gas h]
  cases t
  · rfl
  · rfl
  · cases hw : wideLength (classify pre.op) with
    | none => rfl
    | some w => simp only [widenLength_of_fits (wideLength_fits hw h)]

/-! ## Headline -/

/-- On Unzen, a step whose `usizeOperands` fit 32 bits has the same result on every build. -/
theorem width_agrees_when_operands_fit : WidthAgreesWhenOperandsFit := by
  intro t pre h
  simp only [stepOutcome, stepOutcomeOn]
  by_cases hs : pre.gas < staticGas pre.op
  · simp [hs]
  · simp [hs, body_width t pre _ h]

end TaikoSpec.ZkGas.Proofs
