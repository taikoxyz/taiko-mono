//! Exact V1 ABI encoding binding chain state, the deployment's configuration hash and cut leaves.

use crate::{contracts::IEtnaInbox::LandInput, types::LandingSnapshot};
use alloy_primitives::{B256, U256, keccak256};

/// Byte length of the static fifteen-word public statement preimage.
const PREIMAGE_BYTES: usize = 15 * 32;

/// Hash Solidity's packed ordered bytes32 list, with no array offset or length words. The blob
/// hashes and the cut leaves of a statement are both hashed this way.
fn packed_hash(hashes: &[B256]) -> B256 {
    keccak256(hashes.iter().flat_map(|h| h.as_slice()).copied().collect::<Vec<_>>())
}

/// The `cutLeaf` of one height: keccak256 of its height, EL hash and Comet hash words.
pub fn cut_leaf(height: u64, el_hash: B256, comet_hash: B256) -> B256 {
    keccak256([U256::from(height).to_be_bytes::<32>(), el_hash.0, comet_hash.0].concat())
}

/// Encode the fifteen static ABI words of the Inbox V1 statement. The parent words are the
/// stored record of parent p: `snapshot` is the batch's, not the latest checkpoint's.
fn preimage(
    snapshot: &LandingSnapshot,
    input: &LandInput,
    reference_hash: B256,
    blob_hashes: &[B256],
    leaves: &[B256],
) -> [u8; PREIMAGE_BYTES] {
    let mut tag = [0u8; 32];
    tag[..b"TAIKO_ETNA_LAND_V1".len()].copy_from_slice(b"TAIKO_ETNA_LAND_V1");
    let mut inbox = [0u8; 32];
    inbox[12..].copy_from_slice(snapshot.inbox.as_slice());
    let words = [
        tag,
        snapshot.l1_chain_id.to_be_bytes::<32>(),
        inbox,
        U256::from(snapshot.generation).to_be_bytes::<32>(),
        input.parentHeight.to_be_bytes::<32>(),
        snapshot.checkpoint_hash.0,
        snapshot.checkpoint_comet_hash.0,
        snapshot.config_hash.0,
        input.lastHeight.to_be_bytes::<32>(),
        input.lastBlockHash.0,
        input.lastCometHash.0,
        input.lastStateRoot.0,
        reference_hash.0,
        packed_hash(blob_hashes).0,
        packed_hash(leaves).0,
    ];
    let mut out = [0; PREIMAGE_BYTES];
    for (word, target) in words.iter().zip(out.as_chunks_mut::<32>().0.iter_mut()) {
        target.copy_from_slice(word);
    }
    out
}

/// Compute the V1 job identity from coherent state, immutable outputs and ordered blobs.
pub fn hash(
    snapshot: &LandingSnapshot,
    input: &LandInput,
    reference_hash: B256,
    blob_hashes: &[B256],
    leaves: &[B256],
) -> B256 {
    keccak256(preimage(snapshot, input, reference_hash, blob_hashes, leaves))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{
        chain::{Chain, batch},
        vectors,
    };

    /// The pinned statement `index`'s snapshot, input, reference hash and blob hashes.
    fn vector(index: usize) -> (LandingSnapshot, LandInput, B256, Vec<B256>) {
        let path = |key: &str| format!("/land_statements/{index}/inputs/{key}");
        let mut snapshot = Chain::new(0, 0).inbox();
        snapshot.l1_chain_id = vectors::u256_at(&path("l1_chain_id"));
        snapshot.inbox = vectors::address_at(&path("inbox"));
        snapshot.generation = vectors::u64_at(&path("generation"));
        snapshot.checkpoint_height = vectors::u64_at(&path("parent_height"));
        snapshot.checkpoint_hash = vectors::b256_at(&path("parent_hash"));
        snapshot.checkpoint_comet_hash = vectors::b256_at(&path("parent_comet_hash"));
        snapshot.config_hash = vectors::b256_at(&path("config_hash"));
        let input = LandInput {
            parentHeight: vectors::u256_at(&path("parent_height")),
            lastHeight: vectors::u256_at(&path("last_height")),
            lastBlockHash: vectors::b256_at(&path("last_block_hash")),
            lastCometHash: vectors::b256_at(&path("last_comet_hash")),
            lastStateRoot: vectors::b256_at(&path("last_state_root")),
            l1ReferenceBlockNumber: vectors::u256_at(&path("l1_reference_block_number")),
        };
        (
            snapshot,
            input,
            vectors::b256_at(&path("l1_reference_block_hash")),
            vectors::b256s_at(&path("blob_hashes")),
        )
    }

    /// The leaves strictly inside the statement's (p, h), from the shared cut table.
    fn leaves(index: usize) -> Vec<B256> {
        let path = |key: &str| format!("/land_statements/{index}/inputs/{key}");
        (vectors::u64_at(&path("parent_height")) + 1..vectors::u64_at(&path("last_height")))
            .map(|height| {
                assert_eq!(vectors::u64_at(&format!("/cuts/table/{height}/height")), height);
                vectors::b256_at(&format!("/cuts/table/{height}/leaf"))
            })
            .collect()
    }

    #[test]
    fn statement_hashes_match_the_pinned_vectors() {
        for index in 0..vectors::len_at("/land_statements") {
            let (snapshot, input, reference, blobs) = vector(index);
            assert_eq!(
                hash(&snapshot, &input, reference, &blobs, &leaves(index)),
                vectors::b256_at(&format!("/land_statements/{index}/hash")),
                "statement {index}"
            );
        }
    }

    #[test]
    fn cut_leaves_match_all_independent_three_word_vectors() {
        for index in 0..vectors::len_at("/cuts/table") {
            let path = |key: &str| format!("/cuts/table/{index}/{key}");
            assert_eq!(
                cut_leaf(
                    vectors::u64_at(&path("height")),
                    vectors::b256_at(&path("block_hash")),
                    vectors::b256_at(&path("comet_hash")),
                ),
                vectors::b256_at(&path("leaf"))
            );
        }
    }

    #[test]
    fn cut_hashes_match_independent_empty_long_and_nonzero_start_vectors() {
        for index in 0..vectors::len_at("/cuts/cut_hashes") {
            let path = |field: &str| format!("/cuts/cut_hashes/{index}/{field}");
            let leaves = vectors::b256s_at(&path("leaves"));
            assert_eq!(
                packed_hash(&leaves),
                vectors::b256_at(&path("cut_hash")),
                "{}",
                vectors::str_at(&path("name")),
            );
        }
    }

    #[tokio::test]
    async fn land_calldata_matches_the_pinned_vector() {
        assert_eq!(vectors::str_at("/land_abi/statement"), "nonzero");
        let mut batch = batch().await;
        batch.input = vector(1).1;
        batch.leaves = vectors::b256s_at("/land_abi/leaves");
        assert_eq!(
            crate::tx::land_calldata(&batch, &vectors::bytes_at("/land_abi/proof")),
            vectors::bytes_at("/land_abi/calldata")
        );
    }
}
