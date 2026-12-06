//! Own-finalized-L1 admission and single-pass native-window reconstruction.

use super::*;
use crate::{
    committee::Validators,
    native::{Commit, RawBlock},
    types::CertifiedBlock,
    validate,
};
use abci::{
    AnchorState, AnchorWitness, FallbackReason, SignerStatus, Signers,
    committee::{self, SignerSet, SignerSource},
    config::MAX_SET_MEMBERS,
    fallback::FallbackKeys,
    l1::{
        OwnFinality,
        layout::{inbox, word_u48},
        mpt::verify_account_witness,
        own_finality, verify_anchor_witness,
    },
    rules,
};
use alloy_primitives::U256;
use prost::Message;
use tendermint_proto::v0_38::types::Commit as RawCommit;

/// Authenticate the exporter's fixed origin and selected landing before any archival consensus
/// request. Full window verification is still required before export.
pub async fn select_export<L: L1Source + ?Sized>(
    genesis: &GenesisDoc,
    height: u64,
    params: &ChainParams,
    l1: &L,
) -> Result<abci::genesis::VerifiedGenesis, ImportError> {
    params.validate().map_err(candidate)?;
    let fixed = abci::genesis::verify_original_genesis(genesis, params).map_err(candidate)?;
    for header in &fixed.l1_headers {
        canonical(l1, header).await?;
    }
    let origin = fixed.origin_height();
    if height < origin || height > abci::UINT48_MAX {
        return Err(candidate("invalid export checkpoint selection"))
    }
    // authenticate_snapshot takes the untagged witness RLP.
    let recovery = fixed.recovery.as_ref().map(|_| genesis.app_state.witness.slice(1..));
    own_landing(l1, params, height, &fixed, recovery).await?;
    Ok(fixed)
}

