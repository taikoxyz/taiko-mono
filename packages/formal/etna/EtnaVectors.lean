import EtnaVectors.Main

/-! Conformance-vector generator: runs the model's snapshot seat records over enumerated cases, and
its staking ledger and its L1 Inbox over random runs, and writes the expected accept/reject and
outputs as JSON (`testdata/etna_current_conformance`). It also compares the model with the shared
vectors (`testdata/etna_vectors/vectors.json`). It imports only the model and nothing imports it. -/
