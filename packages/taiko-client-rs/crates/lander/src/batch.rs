//! Selects decided blocks above the checkpoint and builds their landing.

use std::sync::Arc;

use alloy_consensus::{Header, Sealable, Sealed};
use alloy_primitives::{B256, U256};
use alloy_rlp::Encodable;

use crate::{
    blob::{self, MAX_LANDING_BLOBS, PAYLOAD_BYTES_PER_BLOB},
    codec,
    comet::CometSource,
    contracts::IEtnaInbox::LandInput,
    error::{LanderError, Result},
    l1::LandingSource,
    metrics::LanderMetrics,
    statement,
    types::{LandingSnapshot, PreparedBatch},
};

/// Byte budgets of one selection.
#[derive(Clone, Copy, Debug)]
struct Budgets {
    /// Compressed payload bytes one landing carries.
    payload: usize,
    /// Uncompressed RLP list bytes one payload holds.
    list: usize,
    /// List bytes one selection may deflate in trials; the first block is always tried.
    deflate: usize,
}

impl Default for Budgets {
    /// The protocol's payload bounds and 32 MiB of trials.
    fn default() -> Self {
        Self {
            payload: MAX_LANDING_BLOBS * PAYLOAD_BYTES_PER_BLOB,
            list: codec::MAX_DECOMPRESSED_BYTES,
            deflate: 32 * 1024 * 1024,
        }
    }
}

/// Consecutive decided blocks above a checkpoint and their payload.
#[derive(Debug)]
struct Selection {
    /// Each block's EL header and Comet hash; never empty.
    blocks: Vec<(Sealed<Header>, B256)>,
    /// The blocks' V6 payload.
    payload: Vec<u8>,
}

/// Builds landings from the operator's own CometBFT and L1 nodes.
///
/// Those nodes are trusted: the proof and the Inbox verify every batch, so a block is checked only
/// for extending the checkpoint.
pub struct BatchBuilder {
    /// Decided blocks.
    comet: Arc<dyn CometSource>,
    /// L1 reference blocks.
    l1: Arc<dyn LandingSource>,
    /// The most blocks one batch holds, below the Inbox's own `maxBatchBlocks`.
    max_blocks: usize,
    /// The exact end of every batch ([`BatchBuilder::with_land_to`]).
    land_to: Option<u64>,
    /// Payload bounds, which tests lower to reach them with small blocks.
    budgets: Budgets,
}

impl BatchBuilder {
    /// A builder of batches of at most `max_blocks` blocks.
    pub fn new(comet: Arc<dyn CometSource>, l1: Arc<dyn LandingSource>, max_blocks: usize) -> Self {
        Self { comet, l1, max_blocks, land_to: None, budgets: Budgets::default() }
    }

    /// Ends every batch exactly at `height` (`lander --land-to`); `None` keeps normal selection.
    pub fn with_land_to(mut self, height: Option<u64>) -> Self {
        self.land_to = height;
        self
    }

    /// The height every batch ends at exactly, if any.
    pub fn land_to(&self) -> Option<u64> {
        self.land_to
    }

    /// The decided height of the snapshot's generation.
    pub async fn tip(&self, snapshot: &LandingSnapshot) -> Result<u64> {
        let status = self.comet.status().await?;
        LanderMetrics::progress(snapshot.checkpoint_height, status.height);
        let expected = abci::domain::chain_id(&abci::domain::DeploymentDomain {
            l1_chain_id: snapshot.l1_chain_id,
            l2_chain_id: U256::from(snapshot.l2_chain_id),
            inbox: snapshot.inbox,
            generation: snapshot.generation,
        })
        .map_err(|e| LanderError::Configuration(e.to_string()))?;
        if status.chain_id != expected {
            return Err(LanderError::Safety(format!(
                "Comet serves chain {}, but the Inbox is at generation {} of {expected}",
                status.chain_id, snapshot.generation
            )));
        }
        Ok(status.height)
    }

