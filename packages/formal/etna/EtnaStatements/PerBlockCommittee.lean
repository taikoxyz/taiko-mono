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

end Etna.Design.Statements