/// Authenticate the original genesis, own-finalized generation and retained landing, then
/// consume exactly one ascending native block window. Yields once per frame.
///
/// This is the only window authentication (DATA-5.4-2): callers must hand the stock installer
/// exactly these frames. The result never permits signing.
pub async fn authenticate_import<L, I>(
    package: &ImportPackage,
    blocks: I,
    params: &ChainParams,
    own_l1: &L,
) -> Result<VerifiedImport, ImportError>
where
    L: L1Source + ?Sized,
    I: Iterator<Item = Result<WindowBlock, ImportError>>,
{
    params.validate().map_err(candidate)?;
    if package.schema != IMPORT_SCHEMA {
        return Err(candidate("unsupported import schema"));
    }
    let fixed =
        abci::genesis::verify_original_genesis(&package.genesis, params).map_err(candidate)?;
    for header in &fixed.l1_headers {
        canonical(own_l1, header).await?;
    }
    let (origin, origin_hash) = (fixed.origin_height(), fixed.origin_hash());
    if package.origin_header.as_ref().is_some_and(|header| {
        header.number != origin ||
            header.hash_slow() != origin_hash ||
            (fixed.recovery.is_none() && header.state_root != fixed.genesis.genesis_state_root)
    }) {
        return Err(candidate("fixed origin execution header mismatch"));
    }
    let (recovery_witness, origin_anchor, origin_parent) =
        match (&fixed.recovery, &package.recovery_bootstrap) {
            (None, None) => {
                // The origin summary is overwritten at s.
                let header = package
                    .origin_header
                    .as_ref()
                    .or_else(|| package.execution_headers.last())
                    .ok_or_else(|| unavailable("missing execution boundary"))?;
                (None, fixed.anchor.clone(), parent_info(header, 0)?)
            }
            (Some(_), Some(bootstrap)) => {
                let abci::recovery::VerifiedBootstrap { witness, anchor, .. } =
                    bootstrap.verify(params).map_err(candidate)?;
                // The projected origin does not commit R's parent hash, so bind the full witness
                // to the authenticated genesis.
                if abci::genesis::AppStateJson::from(&witness) != package.genesis.app_state ||
                    package.origin_header.as_ref().is_some_and(|h| *h != witness.el_header)
                {
                    return Err(candidate(
                        "bootstrap witness differs from authenticated fixed recovery",
                    ));
                }
                abci::recovery::check_recovery_canonicality(own_l1, params, &witness)
                    .await
                    .map_err(|e| match e {
                        abci::recovery::RecoveryError::Unavailable(_) => unavailable(e),
                        abci::recovery::RecoveryError::Superseded { .. } => candidate(e),
                        _ => safety(e),
                    })?;
                match own_finality(own_l1, anchor.number, anchor.hash).await.map_err(own_error)? {
                    OwnFinality::Canonical => {}
                    OwnFinality::NotFinal { .. } => {
                        return Err(unavailable(
                            "recovery historical anchor is not final in own L1",
                        ));
                    }
                    OwnFinality::OffChain { .. } => {
                        return Err(candidate("recovery historical anchor is off own L1"));
                    }
                }
                let parent = abci::recovery::recovery_parent(&witness);
                (Some(alloy_rlp::encode(&witness).into()), anchor, parent)
            }
            _ => return Err(candidate("recovery bootstrap presence differs from original genesis")),
        };
    let landing =
        own_landing(own_l1, params, package.checkpoint_height, &fixed, recovery_witness).await?;
    // The origin state InitChain persists for the same genesis (DATA-5.4-1, RECOV-8.4-7).
    let mut state = fixed
        .origin_state(package.genesis.chain_id.clone(), origin_parent, origin_anchor)
        .map_err(candidate)?;
    // The genesis app_hash header(o + 1) carries.
    let genesis_app_hash = abci::valstate::app_hash(origin_hash, state.val_state.hash());
    // Source errors never assert a contradiction; only authenticated checks yield Safety.
    let mut blocks = blocks
        .map(|frame| {
            frame.map_err(|error| match error {
                ImportError::Safety(detail) => {
                    candidate(format!("unauthenticated block reader: {detail}"))
                }
                other => other,
            })
        })
        .peekable();
    if landing.height == origin {
        if landing.el_hash != origin_hash || landing.forced_cursor != state.forced_cursor {
            return Err(safety("selected origin landing contradicts fixed genesis"));
        }
        if let Some(frame) = blocks.next() {
            frame?;
            return Err(candidate("origin import cannot contain consensus frames"));
        }
        if package.boundary_header.is_some() ||
            !package.validator_state.is_empty() ||
            package.staking_witness.is_some() ||
            package.fallback_keys.is_some()
        {
            return Err(candidate("origin import must use fixed-genesis initialization"));
        }
        let headers = execution_prefix(package, &fixed, origin, origin, params)?;
        if fixed.recovery.is_none() {
            let header = headers.last().expect("verified origin prefix");
            let preceding_time = headers.iter().rev().nth(1).map_or(0, |h| h.timestamp);
            if origin > 0 && preceding_time >= header.timestamp {
                return Err(candidate("fixed origin execution predecessor timestamp mismatch"));
            }
            state.parent = parent_info(header, preceding_time)?;
        }
        return Ok(VerifiedImport {
            state,
            val_state_before: None,
            genesis: package.genesis.clone(),
            landing,
            block_id: None,
            first_height: None,
            execution_headers: headers,
            recovery_bootstrap: package.recovery_bootstrap.clone(),
        });
    }
    let first = blocks
        .peek()
        .ok_or_else(|| unavailable("missing consensus window"))?
        .as_ref()
        .map_err(Clone::clone)?;
    let max_block_bytes = abci::genesis::BLOCK_MAX_BYTES as usize;
    let (first_height, _) =
        check_header_projection(&first.block, &landing, &package.validator_state, max_block_bytes)?;
    let w = first_height
        .checked_sub(1)
        .filter(|w| *w >= origin && *w < landing.height)
        .ok_or_else(|| candidate("window starts outside current generation"))?;
    let mut headers = execution_prefix(package, &fixed, w, landing.height, params)?;
    let mut parent =
        headers.last().cloned().ok_or_else(|| unavailable("missing execution boundary"))?;
    let floor = header_floor(origin, landing.height, params.unsettled_limit);
    let earliest_fence = origin.max(landing.height.saturating_sub(params.unsettled_limit));
    let keep_from = floor.min(earliest_fence);
    let mut retained = headers.drain(..).filter(|h| h.number >= keep_from).collect::<Vec<_>>();
    let mut previous: Option<PreviousHeight> = None;
    let mut heights = Vec::new();
    let mut latest_anchor_height = None;
    let mut latest_anchor = None;
    let mut anchor_cache = BTreeMap::new();
    let mut terminal = None;
    // s's EL stateRoot, and the anchor of s - 1 (absent when s is the window's first block).
    let mut terminal_root = None;
    let mut anchor_below = None;
    let mut terminal_app_hash = None;
    // DATA-5.4-3.
    let mut val_state_before = None;
    let fixed_params_hash = abci::genesis::GenesisConsensusParams::etna_hash();
    let mut rejected = None;
    for frame in blocks.by_ref() {
        // Cached frames may never yield; give the controller's cancellation a turn.
        tokio::task::yield_now().await;
        let frame = frame?;
        let (_, before) = check_header_projection(
            &frame.block,
            &landing,
            &package.validator_state,
            max_block_bytes,
        )?;
        val_state_before = before.or(val_state_before);
        if frame.commit.len() > 2_000_000 || frame.validators.len() > MAX_SET_MEMBERS {
            return Err(candidate("native frame exceeds consensus resource bounds"));
        }
        let (pair, same_commit) = decode_frame(&frame, previous.as_ref().map(|p| &p.commit))?;
        let h = parent.number.checked_add(1).ok_or_else(|| candidate("height overflow"))?;
        if h > landing.height {
            return Err(candidate("successor block supplied beyond selected checkpoint"));
        }
        if pair.block.header.height.value() != h {
            return Err(candidate("requested block height mismatch"));
        }
        // Check fixed header fields before the commit, whose own checks would misclassify a
        // landed header as a bad certificate.
        if let Some(fault) =
            fixed_header_fault(&pair.block.header, &package.genesis.chain_id, fixed_params_hash)
                .or_else(|| evidence_fault(&pair.block.header))
        {
            rejected = Some((h, pair.block.header.hash(), fault));
            break;
        }
        // Commits, sets and links come before any block rule, so rules read only hash-chained
        // content.
        let committee = historical_set(&frame.validators)?;
        validate::verify_commit(
            &pair.commit,
            &pair.block.header,
            &committee,
            &package.genesis.chain_id,
        )
        .map_err(candidate)?;
        if let Some(prior) = &previous {
            if pair.block.header.last_block_id != Some(prior.id) {
                return Err(candidate("discontinuous native height/hash chain"));
            }
            let last = pair
                .block
                .last_commit
                .as_ref()
                .ok_or_else(|| candidate("missing successor LastCommit"))?;
            validate::verify_commit(
                last,
                &prior.header,
                &prior.validators,
                &package.genesis.chain_id,
            )
            .map_err(candidate)?;
            if !same_commit {
                return Err(candidate("nonterminal own commit differs from successor LastCommit"));
            }
        } else {
            verify_boundary(package.boundary_header.as_ref(), &pair, w, origin)?;
            // Only w + 1's envelope authenticates the EL header at w (DATA-5.4-2); a bad body
            // is left to the checks below.
            let transactions = pair.block.data.iter().cloned().map(Bytes::from).collect::<Vec<_>>();
            if pair.block.header.data_hash == Some(validate::data_hash(&pair.block.data)) &&
                abci::single_envelope(&transactions)
                    .is_ok_and(|env| env.block.header.parent_hash != parent.hash_slow())
            {
                return Err(candidate("execution prefix does not link to the first window block"));
            }
        }
        let content = async {
            let env = if previous.is_none() && w == origin {
                validate::verify_structure_at_origin(&pair, None, h, parent.hash_slow(), origin)
            } else {
                validate::verify_body_at_origin(&pair, h, parent.hash_slow(), origin)
            }
            .map_err(body_fault)?;
            if let Some(prior) = &previous &&
                (pair.block.header.validators_hash != prior.header.next_validators_hash ||
                    pair.block.header.time <= prior.header.time)
            {
                return Err(ContentFault::Rule("discontinuous native validator/time chain".into()));
            }
            let anchor_number = check_anchor_selection(&env, &parent, &state)?;
            let anchor =
                envelope_anchor(&env, anchor_number, own_l1, params, &mut anchor_cache).await?;
            check_metadata(
                &env,
                MetadataContext {
                    parent: &parent,
                    anchor: &anchor,
                    previous_anchor: latest_anchor.as_ref(),
                    state: &state,
                    params,
                    bft_time: pair.block.header.time,
                },
            )?;
            Ok((env, anchor))
        }
        .await;
        let (env, anchor) = match content {
            Ok(content) => content,
            Err(ContentFault::Now(error)) => return Err(error),
            Err(fault) => {
                rejected = Some((h, pair.block.header.hash(), fault));
                break;
            }
        };
        if env.anchor.is_some() {
            latest_anchor_height = Some(h);
        }
        heights.push((h, pair.block.header.time));
        if h >= keep_from {
            retained.push(env.block.header.clone());
        }
        if h == landing.height {
            state.parent = parent_info(&env.block.header, parent.timestamp)?;
            terminal = Some(pair.commit.block_id);
            terminal_root = Some(env.block.header.state_root);
            anchor_below = latest_anchor.clone();
            terminal_app_hash = Some(pair.block.header.app_hash.clone());
        }
        parent = env.block.header;
        latest_anchor = Some(anchor);
        if h == landing.height {
            break;
        }
        previous = Some(PreviousHeight {
            header: pair.block.header,
            id: pair.commit.block_id,
            validators: committee,
            commit: frame.commit,
        });
    }
    if let Some((height, hash, fault)) = rejected {
        return Err(confirm_landed(
            fault,
            height,
            hash,
            &mut blocks,
            &landing,
            &package.validator_state,
            max_block_bytes,
        )
        .await);
    }
    let block_id =
        terminal.ok_or_else(|| unavailable("window ended before selected checkpoint"))?;
    let before =
        val_state_before.ok_or_else(|| unavailable("window ended before selected checkpoint"))?;
    let latest_anchor_height =
        latest_anchor_height.ok_or_else(|| unavailable("window omits latest anchor witness"))?;
    let next = next_signers(&fixed, landing.height, anchor_below.as_ref(), &before.next)?;
    // Set checks compare keys and powers only; at s = o + 1 the whole state must be genesis'.
    let app_hash = terminal_app_hash.expect("the terminal block has a header");
    if landing.height - 1 == origin && app_hash.as_bytes() != genesis_app_hash.as_slice() {
        return Err(safety("header(o + 1)'s app_hash is not the generation's genesis app_hash"));
    }
    super::window::verify_complete_window(
        w,
        &heights,
        package.boundary_header.as_ref(),
        super::window::WindowContext {
            origin,
            terminal: landing.height,
            latest_anchor: latest_anchor_height,
        },
    )?;
    state.last_height = landing.height;
    state.last_comet_hash = landing.comet_hash;
    state.forced_cursor = landing.forced_cursor;
    // s + 1's LastCommit lists the set that signs s, the current set after s - 1.
    state.parent_signers = before.current.entries.clone();
    state.anchor = latest_anchor.expect("terminal block has anchor");
    // DATA-5.4-4, DATA-5.4-6.
    state.execution_floor =
        Some(abci::ExecutionFloor { number: landing.height, hash: state.parent.hash });
    if state.forced_cursor < state.anchor.inbox.forced_inclusion_head ||
        state.forced_cursor > state.anchor.inbox.forced_inclusion_tail
    {
        return Err(safety("landed FI cursor contradicts inherited authenticated queue bounds"));
    }
    let fence = state.anchor.inbox.last_checkpoint_height;
    retained.retain(|h| h.number >= floor.min(fence));
    let fence_hash = state.anchor.inbox.last_checkpoint_hash;
    let first = retained.first().expect("terminal header is retained");
    // When q = s - U is just below the range, the first retained header's parentHash
    // authenticates q.
    let fence_matches = if fence.checked_add(1) == Some(first.number) {
        first.parent_hash == fence_hash
    } else {
        retained.iter().any(|h| h.number == fence && h.hash_slow() == fence_hash)
    };
    if !fence_matches {
        return Err(safety("inherited anchor checkpoint contradicts authenticated EL ancestry"));
    }
    // After the authenticated comparisons, so the publisher's proof cannot hide a contradiction.
    let root = terminal_root.expect("the terminal block has an EL header");
    let (decided, after, keys) =
        decide_after(package, params, landing.height, root, &state.anchor)?;
    let updates = committee::validator_updates(&before.next.members(), &decided.members);
    state.val_state = before.advance(&updates).map_err(safety)?;
    state.signers = Signers { next, after };
    // Keep the lists FinalizeBlock(s) keeps.
    let origin_list = state.recovery.as_ref().map(|origin| origin.fallback_keys_hash);
    state.fallback_keys.retain(|hash, _| Some(*hash) == origin_list);
    state.fallback_keys.insert(keys.hash(), keys);
    // Complete the authenticated comparisons before polling the publisher for trailing data.
    if let Some(trailing) = blocks.next() {
        trailing?;
        return Err(candidate("successor block supplied beyond selected checkpoint"));
    }
    Ok(VerifiedImport {
        state,
        val_state_before: Some(before),
        genesis: package.genesis.clone(),
        landing,
        block_id: Some(block_id),
        first_height: Some(first_height),
        execution_headers: retained,
        recovery_bootstrap: package.recovery_bootstrap.clone(),
    })
}