    /// Builds the largest batch of at most `max_blocks` blocks from the checkpoint towards `tip`,
    /// or the one ending exactly at [`Self::land_to`]. `None` while no such block is decided.
    pub async fn prepare(
        &self,
        snapshot: LandingSnapshot,
        tip: u64,
        max_blocks: usize,
    ) -> Result<Option<PreparedBatch>> {
        let Some(end) = self.range_end(&snapshot, tip, max_blocks)? else {
            return Ok(None);
        };
        let selection = self.select(&snapshot, end).await?;
        self.build(snapshot, selection).await.map(Some)
    }

    /// The last height a batch may reach, or `None` when it would be empty or `--land-to` is not
    /// decided yet.
    fn range_end(
        &self,
        snapshot: &LandingSnapshot,
        tip: u64,
        max_blocks: usize,
    ) -> Result<Option<u64>> {
        let checkpoint = snapshot.checkpoint_height;
        let cap = (self.max_blocks.min(max_blocks) as u64).min(snapshot.max_batch_blocks);
        let Some(end) = self.land_to else {
            let end = tip.min(checkpoint.saturating_add(cap));
            return Ok((end > checkpoint).then_some(end));
        };
        if checkpoint >= end {
            return Err(LanderError::Configuration(format!(
                "the latest checkpoint {checkpoint} is already at or above --land-to {end}, so \
                 no landing can end there"
            )));
        }
        if end - checkpoint > cap {
            return Err(LanderError::Configuration(format!(
                "--land-to {end} is {} blocks above the latest checkpoint {checkpoint}, beyond \
                 the {cap}-block batch cap, the lower of --max-blocks and the Inbox \
                 maxBatchBlocks",
                end - checkpoint
            )));
        }
        Ok((tip >= end).then_some(end))
    }

    /// Selects whole blocks from the checkpoint up to `end` while they fit one landing.
    ///
    /// A first block that does not fit is a capacity error, and so is any other before an exact
    /// end. A list whose worst-case compressed size fits is not deflated until the end.
    async fn select(&self, snapshot: &LandingSnapshot, end: u64) -> Result<Selection> {
        let mut blocks: Vec<(Sealed<Header>, B256)> = Vec::new();
        let mut items = Vec::new();
        let mut payload = None;
        let mut deflated = 0;
        for height in snapshot.checkpoint_height + 1..=end {
            let block = self.comet.block(height).await?;
            let parent = blocks.last().map_or(snapshot.checkpoint_hash, |(last, _)| last.hash());
            let header = &block.execution.header;
            if header.number != height || header.parent_hash != parent {
                return Err(LanderError::Safety(format!(
                    "decided block {height} (EL height {}, parent {}) does not extend {parent}",
                    header.number, header.parent_hash
                )));
            }
            let accepted = items.len();
            block.execution.encode(&mut items);
            let list_len = codec::list_len(items.len());
            let within_bound = codec::payload_bound(list_len) <= self.budgets.payload;
            let refusal = if list_len > self.budgets.list {
                Some(format!("the list needs {list_len} bytes, above {}", self.budgets.list))
            } else if within_bound {
                None
            } else if !blocks.is_empty() && deflated + list_len > self.budgets.deflate {
                Some("the selection's deflate budget is spent".into())
            } else {
                deflated += list_len;
                let encoded;
                (items, encoded) = compress(items).await?;
                let needed = encoded.len();
                if needed <= self.budgets.payload {
                    payload = Some(encoded);
                    None
                } else {
                    Some(format!(
                        "the payload needs {needed} bytes, above {}",
                        self.budgets.payload
                    ))
                }
            };
            if let Some(reason) = refusal {
                if blocks.is_empty() || self.land_to.is_some() {
                    return Err(LanderError::Capacity(format!(
                        "blocks {}..={height} do not fit one landing: {reason}",
                        snapshot.checkpoint_height + 1
                    )));
                }
                items.truncate(accepted);
                break;
            }
            blocks.push((block.execution.header.seal_slow(), block.comet_hash));
        }
        let payload = match payload {
            Some(payload) => payload,
            None => compress(items).await?.1,
        };
        Ok(Selection { blocks, payload })
    }

