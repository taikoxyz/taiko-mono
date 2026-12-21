//! Own-L1 authentication for the EL bootstrap before stock state sync (`abci-import`): a retained
//! landed checkpoint s, the state-sync trust root above it and the EL header context at s.

use abci::{
    AnchorState, AnchorWitness, ChainParams, GenesisDoc, L1Source,
    l1::{
        OwnFinality,
        layout::{inbox, word_u48},
        mpt::verify_account_witness,
        own_finality, verify_anchor_witness,
    },
};
use alloy_consensus::Header;
use alloy_primitives::{B256, Bytes};
use serde::Serialize;

/// How far the trust root must stand above s: stock CometBFT's evidence `MaxAgeNumBlocks` plus one,
/// so no pending evidence can name a height at or below s.
pub const TRUST_ROOT_DEPTH: u64 = abci::genesis::EVIDENCE_MAX_AGE_NUM_BLOCKS + 1;

/// Oldest canonical EL header needed for the next block's BLOCKHASH context and the
/// unsettled-depth (U) ancestry fence.
pub fn header_floor(start: u64, height: u64, unsettled_limit: u64) -> u64 {
    height
        .saturating_sub(255)
        .min(start.max(height.saturating_sub(unsettled_limit.saturating_sub(1))))
}

/// The `etna-el-import install --manifest` schema [`write_el_manifest`] writes: JSON Lines.
pub const EL_MANIFEST_SCHEMA: u32 = 2;

/// The first line of the EL helper's header manifest; one header per line follows it.
#[derive(Serialize)]
struct ElManifestHead {
    /// [`EL_MANIFEST_SCHEMA`].
    schema: u32,
    /// Runtime EL chain id.
    chain_id: u64,
    /// The inherited checkpoint q.
    finalized_height: u64,
    /// The authenticated hash at q.
    finalized_hash: B256,
}

/// Write the EL helper's header manifest (`etna-el-import install --manifest`) to `out`: an
/// [`ElManifestHead`] line, then one line per ascending header ending at s.
pub fn write_el_manifest(
    out: impl std::io::Write,
    chain_id: u64,
    finalized_height: u64,
    finalized_hash: B256,
    headers: &[Header],
) -> std::io::Result<()> {
    use std::io::Write;
    let mut out = std::io::BufWriter::new(out);
    let head =
        ElManifestHead { schema: EL_MANIFEST_SCHEMA, chain_id, finalized_height, finalized_hash };
    serde_json::to_writer(&mut out, &head)?;
    out.write_all(b"\n")?;
    for header in headers {
        serde_json::to_writer(&mut out, header)?;
        out.write_all(b"\n")?;
    }
    out.flush()
}

/// Import failures keep source faults distinct from authenticated contradictions.
#[derive(Clone, Debug, thiserror::Error, PartialEq, Eq)]
pub enum ImportError {
    /// Invalid input or source bytes; reject them without granting authority.
    #[error("invalid checkpoint candidate: {0}")]
    Candidate(String),
    /// Missing data or finality; retry without advancing installation.
    #[error("checkpoint material unavailable: {0}")]
    Unavailable(String),
    /// Contradictory authenticated facts; halt and alert, never retry with another source.
    #[error("authenticated checkpoint contradiction: {0}")]
    Safety(String),
}

/// A slot-257 landing proven under the current own-finalized root.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Landing {
    /// Global landed EL/Comet height.
    pub height: u64,
    /// Previous landed checkpoint in the selected settled history.
    pub parent_height: u64,
    /// Generation that landed this checkpoint.
    pub generation: u64,
    /// Landed execution block hash.
    pub el_hash: B256,
    /// Landed consensus header hash.
    pub comet_hash: B256,
}

/// A retained landing s above the generation's start, and the latest landing L as the stock
/// state-sync trust root.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Checkpoint {
    /// The landing at s.
    pub landing: Landing,
    /// The generation's start o.
    pub start: u64,
    /// L, at least [`TRUST_ROOT_DEPTH`] above s.
    pub trust_height: u64,
    /// The Comet header hash landed at L.
    pub trust_hash: B256,
}