/// Read the selected landing under the own-finalized state root, never a publisher root.
async fn own_landing<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    selected: u64,
    fixed: &abci::genesis::VerifiedGenesis,
    recovery_witness: Option<Bytes>,
) -> Result<Landing, ImportError> {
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
    let proof = l1
        .account_witness(params.inbox, &crate::l1::snapshot_landing_slots(height), finalized)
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
    let origin = fixed.origin_height();
    validate_selected_landing(&landing, snapshot.generation, origin, snapshot.checkpoint_height)?;
    if selected == origin &&
        fixed.recovery.is_none() &&
        (landing.parent_height != origin ||
            landing.generation != 0 ||
            landing.forced_cursor != 0 ||
            landing.el_hash != fixed.origin_hash() ||
            !landing.comet_hash.is_zero())
    {
        return Err(safety("selected initial landing contradicts fixed genesis"));
    }
    if selected == fixed.genesis.genesis_height && params.switch.is_some() {
        crate::l1::verify_start_checkpoint(l1, params, &snapshot).await.map_err(|error| {
            if error.is_retryable() { unavailable(error) } else { safety(error) }
        })?;
    }
    if selected > origin && selected < snapshot.checkpoint_height {
        verify_settled_suffix(l1, &snapshot, &landing, origin).await?;
    }
    own_canonical(l1, &header).await?;
    Ok(landing)
}

