#!/usr/bin/env bash
# Every check of the package except the comparison with a base revision. Needs Python 3.11 or
# later and the pinned Lean toolchain.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/check.py
python3 -m unittest discover -s scripts/tests -v
lake build EtnaModel EtnaStatements EtnaProofs EtnaWitnesses EtnaVectors
python3 ../scripts/statement_gate.py lock .
python3 ../scripts/statements_page.py .
python3 -m unittest discover -s ../scripts/tests -p test_statements_page.py -v
rm -rf .lake/vectors
lake exe etna-vectors --write .lake/vectors
diff -r --exclude README.md .lake/vectors ../../../testdata/etna_current_conformance
lake exe etna-vectors --check ../../../testdata/etna_vectors/vectors.json
mkdir -p .lake/audit
lake env lean -o .lake/audit/Audit.olean scripts/Audit.lean
LEAN_PATH="$PWD/.lake/audit" lake env lean scripts/AuditTests.lean
LEAN_PATH="$PWD/.lake/audit" lake env lean --run scripts/RunAudit.lean
# leanchecker replays every built module, and a restored cache can hold one whose source is gone.
(cd .lake/build/lib/lean && find . -name '*.olean') | while read -r olean; do
  [ -f "${olean%.olean}.lean" ] || rm ".lake/build/lib/lean/$olean"
done
for library in EtnaModel EtnaStatements EtnaProofs EtnaWitnesses EtnaVectors; do
  lake env leanchecker "$library"
done