/// Authenticate the original `genesis`, the retained landing at `height` and the latest landing on
/// own finalized L1. Until a landing stands [`TRUST_ROOT_DEPTH`] above s the result is
/// unavailable.
pub async fn authenticate_checkpoint<L: L1Source + ?Sized>(
    genesis: &GenesisDoc,
    height: u64,
    params: &ChainParams,
    l1: &L,
) -> Result<Checkpoint, ImportError> {
    params.validate().map_err(candidate)?;
    let fixed = abci::genesis::verify_original_genesis(genesis, params).map_err(candidate)?;
    for header in &fixed.l1_headers {
        canonical(l1, header).await?;
    }
    let start = fixed.start_height();
    if height <= start || height > abci::UINT48_MAX {
        return Err(candidate("state sync needs a landed checkpoint above the generation's start"));
    }
    // authenticate_snapshot takes the untagged witness RLP.
    let recovery = fixed.recovery.as_ref().map(|_| genesis.app_state.witness.slice(1..));
    let (landing, snapshot) = own_landing(l1, params, height, &fixed, recovery).await?;
    if snapshot.checkpoint_height < height + TRUST_ROOT_DEPTH {
        return Err(unavailable(format!(
            "the latest landing {} is not yet {TRUST_ROOT_DEPTH} above {height}",
            snapshot.checkpoint_height
        )));
    }
    Ok(Checkpoint {
        landing,
        start,
        trust_height: snapshot.checkpoint_height,
        trust_hash: snapshot.checkpoint_comet_hash,
    })
}

/// The EL helper's header context at s: the checkpoint q that s's anchor proves, and the canonical
/// headers from min([`header_floor`], q) through s.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ElContext {
    /// q.
    pub finalized_height: u64,
    /// The EL hash at q.
    pub finalized_hash: B256,
    /// Ascending, ending at s.
    pub headers: Vec<Header>,
}

/// Read s's EL headers from the untrusted `header` source, authenticate them by hash links down
/// from the landed EL hash, and take q from s's anchor on own L1.
///
/// A header off the landed chain is a bad candidate; landed facts that contradict s's own-L1
/// anchor are `Safety`.
pub async fn el_context<L: L1Source + ?Sized>(
    checkpoint: &Checkpoint,
    params: &ChainParams,
    l1: &L,
    mut header: impl AsyncFnMut(u64) -> Result<Header, ImportError>,
) -> Result<ElContext, ImportError> {
    let s = checkpoint.landing.height;
    let terminal = header(s).await?;
    if terminal.number != s || terminal.hash_slow() != checkpoint.landing.el_hash {
        return Err(candidate(format!("the EL source's header {s} is not the landed one")));
    }
    let prefix = abci::rules::decode_extra_data_prefix(&terminal.extra_data).map_err(safety)?;
    let anchor = own_anchor(l1, params, prefix.anchor).await?;
    if prefix.generation != checkpoint.landing.generation ||
        anchor.inbox.recovery_generation != prefix.generation ||
        terminal.parent_beacon_block_root != Some(anchor.state_root)
    {
        return Err(safety("the landed EL header contradicts its own-L1 anchor"));
    }
    let (q, q_hash) = (anchor.inbox.last_checkpoint_height, anchor.inbox.last_checkpoint_hash);
    let floor = header_floor(checkpoint.start, s, params.unsettled_limit).min(q);
    let mut headers = vec![terminal];
    for number in (floor..s).rev() {
        let parent = header(number).await?;
        let child = headers.last().expect("s is first");
        if parent.number != number || parent.hash_slow() != child.parent_hash {
            return Err(candidate(format!(
                "the EL source's header {number} is not on the landed chain"
            )));
        }
        headers.push(parent);
    }
    headers.reverse();
    if !headers.iter().any(|h| h.number == q && h.hash_slow() == q_hash) {
        return Err(safety("inherited anchor checkpoint contradicts authenticated EL ancestry"));
    }
    Ok(ElContext { finalized_height: q, finalized_hash: q_hash, headers })
}