/// Authenticate one slot-285 record's three words against the pinned finalized root.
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
        forced_cursor: record.forced_head,
        el_hash: record.el_hash,
        comet_hash: record.comet_hash,
    })
}

/// Walk the settled parent links from the current frontier down to the selected height.
///
/// A same-generation rollback can strand old slot-285 records, so only this chain counts.
async fn verify_settled_suffix<L: L1Source + ?Sized>(
    l1: &L,
    snapshot: &crate::LandingSnapshot,
    selected: &Landing,
    origin: u64,
) -> Result<(), ImportError> {
    let slot = inbox::landing_record_slots(snapshot.checkpoint_height)[0];
    let packed = snapshot
        .inbox_witness
        .storage
        .iter()
        .find(|p| p.slot == slot)
        .expect("authenticated latest landing")
        .value;
    let mut child = snapshot.checkpoint_height;
    let mut parent = word_u48(packed, 0);
    loop {
        if parent >= child || parent < origin {
            return Err(safety("own finalized landing has an invalid parent-height link"));
        }
        match parent.cmp(&selected.height) {
            std::cmp::Ordering::Equal => return Ok(()),
            std::cmp::Ordering::Less => {
                return Err(candidate("checkpoint is not on the selected settled history"))
            }
            std::cmp::Ordering::Greater => {}
        }
        tokio::task::yield_now().await;
        let record = read_landing(l1, snapshot.inbox, &snapshot.l1_header, parent).await?;
        validate_selected_landing(&record, snapshot.generation, origin, snapshot.checkpoint_height)
            .map_err(|_| {
                safety(
                    "own finalized landing chain points to a missing or inconsistent predecessor",
                )
            })?;
        child = parent;
        parent = record.parent_height;
    }
}

/// Check a publisher header is canonical on the own finalized L1.
async fn canonical<L: L1Source + ?Sized>(
    l1: &L,
    header: &abci::RawL1Header,
) -> Result<(), ImportError> {
    match own_finality(l1, header.number(), header.hash()).await.map_err(own_error)? {
        OwnFinality::Canonical => Ok(()),
        OwnFinality::NotFinal { .. } => Err(unavailable("required L1 header is not finalized")),
        OwnFinality::OffChain { .. } => Err(candidate("publisher L1 header is not canonical")),
    }
}

/// Decode canonical original protobuf without normalizing away evidence or native key bytes.
fn decode_frame(
    frame: &WindowBlock,
    preceding_commit: Option<&Bytes>,
) -> Result<(CertifiedBlock, bool), ImportError> {
    let raw = RawBlock::decode(frame.block.as_ref()).map_err(candidate)?;
    let commit = RawCommit::decode(frame.commit.as_ref()).map_err(candidate)?;
    if raw.encode_to_vec() != frame.block || commit.encode_to_vec() != frame.commit {
        return Err(candidate("noncanonical native protobuf"));
    }
    let same_commit = preceding_commit.is_none_or(|previous| {
        raw.last_commit
            .as_ref()
            .is_some_and(|last| last.encode_to_vec().as_slice() == previous.as_ref())
    });
    let pair = CertifiedBlock::from_raw(raw, Commit::try_from(commit).map_err(candidate)?)
        .map_err(candidate)?;
    Ok((pair, same_commit))
}

/// Minimal retained predecessor for authenticating the successor's actual embedded certificate.
struct PreviousHeight {
    /// Signed native header at the preceding retained height.
    header: tendermint::block::Header,
    /// Exact hash/part-set commitment calculated from original block bytes.
    id: tendermint::block::Id,
    /// Keys and powers that verified the preceding height's own certificate.
    validators: Validators,
    /// Original canonical protobuf; stock C:h must reproduce these exact bytes.
    commit: Bytes,
}

/// A publisher-supplied historical set; the native header authenticates it later.
fn historical_set(entries: &[ImportValidator]) -> Result<Validators, ImportError> {
    let mut addresses = std::collections::BTreeSet::new();
    let mut total = 0u64;
    if entries.is_empty() {
        return Err(candidate("empty native validator set"));
    }
    for entry in entries {
        if entry.power == 0 || !addresses.insert(entry.key.address()) {
            return Err(candidate("invalid or duplicate historical validator"));
        }
        total = total
            .checked_add(entry.power)
            .filter(|p| *p <= abci::committee::MAX_TOTAL_POWER)
            .ok_or_else(|| candidate("historical voting power exceeds stock bound"))?;
    }
    Validators::from_powers(&entries.iter().map(|v| (v.key, v.power)).collect::<Vec<_>>())
        .map_err(candidate)
}

/// Check the predecessor header at w; only its header is needed.
fn verify_boundary(
    boundary: Option<&tendermint::block::Header>,
    first: &CertifiedBlock,
    w: u64,
    origin: u64,
) -> Result<(), ImportError> {
    match (boundary, w == origin) {
        (None, true) => Ok(()),
        (Some(header), false)
            if header.height.value() == w &&
                header.chain_id == first.block.header.chain_id &&
                first.block.header.last_block_id.is_some_and(|id| id.hash == header.hash()) &&
                header.time < first.block.header.time =>
        {
            Ok(())
        }
        (None, false) => Err(unavailable("missing authenticated predecessor header at w")),
        _ => Err(candidate("invalid or unexpected predecessor header")),
    }
}

