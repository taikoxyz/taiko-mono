import EtnaVectors.Main

/-! Conformance-vector generator: runs the model's validator-state transitions and its appendix A
encodings (extraData, snapshot seat records, miss bitmap, fallback-key preimage, chain_id, minStake and
key allowlist updates) over
enumerated cases and writes the expected accept/reject and outputs as JSON
(`testdata/etna_current_conformance`). It imports only the model and nothing imports it. -/
