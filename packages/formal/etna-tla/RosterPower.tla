--------------------------- MODULE RosterPower ---------------------------
EXTENDS Naturals, Sequences

\* Each row is a distinct key and power. The fixture delivers precommits
\* in decreasing power order. Ties do not affect the cumulative power.
\* Include every charge result, even 1458. A store that incorrectly
\* retains the released bond must fail Safety with a well-defined roster.
CandidatePowers == {1458,1500,1620,1800,2000}
SharedReduced == 11
RosterTags == (1..10) \cup CandidatePowers \cup {SharedReduced}
Roster(tag) ==
    CASE tag = 1 -> << <<5,1>>, <<6,1>>, <<7,1>> >>
      [] tag = 2 -> << <<12,7>>, <<11,5>> >>
      [] tag = 3 -> << <<15,8>>, <<14,6>>, <<13,4>> >>
      [] tag = 4 -> << <<11,7>>, <<6,4>>, <<5,1>> >>
      [] tag = 5 -> << <<14,6>>, <<13,4>> >>
      \* Equal-power groups. The two shared members change weight.
      [] tag = 6 -> << <<1,1>>, <<2,1>>, <<3,1>>, <<4,1>> >>
      [] tag = 7 -> << <<3,2>>, <<4,2>>, <<5,2>>, <<6,2>> >>
      \* Replacing key 6 by key 2 leaves total power unchanged.
      [] tag = 8 -> << <<2,2>>, <<3,2>>, <<4,2>>, <<5,2>> >>
      [] tag = 9 -> << <<3,2>>, <<4,2>>, <<5,2>> >>
      \* In the missed-vote fixture the candidate tag is key 6's power
      \* in thousandths of minStake. A vacancy has no such key.
      [] tag = 10 -> << <<3,2000>>, <<4,2000>>, <<5,2000>> >>
      \* Key 4 signs in fallback too. Put the reduced power last.
      [] tag = SharedReduced -> << <<3,2000>>, <<5,2000>>, <<6,2000>>, <<4,1800>> >>
      [] tag \in CandidatePowers -> << <<3,2000>>, <<4,2000>>, <<5,2000>>, <<6,tag>> >>
Keys(r) == {r[i][1] : i \in DOMAIN r}
Weight(r, k) ==
    IF k \in Keys(r) THEN r[CHOOSE i \in DOMAIN r : r[i][1] = k][2] ELSE 0
PrefixPower(tag, n) ==
    LET r == Roster(tag)
    IN (IF n > 0 THEN r[1][2] ELSE 0) + (IF n > 1 THEN r[2][2] ELSE 0)
       + (IF n > 2 THEN r[3][2] ELSE 0) + (IF n > 3 THEN r[4][2] ELSE 0)
TotalPower(tag) == PrefixPower(tag, Len(Roster(tag)))
Enough(tag, n) == 3 * PrefixPower(tag,n) > 2 * TotalPower(tag)

\* Use the full signing set even when one of its keys has stopped.
\* A role can represent a group, or have zero power when absent.
BlockQuorum(a, b, c, voters) ==
    LET signed == (IF "A" \in voters THEN a ELSE 0)
                + (IF "B" \in voters THEN b ELSE 0)
                + (IF "C" \in voters THEN c ELSE 0)
    IN 3 * signed > 2 * (a + b + c)
========================================================================