/// Check the ascending EL prefix through w is linked; w + 1 authenticates it later.
fn execution_prefix(
    package: &ImportPackage,
    fixed: &abci::genesis::VerifiedGenesis,
    w: u64,
    height: u64,
    params: &ChainParams,
) -> Result<Vec<Header>, ImportError> {
    let origin = fixed.origin_height();
    let first = header_floor(origin, height, params.unsettled_limit).min(w);
    let mut headers = package.execution_headers.clone();
    if headers.is_empty() && first == origin && w == origin {
        headers.extend(package.origin_header.clone());
    }
    if headers.first().is_none_or(|h| h.number > first) ||
        headers.last().is_none_or(|h| h.number != w)
    {
        return Err(unavailable(format!("required execution prefix {first}..={w}")));
    }
    for header in &headers {
        crate::history::check_header_capacity(header).map_err(candidate)?;
    }
    for pair in headers.windows(2) {
        if pair[1].number != pair[0].number + 1 || pair[1].parent_hash != pair[0].hash_slow() {
            return Err(candidate("discontinuous execution prefix"));
        }
    }
    if let Some(header) = headers.iter().find(|h| h.number == origin) &&
        (header.hash_slow() != fixed.origin_hash() ||
            (fixed.recovery.is_none() &&
                header.state_root != fixed.genesis.genesis_state_root))
    {
        return Err(candidate("execution prefix contradicts fixed origin"));
    }
    Ok(headers)
}

/// Check a publisher's anchor choice against origin/parent context before any L1 lookup.
fn check_anchor_selection(
    env: &abci::EtnaEnvelope,
    parent: &Header,
    state: &AppState,
) -> Result<u64, ImportError> {
    // Only the deployment-core prefix is decoded before the ruleset refusal.
    let rules::ExtraDataPrefix { generation, anchor: number, .. } =
        rules::decode_extra_data_prefix(&env.block.header.extra_data).map_err(candidate)?;
    if generation != state.generation {
        return Err(candidate("execution generation differs from the current generation"));
    }
    let parent_number = if parent.number == state.origin_height() {
        state.anchor.number
    } else {
        rules::decode_extra_data_prefix(&parent.extra_data).map_err(candidate)?.anchor
    };
    let first = parent.number == state.origin_height();
    if env.anchor.is_some() != (first || number != parent_number) {
        return Err(candidate("anchor witness presence violates inheritance rules"));
    }
    rules::check_anchor_progress(parent_number, number, state.anchor_floor()).map_err(candidate)?;
    if env.anchor.as_ref().is_some_and(|w| w.l1_header.number() != number) {
        return Err(candidate("anchor witness and EL extraData differ"));
    }
    Ok(number)
}

/// Recover an inherited anchor from own L1 when its witness precedes the evidence suffix.
async fn envelope_anchor<L: L1Source + ?Sized>(
    env: &abci::EtnaEnvelope,
    number: u64,
    l1: &L,
    params: &ChainParams,
    cache: &mut BTreeMap<u64, AnchorState>,
) -> Result<AnchorState, ImportError> {
    if let Some(witness) = &env.anchor {
        canonical(l1, &witness.l1_header).await?;
        let anchor = verify_anchor_witness(witness, params.inbox).map_err(candidate)?;
        if anchor.number != number {
            return Err(candidate("anchor witness and EL extraData differ"));
        }
        cache.insert(number, anchor.clone());
        return Ok(anchor);
    }
    if let Some(anchor) = cache.get(&number) {
        return Ok(anchor.clone());
    }
    let l1_header = abci::l1::source::header_at(l1, number).await.map_err(own_error)?;
    own_canonical(l1, &l1_header).await?;
    let inbox = l1
        .account_witness(params.inbox, &inbox::anchor_slots(), number)
        .await
        .map_err(own_error)?;
    let anchor =
        verify_anchor_witness(&AnchorWitness { l1_header, inbox }, params.inbox).map_err(safety)?;
    cache.insert(number, anchor.clone());
    Ok(anchor)
}

/// Inputs of [`check_metadata`].
struct MetadataContext<'a> {
    /// Hash-linked preceding execution header.
    parent: &'a Header,
    /// Own-L1 authenticated anchor selected by this block.
    anchor: &'a AnchorState,
    /// Prior retained block's inherited anchor, when available.
    previous_anchor: Option<&'a AnchorState>,
    /// Immutable deployment and generation facts.
    state: &'a AppState,
    /// Authenticated chain rules.
    params: &'a ChainParams,
    /// Native consensus time, with nanoseconds.
    bft_time: tendermint::Time,
}

/// Check timestamp, fixed rules and inherited metadata without executing transactions or FI.
fn check_metadata(
    env: &abci::EtnaEnvelope,
    context: MetadataContext<'_>,
) -> Result<(), ContentFault> {
    let MetadataContext { parent, anchor, previous_anchor, state, params, bft_time } = context;
    let height = env.block.header.number;
    let bft_secs = u64::try_from(bft_time.unix_timestamp()).map_err(candidate)?;
    if env.block.header.timestamp !=
        rules::block_timestamp(parent.timestamp, bft_secs, anchor.timestamp)
    {
        return Err(candidate(
            "execution timestamp differs from authenticated consensus/anchor rule",
        )
        .into());
    }
    let number = anchor.number;
    if anchor.inbox.recovery_generation != state.generation ||
        env.block.header.parent_beacon_block_root != Some(anchor.state_root)
    {
        return Err(candidate("execution generation/anchor fields mismatch").into());
    }
    if previous_anchor.is_some_and(|a| a.number == number && a != anchor) {
        return Err(candidate("same inherited anchor has inconsistent facts").into());
    }
    rules::check_checkpoint_height(parent.number, anchor.inbox.last_checkpoint_height)
        .map_err(candidate)?;
    rules::check_back_pressure(height, anchor.inbox.last_checkpoint_height, params.unsettled_limit)
        .map_err(candidate)?;
    rules::check_rules_schedule(
        anchor.inbox.rules_schedule,
        &parent_info(parent, 0)?,
        env.block.header.timestamp,
    )
    .map_err(|e| match e {
        // A ruleset this software lacks needs an upgrade, not a new source.
        rules::RuleViolation::UnsupportedRuleset { .. } => ContentFault::Unsupported(e.to_string()),
        _ => ContentFault::Rule(e.to_string()),
    })?;
    // Ruleset-0 fields come after the ruleset refusal, as a later ruleset may change them.
    rules::check_fixed_fields(&env.block.header).map_err(candidate)?;
    rules::decode_extra_data(&env.block.header.extra_data).map_err(candidate)?;
    rules::check_anchor_freshness(
        env.block.header.timestamp,
        anchor.timestamp,
        state.timing.max_anchor_age,
    )
    .map_err(candidate)?;
    abci::app::check_execution_size(&env.block).map_err(candidate)?;
    Ok(())
}