/// The anchor at L1 block `number`, proven under its own-L1 header.
async fn own_anchor<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    number: u64,
) -> Result<AnchorState, ImportError> {
    let l1_header = abci::l1::source::header_at(l1, number).await.map_err(own_error)?;
    own_canonical(l1, &l1_header).await?;
    let inbox = l1
        .account_witness(params.inbox, &inbox::anchor_slots(), number)
        .await
        .map_err(own_error)?;
    verify_anchor_witness(&AnchorWitness { l1_header, inbox }, params.inbox).map_err(safety)
}

/// Read the selected landing under the own-finalized state root, never a publisher root, and
/// return it with the snapshot that authenticated it.
async fn own_landing<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    selected: u64,
    fixed: &abci::genesis::VerifiedGenesis,
    recovery_witness: Option<Bytes>,
) -> Result<(Landing, crate::types::LandingSnapshot), ImportError> {
    let finalized = l1.finalized_number().await.map_err(own_error)?;
    let header = abci::l1::source::header_at(l1, finalized).await.map_err(own_error)?;
    own_canonical(l1, &header).await?;
    let slots = crate::l1::snapshot_slots();
    let proof = l1.account_witness(params.inbox, &slots, finalized).await.map_err(own_error)?;
    if proof.address != params.inbox {
        return Err(safety("own L1 snapshot proof names wrong contract"));
    }
    let storage = verify_account_witness(header.state_root(), &proof, &slots).map_err(safety)?;
    let height = word_u48(
        storage.get(inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT)).expect("verified slot"),
        0,
    );
    let etna_start =
        word_u48(storage.get(inbox::generation_slots(0)[0]).expect("verified slot"), 0);
    let proof = l1
        .account_witness(
            params.inbox,
            &crate::l1::snapshot_landing_slots(etna_start, height),
            finalized,
        )
        .await
        .map_err(own_error)?;
    let mut snapshot = crate::l1::decode_snapshot(
        header.clone(),
        proof,
        params.l1_chain_id,
        params.l2_chain_id,
        params,
    )
    .map_err(safety)?;
    if snapshot.generation != fixed.recovery.as_ref().map_or(0, |r| r.generation) ||
        snapshot.genesis != fixed.genesis
    {
        return Err(candidate("original genesis is not the current finalized generation"));
    }
    snapshot.recovery = fixed.recovery.clone();
    snapshot.recovery_witness = recovery_witness;
    crate::l1::authenticate_snapshot(&snapshot, params).map_err(safety)?;
    let landing = read_landing(l1, params.inbox, &header, selected).await?;
    let start = fixed.start_height();
    validate_selected_landing(&landing, snapshot.generation, start, snapshot.checkpoint_height)?;
    if selected < snapshot.checkpoint_height {
        verify_settled_suffix(l1, &snapshot, &landing, start).await?;
    }
    own_canonical(l1, &header).await?;
    Ok((landing, snapshot))
}

/// Authenticate one slot-257 record's three words against the pinned finalized root.
async fn read_landing<L: L1Source + ?Sized>(
    l1: &L,
    inbox_address: alloy_primitives::Address,
    header: &abci::RawL1Header,
    selected: u64,
) -> Result<Landing, ImportError> {
    let slots = inbox::landing_record_slots(selected);
    let proof =
        l1.account_witness(inbox_address, &slots, header.number()).await.map_err(own_error)?;
    if proof.address != inbox_address {
        return Err(safety("own L1 selected landing proof names wrong contract"));
    }
    let storage = verify_account_witness(header.state_root(), &proof, &slots).map_err(safety)?;
    let words = slots.map(|slot| storage.get(slot).expect("verified slot"));
    let record = inbox::LandingRecord::decode(words)
        .ok_or_else(|| safety("retained landing sets reserved bits"))?;
    Ok(Landing {
        height: selected,
        parent_height: record.parent_height,
        generation: record.generation,
        el_hash: record.el_hash,
        comet_hash: record.comet_hash,
    })
}

