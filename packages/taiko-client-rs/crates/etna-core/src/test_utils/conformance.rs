//! The vectors that the Etna model generates; the README in `testdata/etna_current_conformance`
//! gives the schema of each file.

use serde::de::DeserializeOwned;
use serde_json::Value;

/// `chain_id.json`.
pub(crate) const CHAIN_ID: &str =
    include_str!("../../../../../../testdata/etna_current_conformance/chain_id.json");
/// `extra_data.json`.
pub(crate) const EXTRA_DATA: &str =
    include_str!("../../../../../../testdata/etna_current_conformance/extra_data.json");
/// `fallback_keys.json`.
pub(crate) const FALLBACK_KEYS: &str =
    include_str!("../../../../../../testdata/etna_current_conformance/fallback_keys.json");
/// `miss_bitmap.json`.
pub(crate) const MISS_BITMAP: &str =
    include_str!("../../../../../../testdata/etna_current_conformance/miss_bitmap.json");
/// `snapshot_seats.json`.
pub(crate) const SNAPSHOT_SEATS: &str =
    include_str!("../../../../../../testdata/etna_current_conformance/snapshot_seats.json");

/// Every case of `section` in `file` with its id; at least one.
pub(crate) fn cases<T: DeserializeOwned>(file: &str, section: &str) -> Vec<(String, T)> {
    let mut document: Value =
        serde_json::from_str(file).expect("the conformance vectors are valid JSON");
    let Value::Array(cases) = document[section].take() else {
        panic!("the conformance file has no {section}");
    };
    assert!(!cases.is_empty(), "the conformance file has no case in {section}");
    cases
        .into_iter()
        .map(|case| {
            let id = case["id"].as_str().expect("every conformance case has an id").to_owned();
            let case = serde_json::from_value(case).unwrap_or_else(|e| panic!("{id}: {e}"));
            (id, case)
        })
        .collect()
}
