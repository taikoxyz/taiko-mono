import EtnaModel.PerBlockGuest

namespace Etna.Design.Statements
open PerBlockCommittee PerBlockGuest

/-- Two commits that pass the guest's check for one signing set share signing members that
hold more than a third of its voting power. Fallback key power carries no guarantee of
slashable collateral. -/
def ValidCommitsOverlap : Prop :=
  ∀ {rules : Rules} {verify : VerifyVote} {chainId : String} {firstHeight secondHeight : Nat}
      {firstHash secondHash : Hash} {members : List Member} {first second : Commit},
    validCommit rules verify chainId firstHeight firstHash members first = true →
    validCommit rules verify chainId secondHeight secondHash members second = true →
    votingPower members < 3 * votingPower
      (signingMembers verify chainId (signingMembers verify chainId members first) second)

end Etna.Design.Statements
