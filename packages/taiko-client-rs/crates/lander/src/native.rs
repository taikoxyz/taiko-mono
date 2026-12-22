//! Lossless decoding of stock block RPC JSON.

use base64::{Engine as _, engine::general_purpose::STANDARD};
use etna_core::comet::native::{RawBlock, evidence::Sum as RawEvidence};
use serde_json::Value;
use tendermint_proto::{
    google::protobuf::Timestamp,
    v0_38::types::{Commit as RawCommit, Header as RawHeader, Vote as RawVote},
};

/// Decodes stock block RPC JSON losslessly.
pub fn decode_block(mut value: serde_json::Value) -> Result<RawBlock, String> {
    if let Some(evidence) = value.pointer_mut("/evidence/evidence").and_then(Value::as_array_mut) {
        for item in evidence {
            if item.get("type").and_then(Value::as_str) == Some("tendermint/DuplicateVoteEvidence")
            {
                for vote in ["vote_a", "vote_b"] {
                    if let Some(vote) = item.pointer_mut(&format!("/value/{vote}")) {
                        decode_vote_extensions(vote)?;
                    }
                }
                continue;
            }
            if item.get("type").and_then(Value::as_str) !=
                Some("tendermint/LightClientAttackEvidence")
            {
                continue;
            }
            if let Some(fields) = item.get_mut("value").and_then(Value::as_object_mut) {
                for (go, proto) in [
                    ("ConflictingBlock", "conflicting_block"),
                    ("CommonHeight", "common_height"),
                    ("ByzantineValidators", "byzantine_validators"),
                    ("TotalVotingPower", "total_voting_power"),
                    ("Timestamp", "timestamp"),
                ] {
                    if let Some(field) = fields.remove(go) &&
                        fields.insert(proto.into(), field).is_some()
                    {
                        return Err(format!("duplicate light-client evidence field {proto}"));
                    }
                }
            }
        }
    }
    check_block_timestamps(&value)?;
    let mut block: RawBlock = serde_json::from_value(value).map_err(|e| e.to_string())?;
    restore_block_times(&mut block);
    Ok(block)
}

/// Rejects an absent, null or malformed timestamp while JSON still shows its presence.
fn check_timestamp(value: &Value, field: &str) -> Result<(), String> {
    let timestamp = value.get(field).ok_or_else(|| format!("missing {field}"))?;
    if !timestamp.is_string() {
        return Err(format!("{field} must be an explicit RFC3339 timestamp"));
    }
    serde_json::from_value::<Timestamp>(timestamp.clone()).map(|_| ()).map_err(|e| e.to_string())
}

/// [`check_timestamp`] for each commit slot.
fn check_commit_timestamps(commit: &Value) -> Result<(), String> {
    if let Some(signatures) = commit.get("signatures").and_then(Value::as_array) {
        for signature in signatures {
            check_timestamp(signature, "timestamp")?;
        }
    }
    Ok(())
}

/// [`check_timestamp`] for every present node of a block, nested evidence included.
fn check_block_timestamps(block: &Value) -> Result<(), String> {
    if let Some(header) = block.get("header").filter(|v| !v.is_null()) {
        check_timestamp(header, "time")?;
    }
    if let Some(commit) = block.get("last_commit").filter(|v| !v.is_null()) {
        check_commit_timestamps(commit)?;
    }
    if let Some(evidence) = block.pointer("/evidence/evidence").and_then(Value::as_array) {
        for item in evidence {
            let Some(fields) = item.get("value") else { continue };
            match item.get("type").and_then(Value::as_str) {
                Some("tendermint/DuplicateVoteEvidence") => {
                    // The SDK accepts Go's exported name as well as protobuf-shaped JSON.
                    let field =
                        if fields.get("timestamp").is_some() { "timestamp" } else { "Timestamp" };
                    check_timestamp(fields, field)?;
                    for name in ["vote_a", "vote_b"] {
                        if let Some(vote) = fields.get(name).filter(|v| !v.is_null()) {
                            check_timestamp(vote, "timestamp")?;
                        }
                    }
                }
                Some("tendermint/LightClientAttackEvidence") => {
                    // Exported aliases have already been normalized by decode_block.
                    check_timestamp(fields, "timestamp")?;
                    if let Some(header) = fields
                        .pointer("/conflicting_block/signed_header/header")
                        .filter(|v| !v.is_null())
                    {
                        check_timestamp(header, "time")?;
                    }
                    if let Some(commit) = fields
                        .pointer("/conflicting_block/signed_header/commit")
                        .filter(|v| !v.is_null())
                    {
                        check_commit_timestamps(commit)?;
                    }
                }
                _ => {}
            }
        }
    }
    Ok(())
}