    /// Binds the selection to a finalized L1 reference and its blobs.
    async fn build(
        &self,
        snapshot: LandingSnapshot,
        Selection { blocks, payload }: Selection,
    ) -> Result<PreparedBatch> {
        let ((last, last_comet_hash), inner) = blocks.split_last().expect("a nonempty selection");
        // Anchors never regress, so the last block's is the newest.
        let anchor = abci::rules::decode_extra_data_prefix(&last.extra_data)
            .map_err(|e| LanderError::Safety(format!("decided block {}: {e}", last.number)))?
            .anchor;
        let reference =
            self.l1.finalized_number().await?.min(snapshot.l1_block_number.saturating_sub(1));
        if reference < anchor {
            return Err(LanderError::Temporary(format!(
                "finalized L1 reference {reference} has not reached the batch's anchor {anchor}"
            )));
        }
        let reference_hash = self.l1.canonical_hash(reference).await?;
        self.l1.validate_reference(&snapshot, reference, reference_hash).await?;
        let input = LandInput {
            parentHeight: U256::from(snapshot.checkpoint_height),
            lastHeight: U256::from(last.number),
            lastBlockHash: last.hash(),
            lastCometHash: *last_comet_hash,
            lastStateRoot: last.state_root,
            l1ReferenceBlockNumber: U256::from(reference),
        };
        let leaves: Vec<_> = inner
            .iter()
            .map(|(header, comet_hash)| {
                statement::cut_leaf(header.number, header.hash(), *comet_hash)
            })
            .collect();
        let blobs = blob::build(&payload)?;
        let statement_hash =
            statement::hash(&snapshot, &input, reference_hash, &blobs.versioned_hashes, &leaves);
        Ok(PreparedBatch { snapshot, reference_hash, input, leaves, blobs, statement_hash })
    }
}

/// Compresses `items` on the blocking pool and returns them with their V6 payload.
async fn compress(items: Vec<u8>) -> Result<(Vec<u8>, Vec<u8>)> {
    tokio::task::spawn_blocking(move || {
        let payload = codec::compress(&items);
        (items, payload)
    })
    .await
    .map_err(|e| LanderError::Temporary(format!("payload compression did not finish: {e}")))
}

/// Refuses a `min_blocks` threshold above the batch cap, the lower of `max_blocks` and the
/// Inbox's `max_batch_blocks`: no batch could reach it.
pub fn check_min_blocks(min_blocks: usize, max_blocks: usize, max_batch_blocks: u64) -> Result<()> {
    let cap = (max_blocks as u64).min(max_batch_blocks);
    if min_blocks as u64 > cap {
        return Err(LanderError::Configuration(format!(
            "minimum batch blocks {min_blocks} exceed the {cap}-block batch cap, the lower of \
             the configured maximum and the Inbox maxBatchBlocks: no batch reaches it, so every \
             landing would wait the full batch wait"
        )));
    }
    Ok(())
}

#[cfg(test)]
mod prefix_proptests;

#[cfg(test)]
mod tests {
    use alloy::sol_types::SolValue;
    use alloy_primitives::keccak256;

    use super::*;
    use crate::test_utils::{
        chain::Chain,
        payload::{payload_in, published},
    };

    fn builder(chain: &Arc<Chain>, max_blocks: usize) -> BatchBuilder {
        BatchBuilder::new(chain.clone(), chain.clone(), max_blocks)
    }

    /// A batch from the current checkpoint towards the current tip.
    async fn prepare(chain: &Arc<Chain>, builder: &BatchBuilder) -> Result<Option<PreparedBatch>> {
        let tip = chain.state().tip;
        builder.prepare(chain.inbox(), tip, usize::MAX).await
    }

