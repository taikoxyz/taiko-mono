import EtnaModel.PerBlockCommittee

namespace Etna.Design.Statements
open PerBlockCommittee

/-- Each bit is the disjunction of the misses for all parent validators mapped to that seat. -/
def MissBitmapBitIff : Prop :=
  ∀ {parentAddresses flags : List Nat} {liveWord : Nat → Nat} {bitmap : Nat},
    missBitmap false parentAddresses flags liveWord = some bitmap →
    ∀ (seat : Nat),
    bitmap.testBit seat = true ↔ ∃ address flag,
      (address, flag) ∈ parentAddresses.zip flags ∧ flag ≠ commitFlag ∧
        liveSeat (liveWord address) = some seat

/-- The miss bitmap has no set bit outside the 128 real seat positions. -/
def MissBitmapHighBitsClear : Prop :=
  ∀ {parentAddresses flags : List Nat} {liveWord : Nat → Nat} {bitmap seat : Nat},
    missBitmap false parentAddresses flags liveWord = some bitmap →
    seatCount ≤ seat →
    bitmap.testBit seat = false

end Etna.Design.Statements