/// [`restore_header_time`] for every time in `block`.
fn restore_block_times(block: &mut RawBlock) {
    if let Some(header) = &mut block.header {
        restore_header_time(header);
    }
    if let Some(commit) = &mut block.last_commit {
        restore_commit_times(commit);
    }
    for evidence in block.evidence.iter_mut().flat_map(|list| list.evidence.iter_mut()) {
        match evidence.sum.as_mut() {
            Some(RawEvidence::DuplicateVoteEvidence(duplicate)) => {
                for vote in [&mut duplicate.vote_a, &mut duplicate.vote_b].into_iter().flatten() {
                    restore_vote_time(vote);
                }
            }
            Some(RawEvidence::LightClientAttackEvidence(attack)) => {
                let signed = attack
                    .conflicting_block
                    .as_mut()
                    .and_then(|light| light.signed_header.as_mut());
                if let Some(signed) = signed {
                    if let Some(header) = &mut signed.header {
                        restore_header_time(header);
                    }
                    if let Some(commit) = &mut signed.commit {
                        restore_commit_times(commit);
                    }
                }
            }
            None => {}
        }
    }
}

/// Restores a Unix-epoch time the SDK's JSON adapter erased. Safe because
/// `check_block_timestamps` already rejected null and missing times.
fn restore_header_time(header: &mut RawHeader) {
    header.time.get_or_insert_with(Default::default);
}

/// [`restore_header_time`] for every signature of `commit`.
fn restore_commit_times(commit: &mut RawCommit) {
    for signature in &mut commit.signatures {
        signature.timestamp.get_or_insert_with(Default::default);
    }
}

/// [`restore_header_time`] for a vote.
fn restore_vote_time(vote: &mut RawVote) {
    vote.timestamp.get_or_insert_with(Default::default);
}