    /// The statement and native bytes of SPEC section 6, computed here from the decided blocks,
    /// for a first batch from a nonzero start S and for one from a recovery's start.
    #[tokio::test]
    async fn binds_every_block_from_a_switch_start_and_a_recovery_start() {
        for (chain, generation) in [(Chain::new(7, 12), 0u64), (Chain::recovered(7, 12, 2), 2)] {
            let chain = Arc::new(chain);
            let snapshot = chain.inbox();
            assert_eq!(snapshot.checkpoint_comet_hash.is_zero(), generation == 0);
            let batch = prepare(&chain, &builder(&chain, 12)).await.unwrap().unwrap();
            let decided: Vec<_> = (8..=12).map(|h| chain.state().blocks[&h].clone()).collect();

            // 0x06 || zlib(rlp([ExecutionBlock, ...])), split over blobs.
            let executions: Vec<_> = decided.iter().map(|b| b.execution.clone()).collect();
            let payload = payload_in(&batch.blobs.sidecar.blobs);
            let mut zlib = flate2::write::ZlibEncoder::new(vec![6], flate2::Compression::default());
            std::io::Write::write_all(&mut zlib, &alloy_rlp::encode(&executions)).unwrap();
            assert_eq!(payload, zlib.finish().unwrap());
            assert_eq!(published(&payload), executions);
            assert_eq!(batch.blobs.payload_bytes, payload.len());
            batch
                .blobs
                .sidecar
                .validate(
                    &batch.blobs.versioned_hashes,
                    alloy_eips::eip4844::env_settings::EnvKzgSettings::Default.get(),
                )
                .unwrap();

            // The leaves of the heights strictly inside (7, 12).
            let hash = |i: usize| decided[i].execution.header.hash_slow();
            let leaves: Vec<_> = (0..4)
                .map(|i| keccak256((i as u64 + 8, hash(i), decided[i].comet_hash).abi_encode()))
                .collect();
            assert_eq!(batch.leaves, leaves);

            // The finalized block 15 is below the snapshot and past the last anchor.
            let reference_hash = chain.state().l1_hash(15);
            assert_eq!(batch.reference_hash, reference_hash);
            let state_root = decided[4].execution.header.state_root;
            let statement = (
                (
                    B256::right_padding_from(b"TAIKO_ETNA_LAND_V1"),
                    snapshot.l1_chain_id,
                    snapshot.inbox,
                    generation,
                    7u64,
                    snapshot.checkpoint_hash,
                    snapshot.checkpoint_comet_hash,
                    snapshot.config_hash,
                ),
                (
                    12u64,
                    hash(4),
                    decided[4].comet_hash,
                    state_root,
                    reference_hash,
                    keccak256(batch.blobs.versioned_hashes.concat()),
                    keccak256(leaves.concat()),
                ),
            )
                .abi_encode();
            assert_eq!(statement.len(), 15 * 32);
            assert_eq!(batch.statement_hash, keccak256(statement));
            assert_eq!(
                batch.input,
                LandInput {
                    parentHeight: U256::from(7),
                    lastHeight: U256::from(12),
                    lastBlockHash: hash(4),
                    lastCometHash: decided[4].comet_hash,
                    lastStateRoot: state_root,
                    l1ReferenceBlockNumber: U256::from(15),
                }
            );
            assert_eq!(batch.snapshot, snapshot);
        }
    }

    #[tokio::test]
    async fn a_single_block_has_no_leaves() {
        let chain = Arc::new(Chain::new(0, 1));
        let batch = prepare(&chain, &builder(&chain, 12)).await.unwrap().unwrap();
        assert_eq!((batch.last_height(), batch.block_count()), (1, 1));
        assert!(batch.leaves.is_empty());
    }