/// Compare a validator set's keys and powers, ignoring priority.
fn same_powers(set: &abci::valstate::ValSet, powers: &[(abci::key::ConsensusKey, u64)]) -> bool {
    set.entries.iter().map(|e| (e.key, e.power as u64)).collect::<BTreeMap<_, _>>() ==
        powers.iter().copied().collect::<BTreeMap<_, _>>()
}

/// Where `set`, the set that signs s + 1 at `height` s, comes from (spec 4.3).
///
/// The import lacks s − 1's post-state, so a set matching the anchor's list is reported as the
/// list ([`FallbackReason::Imported`] unless the minimum is 2^256 − 1); anything else is a
/// candidate of unknown total stake.
fn next_signers(
    fixed: &abci::genesis::VerifiedGenesis,
    height: u64,
    below: Option<&AnchorState>,
    set: &abci::valstate::ValSet,
) -> Result<SignerStatus, ImportError> {
    if height - 1 == fixed.origin_height() {
        if !same_powers(set, &fixed.initial_set()) {
            return Err(safety(
                "the committed set that signs s + 1 is not the origin record's fallback keys",
            ));
        }
        return Ok(SignerStatus::origin(&fixed.fallback_keys));
    }
    let anchor = below.ok_or_else(|| unavailable("window omits s - 1"))?;
    let (hash, min_total_stake) = (anchor.inbox.fallback_keys_hash, anchor.inbox.min_total_stake);
    let members = set.members();
    // A list holds keys ascending; the set keeps CometBFT's order.
    let mut keys = members.iter().map(|(key, _)| *key).collect::<Vec<_>>();
    keys.sort();
    let list = members
        .iter()
        .all(|(_, power)| *power == 1)
        .then(|| FallbackKeys::new(keys).ok())
        .flatten()
        .filter(|keys| keys.hash() == hash);
    match list {
        Some(keys) => Ok(SignerStatus {
            fallback_reason: Some(if min_total_stake == U256::MAX {
                FallbackReason::MinTotalStakeMax
            } else {
                FallbackReason::Imported
            }),
            min_total_stake: Some(min_total_stake),
            ..SignerStatus::origin(&keys)
        }),
        None if min_total_stake == U256::MAX => Err(safety(
            "the committed set that signs s + 1 is not the fallback key list that s - 1's \
             anchor proves under a minimum total stake of 2^256 - 1",
        )),
        None => Ok(SignerStatus {
            source: SignerSource::Candidate,
            fallback_reason: None,
            snapshot_height: Some(height - 1),
            total_stake: None,
            min_total_stake: Some(min_total_stake),
            fallback_keys_hash: None,
            size: members.len(),
        }),
    }
}

/// The set that signs s + 2, decided at `height` s as FinalizeBlock(s) does (spec 4.3), its
/// source, and the fallback key list s's `anchor` proves.
///
/// A missing proof or list is unavailable; one that does not verify is a bad candidate.
fn decide_after(
    package: &ImportPackage,
    params: &ChainParams,
    height: u64,
    state_root: B256,
    anchor: &AnchorState,
) -> Result<(SignerSet, SignerStatus, FallbackKeys), ImportError> {
    let witness = package
        .staking_witness
        .as_ref()
        .ok_or_else(|| unavailable("missing staking proof at s"))?;
    let keys = package
        .fallback_keys
        .clone()
        .ok_or_else(|| unavailable("missing fallback key list of s's anchor"))?;
    let (hash, min_total_stake) = (anchor.inbox.fallback_keys_hash, anchor.inbox.min_total_stake);
    if keys.hash() != hash {
        return Err(candidate(format!(
            "fallback key list {} is not the list {hash} s's anchor proves",
            keys.hash()
        )));
    }
    let (words, _) =
        crate::l1::verify_staking_witness(state_root, params.staking, witness, height, &[])
            .map_err(|error| match error {
                crate::LanderError::Safety(detail) => candidate(detail),
                other => candidate(other),
            })?;
    Ok(match committee::candidate_members(height, &words, min_total_stake) {
        Ok(members) => {
            let status =
                SignerStatus::candidate(height, words.total_stake, min_total_stake, members.len());
            (SignerSet { source: SignerSource::Candidate, members }, status, keys)
        }
        Err(cause) => {
            // FinalizeBlock(s) reads no snapshot under this minimum, so it records no total.
            let status = if min_total_stake == U256::MAX {
                SignerStatus::min_total_stake_max(&keys)
            } else {
                SignerStatus::fallback(&keys, cause, words.total_stake, min_total_stake)
            };
            let members = keys.validator_set();
            (SignerSet { source: SignerSource::Fallback, members }, status, keys)
        }
    })
}

/// Check an own-L1 header is canonical; a contradiction from the own source is `Safety`.
async fn own_canonical<L: L1Source + ?Sized>(
    l1: &L,
    header: &abci::RawL1Header,
) -> Result<(), ImportError> {
    match own_finality(l1, header.number(), header.hash()).await.map_err(own_error)? {
        OwnFinality::Canonical => Ok(()),
        OwnFinality::NotFinal { .. } => Err(unavailable("own L1 finalized observation receded")),
        OwnFinality::OffChain { .. } => {
            Err(safety("own L1 finalized header contradicts its canonical hash"))
        }
    }
}

/// Why window content was refused; rule failures are classified by [`confirm_landed`].
#[derive(Debug)]
enum ContentFault {
    /// A source, own-L1 or byte-authentication result that does not wait for the chain.
    Now(ImportError),
    /// The content breaks a fixed rule: a contradiction if landed, else a bad candidate.
    Rule(String),
    /// The content selects a ruleset this software lacks: the node must upgrade if landed.
    Unsupported(String),
}

/// Native header fields fixed for the whole generation (CONS-3.1-9, START-10-21,
/// START-10.1-3d).
fn fixed_header_fault(
    header: &tendermint::block::Header,
    chain_id: &str,
    params_hash: B256,
) -> Option<ContentFault> {
    (header.version.block != 11 ||
        header.version.app != abci::app::APP_VERSION ||
        header.chain_id.as_str() != chain_id ||
        header.consensus_hash.as_bytes() != params_hash.as_slice())
    .then(|| {
        ContentFault::Rule(
            "native block has different protocol, app version, chain id or consensus parameters"
                .into(),
        )
    })
}