/// Turns a vote's base64 extension strings into the byte arrays the proto JSON adapter reads.
fn decode_vote_extensions(vote: &mut Value) -> std::result::Result<(), String> {
    for field in ["extension", "extension_signature"] {
        let Some(slot) = vote.get_mut(field) else { continue };
        let Some(encoded) = slot.as_str() else { continue };
        let bytes = STANDARD
            .decode(encoded)
            .map_err(|e| format!("duplicate vote evidence {field} base64: {e}"))?;
        *slot = Value::from(bytes);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use etna_core::comet::native::Commit;
    use prost::Message;
    fn unhex(value: &str) -> Vec<u8> {
        value
            .as_bytes()
            .as_chunks::<2>()
            .0
            .iter()
            .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
            .collect()
    }

    #[test]
    fn stock_native_rpc_preserves_original_protobufs() {
        for fixture in [
            include_str!("../../etna-core/testdata/cometbft-v0.40/vectors.json"),
            include_str!("../../etna-core/testdata/cometbft-v0.40/differential.json"),
        ] {
            let fixture: serde_json::Value = serde_json::from_str(fixture).unwrap();
            for vector in fixture["vectors"].as_array().unwrap() {
                let name = &vector["name"];
                let raw = decode_block(vector["block_rpc"]["block"].clone())
                    .unwrap_or_else(|e| panic!("{name}: {e}"));
                let bytes = unhex(vector["block_proto"].as_str().unwrap());
                assert!(raw.encode_to_vec() == bytes, "{name}: block RPC must retain exact bytes");
                let commit: Commit =
                    serde_json::from_value(vector["commit_rpc"]["signed_header"]["commit"].clone())
                        .unwrap_or_else(|e| panic!("{name}: {e}"));
                if let Some(encoded) = vector["commit_proto"].as_str() {
                    assert!(
                        RawCommit::from(commit).encode_to_vec() == unhex(encoded),
                        "{name}: commit RPC must retain exact bytes"
                    );
                }
            }
        }
    }

    #[test]
    fn rejects_ambiguous_light_client_json_field_aliases() {
        let fixture: serde_json::Value = serde_json::from_str(include_str!(
            "../../etna-core/testdata/cometbft-v0.40/vectors.json"
        ))
        .unwrap();
        let vector = fixture["vectors"]
            .as_array()
            .unwrap()
            .iter()
            .find(|v| v["name"] == "light_client_attack")
            .unwrap();
        let mut block = vector["block_rpc"]["block"].clone();
        let fields = block["evidence"]["evidence"][0]["value"].as_object_mut().unwrap();
        fields.insert("conflicting_block".into(), fields["ConflictingBlock"].clone());
        assert!(decode_block(block).is_err());
    }
    fn fixture_vector(file: &str, name: &str) -> Value {
        let fixture: Value = serde_json::from_str(match file {
            "evidence" => include_str!("../../etna-core/testdata/cometbft-v0.40/vectors.json"),
            "differential" => {
                include_str!("../../etna-core/testdata/cometbft-v0.40/differential.json")
            }
            _ => unreachable!(),
        })
        .unwrap();
        fixture["vectors"].as_array().unwrap().iter().find(|v| v["name"] == name).unwrap().clone()
    }

    fn omit_or_null(value: &mut Value, path: &str, omit: bool) {
        assert!(value.pointer(path).is_some(), "fixture field {path}");
        if omit {
            let (parent, field) = path.rsplit_once('/').unwrap();
            value.pointer_mut(parent).unwrap().as_object_mut().unwrap().remove(field);
        } else {
            *value.pointer_mut(path).unwrap() = Value::Null;
        }
    }

    #[test]
    fn block_rpc_rejects_missing_or_null_nested_timestamps() {
        let mut accepted = Vec::new();
        for (file, name, path) in [
            ("differential", "header_at_unix_epoch", "/header/time"),
            (
                "differential",
                "last_commit_sig_at_unix_epoch",
                "/last_commit/signatures/1/timestamp",
            ),
            (
                "differential",
                "last_commit_nil_sig_at_unix_epoch",
                "/last_commit/signatures/1/timestamp",
            ),
            (
                "differential",
                "duplicate_votes_at_unix_epoch",
                "/evidence/evidence/0/value/vote_a/timestamp",
            ),
            (
                "differential",
                "duplicate_votes_at_unix_epoch",
                "/evidence/evidence/0/value/vote_b/timestamp",
            ),
            (
                "differential",
                "duplicate_votes_at_unix_epoch",
                "/evidence/evidence/0/value/Timestamp",
            ),
            (
                "evidence",
                "light_client_attack",
                "/evidence/evidence/0/value/ConflictingBlock/signed_header/header/time",
            ),
            (
                "evidence",
                "light_client_attack",
                "/evidence/evidence/0/value/ConflictingBlock/signed_header/commit/signatures/0/timestamp",
            ),
            ("evidence", "light_client_attack", "/evidence/evidence/0/value/Timestamp"),
        ] {
            let original = fixture_vector(file, name)["block_rpc"]["block"].clone();
            assert!(decode_block(original.clone()).is_ok());
            for omit in [false, true] {
                let mut json = original.clone();
                omit_or_null(&mut json, path, omit);
                if decode_block(json).is_ok() {
                    accepted.push(format!("{name} {path} omit={omit}"));
                }
            }
        }
        assert!(accepted.is_empty(), "malformed block timestamps accepted: {accepted:?}");
    }
}
