import EtnaProofs.Forced

namespace Etna.ForcedRegression
open Etna.Design Etna.Design.Forced Etna.Design.PerBlockCommittee Etna.Design.L2StakingProtocol

/-! Two generations whose origin records differ only in forcedInclusionDelay: 60 s in `short`,
120 s in `long`, with maxAnchorAge 300 s in both. Entry 0 has hash 7 and was submitted at 100;
entry 1 has hash 9 and was submitted at 150. -/

private def short : GenerationOrigin := ⟨10, 1, 50, 0, ⟨60, 300⟩⟩
private def long : GenerationOrigin := ⟨20, 2, 90, 0, ⟨120, 300⟩⟩
private def entry0 : Entry := ⟨7, 100, 3⟩
private def entry1 : Entry := ⟨9, 150, 4⟩

/-- Entry 0's witness: raw bytes of the stored hash, eligible, and not transaction 0. -/
private def skip0 : Witness := ⟨0, entry0, true, 7, 120, true, some 8, true, 100⟩
/-- Entry 0 as transaction 0; proposers leave the raw bytes empty for an inclusion. -/
private def include0 : Witness := ⟨0, entry0, true, 0, 0, true, some 7, true, 120⟩
/-- Entry 0 blanked by recovery: the stored hash is the empty string's (here 99), the raw
bytes are empty and ineligible. -/
private def blank0 : Witness := ⟨0, ⟨99, 100, 3⟩, true, 99, 0, false, none, false, 0⟩
private def include1 : Witness := ⟨1, entry1, true, 0, 0, true, some 9, true, 90⟩

private def builds : List Singleton := [.unavailable, .completedRetained, .inconsistent, .completedEmpty]

-- The same entry and anchor are due under one generation's origin record and not the other's.
example : (due short 160 100, due long 160 100) = (true, false) := by decide

-- So the same block skips entry 0 in the first generation and keeps it in the second.
example : (step short 0 1 160 (some skip0) .completedEmpty, step long 0 1 160 (some skip0) .completedEmpty) =
    (.accepted 1, .accepted 0) := by decide

-- Due and eligible: the given-list build decides, and a transient failure waits.
example : builds.map (step short 0 1 160 (some skip0)) =
    [.waiting, .rejected, .rejected, .accepted 1] := by decide

-- Not due: c is unchanged and no build is consulted.
example : builds.map (step long 0 1 160 (some skip0)) = List.replicate 4 (.accepted 0) := by decide

-- Transaction 0 is the entry: c + 1 before and after due.
example : (step long 0 1 160 (some include0) .unavailable, step short 0 1 160 (some include0) .unavailable) =
    (.accepted 1, .accepted 1) := by decide

-- A longer or non-canonical transaction 0 with the stored hash is not an inclusion.
example : (step long 0 1 160 (some { include0 with firstBytes := 8193 }) .completedEmpty,
    step long 0 1 160 (some { include0 with firstCanonical := false }) .completedEmpty) =
    (.accepted 0, .accepted 0) := by decide

-- Empty queue: no witness keeps c; a witness is rejected.
example : (step short 1 1 160 none .unavailable, step short 1 1 160 (some skip0) .completedEmpty) =
    (.accepted 1, .rejected) := by decide

-- Nonempty queue: a missing, misplaced, unauthenticated, oversized or mismatched witness is
-- rejected, and empty raw bytes cannot skip a nonempty submission.
example : [none, some { skip0 with index := 1 }, some { skip0 with storageAuthenticated := false },
    some { skip0 with rawBytes := 8193 }, some { skip0 with rawHash := 8 },
    some { skip0 with rawHash := 0, rawBytes := 0 }].map
      (fun w ↦ step short 0 1 160 w .completedEmpty) = List.replicate 6 .rejected := by decide

-- A blanked entry is skipped once due whatever the build returns, and kept before.
example : (builds.map (step short 0 1 160 (some blank0)), builds.map (step long 0 1 160 (some blank0))) =
    (List.replicate 4 (.accepted 1), List.replicate 4 (.accepted 0)) := by decide

-- FI-7.3-2 at its edge: block time 460 with a 300 s old anchor at 160 sees entry 0 due under
-- `short`. Under `long` the bound is 520 and the entry is not yet due at that anchor.
example : due short 160 100 = true := due_at_block_time (blockTime := 460) (by decide) (by decide)
example : (anchorFresh long 460 160, due long 160 100) = (true, false) := by decide

/-! A run of four blocks. Entry 0 is not due at anchor 120 and due at 160 under `short`. -/

private def blocks : List Block :=
  [⟨120, 2, some skip0, .completedEmpty⟩, ⟨160, 2, some skip0, .completedEmpty⟩,
    ⟨170, 2, some include1, .unavailable⟩, ⟨300, 2, none, .unavailable⟩]

-- Under `short` the run keeps entry 0, skips it, includes entry 1 and then finds the queue empty.
example : run short 0 blocks = some [0, 1, 2, 2] := by decide
example : consumed 0 blocks [0, 1, 2, 2] = [0, 1] := by decide
example : consumed 0 blocks [0, 1, 2, 2] = List.range' 0 2 :=
  run_consumes_in_order (origin := short) (by decide)

-- The block at anchor 160 sees entry 0 due, so it consumes it.
example : [0, 1, 2, 2][1]? = some (0 + 1) :=
  run_serves_due_head (origin := short) (c := 0) (blocks := blocks) (by decide) 1 _ 0 skip0 rfl rfl
    (by decide) rfl (by decide)

-- Under `long` entry 0 is not yet due at 160, so the third block's witness of entry 1 is
-- rejected and the run fails.
example : run long 0 blocks = none := by decide

-- A due eligible entry with the build unavailable stops the run.
example : run short 0 [⟨160, 2, some skip0, .unavailable⟩] = none := by decide

-- The decoded Rust/EL checks reproduce the same mixed cursor trace as the spec.
example : clientRun short 0 blocks = some [0, 1, 2, 2] := by decide
example : run short 0 blocks = some [0, 1, 2, 2] :=
  clientRun_refines_run (by decide : clientRun short 0 blocks = some [0, 1, 2, 2])

-- No committed cursor is emitted for a retained, unavailable or mismatched singleton.
example : builds.map (fun e ↦ clientCursor short 0 ⟨160, 2, some skip0, e⟩) =
    [none, none, none, some 1] := by decide

-- A proof may start above zero, if every authenticated anchor has no pending entry.
private def drained : List Block := [⟨120, 1, none, .unavailable⟩, ⟨160, 2, none, .unavailable⟩]

example : run short 2 drained = some [2, 2] := phaseOne_refines_run (by
  refine ⟨rfl, ?_, rfl, ?_⟩
  · exact ⟨Or.inl rfl, Or.inl rfl, trivial⟩
  · intro block member
    rcases List.mem_cons.mp member with rfl | singleton
    · decide
    · rw [List.mem_singleton.mp singleton]
      decide)

end Etna.ForcedRegression