    #[tokio::test]
    async fn the_lowest_cap_ends_the_batch() {
        let chain = Arc::new(Chain::new(0, 18));
        for (configured, deployed, requested, expected) in [
            (18, 120, usize::MAX, 18),
            (100, 120, usize::MAX, 18),
            (12, 120, usize::MAX, 12),
            (18, 7, usize::MAX, 7),
            (18, 120, 5, 5),
            (1, 1, 1, 1),
        ] {
            chain.state().snapshot.max_batch_blocks = deployed;
            let batch = builder(&chain, configured)
                .prepare(chain.inbox(), 18, requested)
                .await
                .unwrap()
                .unwrap();
            assert_eq!(batch.last_height(), expected, "{configured} {deployed} {requested}");
        }
    }

    #[tokio::test]
    async fn nothing_is_due_at_or_behind_the_checkpoint() {
        let chain = Arc::new(Chain::new(3, 9));
        chain.state().land(6);
        for tip in [2, 6] {
            chain.state().tip = tip;
            assert!(prepare(&chain, &builder(&chain, 12)).await.unwrap().is_none(), "{tip}");
        }
    }

    #[test]
    fn a_min_blocks_above_the_batch_cap_is_refused() {
        for (min_blocks, max_blocks, max_batch_blocks) in
            [(12, 12, u64::MAX), (1, 1, 1), (13, 100, 13), (100, 100, 120)]
        {
            check_min_blocks(min_blocks, max_blocks, max_batch_blocks).unwrap();
        }
        for (min_blocks, max_blocks, max_batch_blocks, cap) in
            [(2, 2, 1, 1), (14, 100, 13, 13), (13, 12, 120, 12), (101, 120, 100, 100)]
        {
            let error = check_min_blocks(min_blocks, max_blocks, max_batch_blocks).unwrap_err();
            let reason = format!("{min_blocks} exceed the {cap}-block batch cap");
            assert!(
                matches!(&error, LanderError::Configuration(m) if m.contains(&reason)),
                "{error}"
            );
        }
    }

    /// `--land-to` ends the batch exactly at its height, or the batch is refused.
    #[tokio::test]
    async fn land_to_ends_the_batch_exactly_at_its_height_or_refuses() {
        let chain = Arc::new(Chain::new(0, 30));
        chain.state().land(18);
        for end in [19, 23, 30] {
            let exact = builder(&chain, 12).with_land_to(Some(end));
            assert_eq!(exact.land_to(), Some(end));
            let batch = prepare(&chain, &exact).await.unwrap().unwrap();
            assert_eq!(batch.input.parentHeight, U256::from(18));
            assert_eq!((batch.last_height(), batch.block_count() as u64), (end, end - 18));
        }
        let undecided = builder(&chain, 13).with_land_to(Some(31));
        assert!(prepare(&chain, &undecided).await.unwrap().is_none());
        for (end, max_blocks, max_batch_blocks, reason) in [
            (18, 12, 120, "already at or above --land-to 18"),
            (17, 12, 120, "already at or above --land-to 17"),
            (31, 12, 120, "13 blocks above the latest checkpoint 18, beyond the 12"),
            (26, 18, 7, "8 blocks above the latest checkpoint 18, beyond the 7"),
        ] {
            chain.state().snapshot.max_batch_blocks = max_batch_blocks;
            let error = prepare(&chain, &builder(&chain, max_blocks).with_land_to(Some(end)))
                .await
                .unwrap_err();
            assert!(
                matches!(&error, LanderError::Configuration(r) if r.contains(reason)),
                "--land-to {end}: {error}"
            );
        }
    }

