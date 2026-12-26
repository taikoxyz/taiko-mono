import EtnaModel.L2Staking
import EtnaVectors.Json

namespace Etna.Vectors.MinStake
open Design Design.L2Staking

private def unit : Nat := 10^24
private def config : Config := ⟨4, unit, 10^18, 3, 9, 100, 302529, 100, 21, 20, 1000, 0⟩
private def adapters : Adapters := ⟨fun _ _ _ ↦ true, fun _ _ _ ↦ none, fun _ ↦ true⟩

-- Seat 0 holds bond 4 after the first bond exits. Bond order would release 3 before 4.
private def ledger : State :=
  let stakes := [unit, 3 * unit, 2 * unit, 3 * unit / 2]
  let calls := stakes.zipIdx.map fun (stake, i) ↦
    (127, Call.transaction 227 (i + 1) (.register ⟨i + 1, 2, i + 1⟩ stake 0))
  runCalls adapters (State.empty config) (calls ++
    [(127, .transaction 227 1 (.requestExit 0)),
     (127, .transaction 227 5 (.register ⟨5, 2, 6⟩ unit 0)),
     (128, .blockStart 0 0 true)])

private def event : MinStakeEvent → JVal
  | .minStakeUpdated value =>
    let (topics, data) := Encoding.minStakeUpdatedLog value
    jObj [("event", jStr "MinStakeUpdated"), ("topics", jRow (topics.map (jUint 32))),
      ("data", jHex data)]
  | .seatReleased id seat =>
    jObj [("event", jStr "SeatReleased"), ("bondId", jNat id), ("seat", jNat seat)]

private def caseOf (name : String) (caller value : Nat) (allowed : Bool)
    (released : List (Nat × Nat)) : Except String JVal := do
  let result := execute ledger adapters ⟨128, 228, caller, false⟩ (.setMinStake value)
  let events := (result.map Result.minStakeEvents).getD []
  let after := (result.map Result.state).getD ledger
  let expected := if allowed then
    .minStakeUpdated value :: released.map (fun (id, seat) ↦ MinStakeEvent.seatReleased id seat)
    else []
  ensure (result.isSome == allowed && events == expected &&
    after.minStake == (if allowed then value else config.minStake) &&
    after.snapshot == ledger.snapshot) ("min_stake " ++ name ++ ": unexpected update")
  pure (jObj [
    ("id", jStr name), ("rules", jStrs ["STAKE-4.1-40a", "ENC-A-54", "ENC-A-55"]),
    ("caller", jNat caller), ("value", jUint 32 value),
    ("calldata", jHex (Encoding.setMinStakeCalldata value)),
    ("expect", jObj [("accepted", jBool result.isSome), ("minStake", jUint 32 after.minStake),
      ("events", jArr (events.map event)),
      ("seats", jRow ((List.range config.nMax).map fun seat ↦
        ((bondInSeat after seat).map jNat).getD jNull))])])

def file : Except String String := do
  let seats ← (List.range config.nMax).mapM fun seat ↦ do
    let some id := bondInSeat ledger seat | throw "min_stake: missing seat"
    let some bond := bondAt ledger id | throw "min_stake: missing bond"
    pure (jRow [jNat id, jUint 32 bond.effStake])
  let cases ← [
    caseOf "not-owner" 1 (2 * unit) false [],
    caseOf "below-vp-unit" config.dao (config.vpUnit - 1) false [],
    caseOf "vp-unit" config.dao config.vpUnit true [],
    caseOf "unchanged" config.dao unit true [],
    caseOf "raise" config.dao (2 * unit) true [(4, 0), (3, 3)],
    caseOf "uint256-max" config.dao (limit256 - 1) true [(4, 0), (1, 1), (2, 2), (3, 3)]
  ].mapM id
  pure (jObj [
    ("schema", jStr "etna-current-min-stake-1"),
    ("owner", jNat config.dao), ("vpUnit", jUint 32 config.vpUnit),
    ("minStake", jUint 32 ledger.minStake), ("seats", jArr seats),
    ("vectors", jArr cases)] 0 ++ "\n")

end Etna.Vectors.MinStake