/// Walk the settled parent links from the current frontier down to the selected height.
///
/// A same-generation rollback can strand old slot-257 records, so only this chain counts.
async fn verify_settled_suffix<L: L1Source + ?Sized>(
    l1: &L,
    snapshot: &crate::LandingSnapshot,
    selected: &Landing,
    start: u64,
) -> Result<(), ImportError> {
    let mut child = snapshot.checkpoint_height;
    let mut parent = snapshot.checkpoint_parent();
    loop {
        if parent >= child || parent < start {
            return Err(safety("own finalized landing has an invalid parent-height link"));
        }
        match parent.cmp(&selected.height) {
            std::cmp::Ordering::Equal => return Ok(()),
            std::cmp::Ordering::Less => {
                return Err(candidate("checkpoint is not on the selected settled history"));
            }
            std::cmp::Ordering::Greater => {}
        }
        tokio::task::yield_now().await;
        let record = read_landing(l1, snapshot.inbox, &snapshot.l1_header, parent).await?;
        validate_selected_landing(&record, snapshot.generation, start, snapshot.checkpoint_height)
            .map_err(|_| {
                safety(
                    "own finalized landing chain points to a missing or inconsistent predecessor",
                )
            })?;
        child = parent;
        parent = record.parent_height;
    }
}

/// Reject a selected height that cannot belong to this generation's retained settled history.
/// A landing may end at any height above its parent.
fn validate_selected_landing(
    record: &Landing,
    generation: u64,
    start: u64,
    latest: u64,
) -> Result<(), ImportError> {
    // An empty record above the frontier may still be a landing awaiting finality.
    if record.height > latest &&
        record.height <= abci::UINT48_MAX &&
        record.parent_height == 0 &&
        record.generation == 0 &&
        record.el_hash.is_zero() &&
        record.comet_hash.is_zero()
    {
        return Err(unavailable("selected landing has not reached the own finalized frontier"));
    }
    if record.height <= start ||
        record.height > latest ||
        record.el_hash.is_zero() ||
        record.generation != generation ||
        record.parent_height >= record.height ||
        record.parent_height < start ||
        record.comet_hash.is_zero()
    {
        return Err(candidate("selected height has no retained current-generation landing"));
    }
    Ok(())
}

/// Check a genesis L1 header is canonical on the own finalized L1.
async fn canonical<L: L1Source + ?Sized>(
    l1: &L,
    header: &abci::RawL1Header,
) -> Result<(), ImportError> {
    match own_finality(l1, header.number(), header.hash()).await.map_err(own_error)? {
        OwnFinality::Canonical => Ok(()),
        OwnFinality::NotFinal { .. } => Err(unavailable("required L1 header is not finalized")),
        OwnFinality::OffChain { .. } => Err(candidate("genesis L1 header is not canonical")),
    }
}

/// Check an own-L1 header is canonical; a contradiction from the own source is `Safety`.
async fn own_canonical<L: L1Source + ?Sized>(
    l1: &L,
    header: &abci::RawL1Header,
) -> Result<(), ImportError> {
    match own_finality(l1, header.number(), header.hash()).await.map_err(own_error)? {
        OwnFinality::Canonical => Ok(()),
        OwnFinality::NotFinal { .. } => Err(unavailable("own L1 header is not finalized")),
        OwnFinality::OffChain { .. } => {
            Err(safety("own L1 finalized header contradicts its canonical hash"))
        }
    }
}

/// Input error without authenticated contradictory facts.
fn candidate(error: impl std::fmt::Display) -> ImportError {
    ImportError::Candidate(error.to_string())
}
/// Missing input or source cannot authorize a partial import.
fn unavailable(error: impl std::fmt::Display) -> ImportError {
    ImportError::Unavailable(error.to_string())
}
/// Contradictory facts already bound by trusted L1 or landed bytes.
fn safety(error: impl std::fmt::Display) -> ImportError {
    ImportError::Safety(error.to_string())
}
/// Preserve the own-L1 adapter's integrity distinction.
fn own_error(error: abci::L1Error) -> ImportError {
    if error.is_integrity_failure() { safety(error) } else { unavailable(error) }
}

#[cfg(test)]
mod tests;