/// Refuse a header whose EvidenceHash is not the empty list's (CONS-3.1-10, DATA-5.4-5).
fn evidence_fault(header: &tendermint::block::Header) -> Option<ContentFault> {
    let empty = tendermint::Hash::Sha256(tendermint::merkle::simple_hash_from_byte_vectors::<
        tendermint::crypto::default::Sha256,
    >(&[] as &[Vec<u8>]));
    (header.evidence_hash != Some(empty))
        .then(|| ContentFault::Rule("native block carries evidence (CONS-3.1-10)".into()))
}

/// Content checks report rule failures as candidate errors; those wait for the chain.
impl From<ImportError> for ContentFault {
    fn from(error: ImportError) -> Self {
        match error {
            ImportError::Candidate(detail) => Self::Rule(detail),
            other => Self::Now(other),
        }
    }
}

/// Split block validation errors into commitment faults (publisher) and content rules.
fn body_fault(error: validate::ValidationError) -> ContentFault {
    match error {
        validate::ValidationError::Commitment(
            "genesis last commit" | "missing or conflicting previous block/commit",
        ) |
        validate::ValidationError::Etna(_) => ContentFault::Rule(error.to_string()),
        _ => ContentFault::Now(candidate(error)),
    }
}

/// Classify content refused at `height`: landed only if the remaining headers link it to the
/// finalized landing at s, otherwise forged.
async fn confirm_landed(
    fault: ContentFault,
    mut height: u64,
    mut hash: tendermint::Hash,
    blocks: &mut impl Iterator<Item = Result<WindowBlock, ImportError>>,
    landing: &Landing,
    preimage: &[u8],
    max_block_bytes: usize,
) -> ImportError {
    while height < landing.height {
        tokio::task::yield_now().await;
        let header = match blocks.next() {
            None => return unavailable("window ended before selected checkpoint"),
            Some(Err(error)) => return error,
            Some(Ok(frame)) => {
                if let Err(error) =
                    check_header_projection(&frame.block, landing, preimage, max_block_bytes)
                {
                    return error;
                }
                match native_header(&frame.block) {
                    Ok(header) => header,
                    Err(error) => return error,
                }
            }
        };
        if header.height.value() != height + 1 ||
            header.last_block_id.map(|id| id.hash) != Some(hash)
        {
            return candidate("refused window block is not on the landed chain");
        }
        height += 1;
        hash = header.hash();
    }
    if hash.as_bytes() != landing.comet_hash.as_slice() {
        return candidate("refused window block is not on the landed chain");
    }
    match fault {
        ContentFault::Now(error) => error,
        ContentFault::Rule(detail) => safety(format!("landed window block breaks rules: {detail}")),
        ContentFault::Unsupported(detail) => unavailable(detail),
    }
}

/// Decode only the native header of an original block.
fn native_header(block: &Bytes) -> Result<tendermint::block::Header, ImportError> {
    HeaderProjection::decode(block.as_ref())
        .map_err(candidate)?
        .header
        .ok_or_else(|| candidate("missing native header"))?
        .try_into()
        .map_err(candidate)
}

/// The header field of a native block protobuf.
#[derive(prost::Message)]
struct HeaderProjection {
    /// Original native header.
    #[prost(message, optional, tag = "1")]
    header: Option<tendermint_proto::v0_38::types::Header>,
}

/// The data field, separate so nonterminal headers never copy transaction payloads.
#[derive(prost::Message)]
struct DataProjection {
    /// The original transaction array, including the exact envelope bytes.
    #[prost(message, optional, tag = "2")]
    data: Option<tendermint_proto::v0_38::types::Data>,
}