    /// Whole blocks fill the payload budget; a first block or an exact range above it is refused.
    #[tokio::test]
    async fn selection_stops_at_the_payload_and_list_budgets() {
        let chain = Arc::new(Chain::new(0, 6));
        let first = alloy_rlp::encode(&chain.state().blocks[&1].execution);
        let (payload, list) = (codec::compress(&first).len(), codec::list_len(first.len()));
        let unbounded = Budgets::default();
        for (fits, tight) in [
            (Budgets { payload, ..unbounded }, Budgets { payload: payload - 1, ..unbounded }),
            (Budgets { list, ..unbounded }, Budgets { list: list - 1, ..unbounded }),
        ] {
            let mut builder = builder(&chain, 6);
            builder.budgets = fits;
            let batch = prepare(&chain, &builder).await.unwrap().unwrap();
            assert_eq!(batch.last_height(), 1);
            let builder = builder.with_land_to(Some(3));
            let error = prepare(&chain, &builder).await.unwrap_err();
            assert!(
                matches!(&error, LanderError::Capacity(r) if r.contains("blocks 1..=2 do not fit")),
                "{error}"
            );
            let mut builder = builder.with_land_to(None);
            builder.budgets = tight;
            let error = prepare(&chain, &builder).await.unwrap_err();
            assert!(
                matches!(&error, LanderError::Capacity(r) if r.contains("blocks 1..=1 do not fit")),
                "{error}"
            );
        }
    }

    #[tokio::test]
    async fn a_pruned_block_is_retried_by_its_height() {
        let chain = Arc::new(Chain::new(18, 30));
        chain.state().blocks.remove(&22);
        let error = prepare(&chain, &builder(&chain, 6)).await.unwrap_err();
        assert!(matches!(&error, LanderError::Unavailable(m) if m.contains("22")), "{error}");
    }

    /// Blocks of another history than the checkpoint's never become a batch.
    #[tokio::test]
    async fn blocks_that_do_not_extend_the_checkpoint_stop_the_lander() {
        let chain = Arc::new(Chain::new(0, 6));
        chain.state().blocks.get_mut(&3).unwrap().execution.header.gas_used += 1;
        let error = prepare(&chain, &builder(&chain, 6)).await.unwrap_err();
        assert!(matches!(&error, LanderError::Safety(m) if m.contains("block 4 ")), "{error}");
        let mut snapshot = chain.inbox();
        snapshot.checkpoint_hash = B256::repeat_byte(1);
        let error = builder(&chain, 6).prepare(snapshot, 6, usize::MAX).await.unwrap_err();
        assert!(matches!(&error, LanderError::Safety(m) if m.contains("block 1 ")), "{error}");
        chain.state().blocks.get_mut(&1).unwrap().execution.header.number = 2;
        let error = prepare(&chain, &builder(&chain, 6)).await.unwrap_err();
        assert!(matches!(&error, LanderError::Safety(m) if m.contains("block 1 ")), "{error}");
    }

    #[tokio::test]
    async fn another_generations_comet_stops_the_lander() {
        let chain = Arc::new(Chain::recovered(6, 12, 1));
        assert_eq!(builder(&chain, 6).tip(&chain.inbox()).await.unwrap(), 12);
        chain.state().snapshot.generation = 2;
        let error = builder(&chain, 6).tip(&chain.inbox()).await.unwrap_err();
        assert!(matches!(error, LanderError::Safety(_)), "{error}");
    }

    /// The reference is the newest finalized block below the snapshot, once it reached the last
    /// block's anchor.
    #[tokio::test]
    async fn the_reference_is_finalized_and_covers_the_last_anchor() {
        let chain = Arc::new(Chain::new(0, 12));
        let builder = builder(&chain, 12);
        for (finalized, reference) in [(12, 12), (19, 19), (25, 19)] {
            chain.state().finalized = finalized;
            let batch = prepare(&chain, &builder).await.unwrap().unwrap();
            assert_eq!(batch.input.l1ReferenceBlockNumber, U256::from(reference), "{finalized}");
        }
        chain.state().finalized = 11;
        let error = prepare(&chain, &builder).await.unwrap_err();
        assert!(matches!(&error, LanderError::Temporary(m) if m.contains("anchor 12")), "{error}");
        chain.state().finalized = 15;
        chain.state().reference_current = false;
        assert!(matches!(prepare(&chain, &builder).await, Err(LanderError::Stale(_))));
    }
}