/// Read a block's height and, at s, check it against the landing before any other decoding,
/// returning the authenticated `preimage` for s − 1. Oversized blocks (START-10-21) are refused
/// first.
fn check_header_projection(
    block: &Bytes,
    landing: &Landing,
    preimage: &[u8],
    max_block_bytes: usize,
) -> Result<(u64, Option<ValState>), ImportError> {
    if block.len() > max_block_bytes {
        return Err(candidate("native block exceeds consensus byte bound"));
    }
    let raw = HeaderProjection::decode(block.as_ref())
        .map_err(candidate)?
        .header
        .ok_or_else(|| candidate("missing native header"))?;
    let height = u64::try_from(raw.height).map_err(candidate)?;
    if height != landing.height {
        return Ok((height, None));
    }
    let header: tendermint::block::Header = raw.try_into().map_err(candidate)?;
    if B256::from_slice(header.hash().as_bytes()) != landing.comet_hash {
        return Err(candidate("terminal Comet hash differs from finalized landing"));
    }
    let txs = DataProjection::decode(block.as_ref())
        .map_err(candidate)?
        .data
        .ok_or_else(|| candidate("missing terminal original data"))?
        .txs;
    if header.data_hash != Some(validate::data_hash(&txs)) {
        return Err(candidate("terminal DataHash does not authenticate envelope"));
    }
    let transactions = txs.into_iter().map(Bytes::from).collect::<Vec<_>>();
    // The landing's Comet hash and DataHash fix these bytes, so no publisher can repair them.
    let envelope = abci::single_envelope(&transactions)
        .map_err(|e| safety(format!("authenticated terminal envelope is malformed: {e}")))?;
    if envelope.block.header.hash_slow() != landing.el_hash {
        return Err(safety("authenticated terminal envelope execution hash contradicts landing"));
    }
    let before = authenticate_preimage(preimage, &header, envelope.block.header.parent_hash)?;
    Ok((height, Some(before)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::consensus_mpt::Fixture;
    use alloy_primitives::U256;

    #[tokio::test]
    async fn late_window_only_needs_linked_suffix_headers() {
        let fx = Fixture::new(0, 1);
        let mut package = crate::test_utils::consensus_mpt::import_package(&fx, 1).await;
        let mut params = fx.params.clone();
        params.unsettled_limit = 300;
        let fixed = abci::genesis::verify_original_genesis(&package.genesis, &fx.params).unwrap();
        package.origin_header = None;
        for number in 601..=700 {
            package.execution_headers.push(Header {
                number,
                parent_hash: package.execution_headers.last().map_or(B256::ZERO, Header::hash_slow),
                ..Default::default()
            });
        }
        let headers = execution_prefix(&package, &fixed, 700, 900, &params).unwrap();
        assert_eq!(headers.first().unwrap().number, 601);
        package.execution_headers.remove(0);
        assert!(matches!(
            execution_prefix(&package, &fixed, 700, 900, &params),
            Err(ImportError::Unavailable(_))
        ));
    }

    #[test]
    fn boundary_header_is_bound_without_reading_its_block_commit_or_set() {
        let fx = Fixture::new(6, 6);
        let first = &fx.blocks[&2];
        let mut boundary = fx.blocks[&1].block.header.clone();
        verify_boundary(Some(&boundary), first, 1, 0).unwrap();
        assert!(matches!(verify_boundary(None, first, 1, 0), Err(ImportError::Unavailable(_))));
        boundary.time = tendermint::Time::from_unix_timestamp(1, 0).unwrap();
        assert!(matches!(
            verify_boundary(Some(&boundary), first, 1, 0),
            Err(ImportError::Candidate(_))
        ));
        assert!(verify_boundary(Some(&fx.blocks[&1].block.header), &fx.blocks[&1], 0, 0).is_err());
    }

    #[test]
    fn rules_boundary_is_selected_from_inherited_anchor_and_block_time() {
        let fx = Fixture::new(6, 6);
        let mut env = abci::EtnaEnvelope::decode(&fx.blocks[&6].block.data[0]).unwrap();
        let mut anchor = fx.anchors[&6].clone();
        let state = AppState {
            schema_version: abci::store::STATE_SCHEMA_VERSION,
            app_version: 1,
            chain_id: fx.blocks[&6].block.header.chain_id.to_string(),
            generation: 0,
            recovery: None,
            inbox: fx.params.inbox,
            genesis: fx.snapshot.genesis.clone(),
            timing: fx.timing.origin,
            last_height: 5,
            last_comet_hash: B256::ZERO,
            parent: parent_info(&fx.headers[&5], fx.headers[&4].timestamp).unwrap(),
            anchor: fx.anchors[&5].clone(),
            forced_cursor: 0,
            val_state: fx.val_states[&5].clone(),
            parent_signers: fx.val_states[&4].current.entries.clone(),
            signers: abci::Signers::origin(&fx.origin_keys),
            fallback_keys: Default::default(),
            execution_floor: None,
        };
        let check = |env: &abci::EtnaEnvelope, anchor: &AnchorState| {
            check_metadata(
                env,
                MetadataContext {
                    parent: &fx.headers[&5],
                    anchor,
                    previous_anchor: None,
                    state: &state,
                    params: &fx.params,
                    bft_time: fx.blocks[&6].block.header.time,
                },
            )
        };
        anchor.inbox.rules_schedule =
            (U256::from(1) << 48) | (U256::from(env.block.header.timestamp + 1) << 96);
        check(&env, &anchor).unwrap();
        let unsupported = (U256::from(1) << 48) | (U256::from(env.block.header.timestamp) << 96);
        anchor.inbox.rules_schedule = unsupported;
        assert!(
            matches!(check(&env, &anchor), Err(ContentFault::Unsupported(ref message)) if message.contains("ruleset"))
        );
        // A later ruleset may allow a nonzero nonce; a safety halt here would be permanent.
        env.block.header.nonce = alloy_primitives::B64::from(1u64);
        assert!(
            matches!(check(&env, &anchor), Err(ContentFault::Unsupported(ref message)) if message.contains("ruleset"))
        );
        anchor.inbox.rules_schedule = U256::ZERO;
        assert!(
            matches!(check(&env, &anchor), Err(ContentFault::Rule(ref message)) if message.contains("nonce"))
        );
        env.block.header.nonce = alloy_primitives::B64::ZERO;
        // Likewise extraData after its 13-byte prefix.
        let original = env.block.header.extra_data.clone();
        let mut longer = original.to_vec();
        longer.push(0xab);
        env.block.header.extra_data = longer.into();
        assert_eq!(
            check_anchor_selection(&env, &fx.headers[&5], &state).unwrap(),
            fx.anchors[&6].number
        );
        let mut parent = fx.headers[&5].clone();
        let mut parent_extra = parent.extra_data.to_vec();
        parent_extra.push(0xab);
        parent.extra_data = parent_extra.into();
        assert_eq!(check_anchor_selection(&env, &parent, &state).unwrap(), fx.anchors[&6].number);
        anchor.inbox.rules_schedule = unsupported;
        assert!(
            matches!(check(&env, &anchor), Err(ContentFault::Unsupported(ref message)) if message.contains("ruleset"))
        );
        anchor.inbox.rules_schedule = U256::ZERO;
        assert!(
            matches!(check(&env, &anchor), Err(ContentFault::Rule(ref message)) if message.contains("30 bytes")),
            "{:?}",
            check(&env, &anchor)
        );
        env.block.header.extra_data = original;
        // The fee-sharing byte is deployment core, refused before the ruleset is known.
        assert_eq!(
            check_anchor_selection(&env, &fx.headers[&5], &state).unwrap(),
            fx.anchors[&6].number
        );
        let mut extra = env.block.header.extra_data.to_vec();
        extra[0] = 50;
        env.block.header.extra_data = extra.into();
        assert!(
            matches!(check_anchor_selection(&env, &fx.headers[&5], &state), Err(ImportError::Candidate(ref message)) if message.contains("extra_data")),
            "{:?}",
            check_anchor_selection(&env, &fx.headers[&5], &state)
        );
    }

    /// `go run` of stock v0.40.1 `ConsensusParams.Hash` with the fixed `max_bytes = 2,097,152`
    /// and `max_gas = -1`.
    #[test]
    fn fixed_consensus_hash_matches_stock_v040_oracle() {
        assert_eq!(
            abci::genesis::GenesisConsensusParams::etna_hash(),
            alloy_primitives::b256!(
                "5a5e769362014cf54a23352cd4537ed64b191852bf6fbb2f9a374a6891455fc7"
            )
        );
    }
}
