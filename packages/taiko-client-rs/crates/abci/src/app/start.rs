//! The start decision: before the ABCI socket opens, the own finalized L1, the local EL and the
//! store decide where this node starts. [`App::open`] installs the state of a start at a landed
//! checkpoint, then publishes the CometBFT genesis document, and for such a start the trust root
//! CometBFT bootstraps its stores from, for its Comet launcher.
//!
//! A local install that cannot start the current generation is refused with what the operator
//! must do; nothing is moved or deleted, and no fatal evidence is recorded. Own-L1 input that is
//! missing or not final yet is waited for.

use alloy_consensus::Header;
use alloy_primitives::{B256, hex};
use serde::Serialize;
use tracing::info;

use super::{
    AbciError, App, AppOptions, ErrorClass, classify, finalize::Backoff, init::parent_info,
    landed::verified_genesis, within,
};
use crate::{
    config::ChainParams,
    engine::Engine,
    genesis::{GenesisDoc, GenesisError, build_genesis, verify_original_genesis},
    l1::{
        L1Source, ReadBounded,
        layout::{inbox, word_u48},
    },
    recovery::{RecoveryError, build_recovery_genesis},
    rules::decode_extra_data_prefix,
    store::{AppState, Store, StoreError},
    types::{AnchorState, ParentInfo},
};

/// The file of the published genesis document, under [`Store::start_dir`].
pub const GENESIS_FILE: &str = "genesis.json";

/// The file of the published trust root, under [`Store::start_dir`]; only a start at a landed
/// checkpoint has one.
pub const TRUST_ROOT_FILE: &str = "bootstrap.json";

/// Where this node starts.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Start {
    /// The store holds the current generation's state: CometBFT resumes from its own data.
    Resume(GenesisDoc),
    /// The EL head is the landed checkpoint `trust` above the generation's start, and the store is
    /// empty or holds that checkpoint's state: CometBFT bootstraps its stores there and block-syncs
    /// from the next height.
    Landed {
        /// The current generation's original genesis document.
        genesis: GenesisDoc,
        /// The checkpoint.
        trust: TrustRoot,
        /// The own-L1 anchor of its block.
        anchor: Box<AnchorState>,
        /// Its block as the parent of the next one.
        parent: Box<ParentInfo>,
    },
    /// The store is empty and the EL head is the generation's start, or a superseded chain's
    /// block above it: CometBFT starts from genesis and `InitChain` verifies it.
    Genesis(GenesisDoc),
}

/// A landed checkpoint s, as own finalized L1 records it and `etna-comet-import bootstrap` takes
/// it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct TrustRoot {
    /// The height s, the light client's `trust_height`.
    #[serde(rename = "trust_height")]
    pub height: u64,
    /// The Comet block hash landed at s, the light client's `trust_hash`.
    #[serde(rename = "trust_hash", serialize_with = "upper_hex")]
    pub hash: B256,
    /// The app hash after s, which is its EL block hash.
    #[serde(serialize_with = "upper_hex")]
    pub app_hash: B256,
}

/// Why the node does not start.
#[derive(Debug, thiserror::Error)]
pub enum StartError {
    /// The local store or EL cannot start the current generation; the value says what the
    /// operator must do.
    #[error("refusing to start: {0}")]
    Refused(String),
    /// The start could not be published.
    #[error(transparent)]
    Store(#[from] StoreError),
    /// The app could not be built over its store (e.g. an inconsistent persisted state); boxed,
    /// as the app error is large.
    #[error(transparent)]
    App(#[from] Box<AbciError>),
}

impl Start {
    /// The genesis document CometBFT must hold.
    pub fn genesis(&self) -> &GenesisDoc {
        match self {
            Self::Resume(genesis) | Self::Genesis(genesis) | Self::Landed { genesis, .. } => {
                genesis
            }
        }
    }

    /// The trust root, for a start at a landed checkpoint only.
    pub fn trust_root(&self) -> Option<TrustRoot> {
        match self {
            Self::Landed { trust, .. } => Some(*trust),
            Self::Resume(_) | Self::Genesis(_) => None,
        }
    }

    /// Replaces the start published in `store` with this one: the genesis document's exact
    /// `genesis.json` bytes and, for a start at a landed checkpoint, the trust root.
    pub fn publish(&self, store: &Store) -> Result<(), StoreError> {
        let genesis = format!("{}\n", self.genesis().to_json_pretty()).into_bytes();
        let mut files = vec![(GENESIS_FILE, genesis)];
        if let Some(trust) = self.trust_root() {
            let json = serde_json::to_vec(&trust).map_err(StoreError::Encode)?;
            files.push((TRUST_ROOT_FILE, json));
        }
        store.publish_start(&files)
    }
}

/// What stops one attempt.
#[derive(Debug)]
pub(super) enum Blocked {
    /// Own-L1 input is missing or not final yet: retry.
    Wait(String),
    /// The local data cannot start this generation, or the own L1 contradicts itself: refuse.
    Refuse(String),
}

impl From<AbciError> for Blocked {
    /// Missing data waits; anything else refuses the start.
    fn from(error: AbciError) -> Self {
        match classify(&error) {
            ErrorClass::MissingData => Self::Wait(error.to_string()),
            ErrorClass::Contradiction | ErrorClass::Other => Self::Refuse(error.to_string()),
        }
    }
}

/// A refusal for `reason`.
fn refuse(reason: impl Into<String>) -> Blocked {
    Blocked::Refuse(reason.into())
}

/// Waits while the generation-zero genesis inputs are not written or not final.
fn genesis_blocked(error: GenesisError) -> Blocked {
    match error {
        GenesisError::StartNotWritten |
        GenesisError::InitializationNotFinal { .. } |
        GenesisError::FallbackKeysUnavailable { .. } => Blocked::Wait(error.to_string()),
        GenesisError::L1(error) if !error.is_integrity_failure() => {
            Blocked::Wait(error.to_string())
        }
        GenesisError::Recovery(error) => recovery_blocked(error),
        error => refuse(error.to_string()),
    }
}

/// Waits while recovery inputs are unavailable or the generation moved during the reads.
fn recovery_blocked(error: RecoveryError) -> Blocked {
    match error {
        RecoveryError::Unavailable(_) | RecoveryError::Superseded { .. } => {
            Blocked::Wait(error.to_string())
        }
        RecoveryError::StartNotHeld { height, el_hash } => refuse(format!(
            "the execution engine does not hold the settled block {el_hash} at the recovery start \
             {height}: restore or roll the EL back to it"
        )),
        RecoveryError::Invalid(_) | RecoveryError::ConfigMismatch { .. } => {
            refuse(error.to_string())
        }
    }
}

/// The oldest EL header the next block's BLOCKHASH context and the unsettled-depth ancestry fence
/// need below the head `height` of a generation that starts at `start`.
pub(super) fn header_floor(start: u64, height: u64, unsettled_limit: u64) -> u64 {
    height
        .saturating_sub(255)
        .min(start.max(height.saturating_sub(unsettled_limit.saturating_sub(1))))
}

/// `hash` as the bare upper-case hex CometBFT prints.
fn upper_hex<S: serde::Serializer>(hash: &B256, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&hex::encode_upper(hash))
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// Builds the app over `store` and publishes where it starts, before anything serves it. The
    /// start an earlier process published is withdrawn first, so a launcher waits for this
    /// decision instead of installing that one.
    pub async fn open(
        l1: L,
        engine: E,
        params: ChainParams,
        store: Store,
        opts: AppOptions,
    ) -> Result<Self, StartError> {
        store.withdraw_start()?;
        let publication = store.clone();
        let mut app = Self::new(l1, engine, params, store, opts).map_err(Box::new)?;
        let start = app.decide_start().await?;
        match &start {
            Start::Landed { genesis, trust, anchor, parent } if app.state.is_none() => {
                app.install_landed(genesis, *trust, anchor, parent).await.map_err(Box::new)?;
            }
            Start::Genesis(genesis) if app.state.is_none() => {
                app.install_start(genesis).await.map_err(Box::new)?;
            }
            _ => {}
        }
        start.publish(&publication)?;
        info!(
            dir = %publication.start_dir().display(),
            chain_id = %start.genesis().chain_id,
            trust_root = ?start.trust_root(),
            "published the CometBFT start"
        );
        Ok(app)
    }

    /// Decides where this node starts, waiting while own-L1 input is missing. A refusal names
    /// what the operator must change; the node records nothing.
    pub async fn decide_start(&self) -> Result<Start, StartError> {
        let height = self.state.as_ref().map_or(0, |state| state.last_height);
        let mut backoff = Backoff::startup("the start decision", height);
        loop {
            match self.try_start().await {
                Ok(start) => return Ok(start),
                Err(Blocked::Wait(reason)) => backoff.wait("startup", &reason).await,
                Err(Blocked::Refuse(reason)) => return Err(StartError::Refused(reason)),
            }
        }
    }

    /// One attempt: the current generation at the own finalized L1 block, then the store.
    pub(super) async fn try_start(&self) -> Result<Start, Blocked> {
        let finalized =
            within("L1 finalized read", self.opts.l1_timeout, self.l1.finalized_number()).await?;
        let frontier = self.own_anchor(finalized).await?;
        if frontier.inbox.last_checkpoint_hash.is_zero() {
            return Err(Blocked::Wait(format!(
                "the Etna start is not written at the own finalized L1 block {finalized}"
            )));
        }
        let Some(state) = &self.state else { return self.fresh_start(&frontier).await };
        let resume = self.resume(state, &frontier)?;
        // Until a block above s commits, CometBFT may not have bootstrapped, so the trust root is
        // derived and published again. One that stored a block ignores it.
        match state.execution_floor {
            Some(floor)
                if floor.number == state.last_height &&
                    self.el_head().await?.number == floor.number =>
            {
                self.fresh_start(&frontier).await
            }
            _ => Ok(resume),
        }
    }

    /// A store's start: its own generation's, unless own finalized L1 superseded it.
    fn resume(&self, state: &AppState, frontier: &AnchorState) -> Result<Start, Blocked> {
        let current = frontier.inbox.recovery_generation;
        if state.generation < current {
            return Err(refuse(format!(
                "the app store holds generation {}, which generation {current} superseded on own \
                 finalized L1: move the app data directory and CometBFT's data directory aside, \
                 then start again",
                state.generation
            )));
        }
        if state.generation > current {
            if state.recovery.as_ref().is_some_and(|recovery| frontier.number < recovery.l1_number)
            {
                return Err(Blocked::Wait(format!(
                    "own finalized L1 block {} precedes generation {}'s recovery block",
                    frontier.number, state.generation
                )));
            }
            return Err(refuse(format!(
                "the app store holds generation {}, above own finalized L1's generation {current}",
                state.generation
            )));
        }
        match self.store.load_original_genesis() {
            Ok(Some(genesis)) => Ok(Start::Resume(genesis)),
            Ok(None) => Err(refuse("the app store holds a state but no original genesis document")),
            Err(error) => Err(refuse(error.to_string())),
        }
    }

    /// An empty store's start, from the EL head: the generation's start (also under a superseded
    /// chain's blocks), or a landed checkpoint above it.
    async fn fresh_start(&self, frontier: &AnchorState) -> Result<Start, Blocked> {
        let generation = frontier.inbox.recovery_generation;
        let start_slot = inbox::generation_slots(generation)[0];
        let storage = self.prove_inbox(frontier.number, frontier.state_root, &[start_slot]).await?;
        let start = word_u48(storage.get(start_slot).expect("verified slot"), 0);
        let head = self.el_head().await?;
        if head.number < start {
            return Err(refuse(format!(
                "the EL head {} is below generation {generation}'s start {start}: install the EL \
                 at the start or at a landed checkpoint above it",
                head.number
            )));
        }
        let genesis = self.fresh_genesis(generation, start).await?;
        let fixed = verify_original_genesis(&genesis, &self.params).map_err(genesis_blocked)?;
        if fixed.start_height() != start {
            return Err(Blocked::Wait(format!(
                "generation {generation}'s start moved from {start} while it was read"
            )));
        }
        // Above the start, a head of an older generation, or without Etna `extraData` (an Unzen
        // preconf block the switch dropped), is on a superseded chain: InitChain builds on the
        // start and the first commit replaces it.
        let current = decode_extra_data_prefix(&head.extra_data)
            .is_ok_and(|prefix| prefix.generation >= generation);
        if head.number > start && current {
            return self.landed_start(genesis, start, frontier, head).await;
        }
        let block = if head.number == start {
            head
        } else {
            self.required_header(start, start, "the generation's start").await?
        };
        if block.hash_slow() != fixed.start_hash() {
            return Err(refuse(format!(
                "the EL's block {start} is {}, not generation {generation}'s start {}: restore or \
                 roll the EL back to the start",
                block.hash_slow(),
                fixed.start_hash()
            )));
        }
        self.check_state(&block).await?;
        Ok(Start::Genesis(genesis))
    }

    /// The current generation's original genesis document for a store without state of its own:
    /// the copy in the store when there is one, written by an earlier start or placed by the
    /// operator, checked against own finalized L1; otherwise built from own L1 and, for a recovery,
    /// the EL's blocks c − 1 and c, which a recovery genesis document embeds.
    async fn fresh_genesis(&self, generation: u64, start: u64) -> Result<GenesisDoc, Blocked> {
        let path = self.store.original_genesis_path();
        if let Some(genesis) =
            self.store.load_original_genesis().map_err(|e| refuse(e.to_string()))?
        {
            let stored = format!("the genesis document {}", path.display());
            let (fixed, witness) = verified_genesis(&genesis, &self.params)
                .map_err(|error| refuse(format!("{stored} fails: {error}")))?;
            let of = fixed.recovery.as_ref().map_or(0, |recovery| recovery.generation);
            if of != generation {
                return Err(refuse(format!(
                    "{stored} is generation {of}'s, not the current generation {generation}'s: \
                     move it aside"
                )));
            }
            if let Err(reason) = self.check_genesis_on_own_l1(&fixed, &witness).await? {
                return Err(refuse(format!("{stored} fails on own finalized L1: {reason}")));
            }
            return Ok(genesis);
        }
        if generation > 0 {
            let parent = start.saturating_sub(1);
            for number in parent..=start {
                self.required_header(number, parent, "the recovery genesis document")
                    .await
                    .map_err(|blocked| match blocked {
                        Blocked::Refuse(reason) => refuse(format!(
                            "{reason}, or copy this generation's genesis.json from a node that \
                             runs it to {}",
                            path.display()
                        )),
                        wait => wait,
                    })?;
            }
        }
        self.generation_genesis(generation).await
    }

    /// The current generation's original genesis document, built from the own L1 (and, for a
    /// recovery, the EL's blocks at c and c − 1) as `InitChain` verifies it.
    async fn generation_genesis(&self, generation: u64) -> Result<GenesisDoc, Blocked> {
        let l1 = ReadBounded { l1: self.l1.clone(), limit: self.opts.l1_timeout };
        if generation == 0 {
            return build_genesis(&l1, &self.params).await.map_err(genesis_blocked);
        }
        build_recovery_genesis(&l1, self.engine.as_ref(), &self.params, generation)
            .await
            .map_err(recovery_blocked)
    }

    /// The start at the EL head s, which must be a landed checkpoint on the settled chain own
    /// finalized L1 retains, with its parent-linked headers down to the floor. Its landing record
    /// is the trust root.
    async fn landed_start(
        &self,
        genesis: GenesisDoc,
        start: u64,
        frontier: &AnchorState,
        head: Header,
    ) -> Result<Start, Blocked> {
        let generation = frontier.inbox.recovery_generation;
        let (s, latest) = (head.number, frontier.inbox.last_checkpoint_height);
        if s > latest {
            return Err(Blocked::Wait(format!(
                "the EL head {s} is above the latest checkpoint {latest} landed on own finalized L1"
            )));
        }
        let landed = self.landing(frontier, latest, start).await?.ok_or_else(|| {
            refuse(format!("own finalized L1's latest checkpoint {latest} has no landing record"))
        })?;
        if landed.el_hash != frontier.inbox.last_checkpoint_hash {
            return Err(refuse(format!(
                "own finalized L1's landing record at {latest} differs from its latest checkpoint"
            )));
        }
        let off_chain = || {
            refuse(format!(
                "the EL head {s} is not a checkpoint landed on own finalized L1's settled chain: \
                 install the EL from a published snapshot at a landed checkpoint"
            ))
        };
        // Same-generation rollbacks can strand old records: only the parent links from the
        // latest landing count.
        let (mut record, mut height) = (landed, latest);
        while height != s {
            let parent = record.parent_height;
            if parent < s {
                return Err(off_chain());
            }
            let found = self.landing(frontier, parent, start).await?;
            record = match found {
                Some(found) => found,
                None if parent == s => return Err(off_chain()),
                None => {
                    return Err(refuse(format!(
                        "own finalized L1's settled chain has no landing record at {parent}"
                    )));
                }
            };
            height = parent;
        }
        if head.hash_slow() != record.el_hash {
            return Err(refuse(format!(
                "the EL's block {s} is {}, not the landed {}: install the EL from a published \
                 snapshot",
                head.hash_slow(),
                record.el_hash
            )));
        }
        let prefix = decode_extra_data_prefix(&head.extra_data).map_err(|error| {
            refuse(format!("the EL's block {s} has no Etna extraData: {error}"))
        })?;
        let anchor = self.own_anchor(prefix.anchor).await?;
        if prefix.generation != generation ||
            anchor.inbox.recovery_generation != generation ||
            head.parent_beacon_block_root != Some(anchor.state_root)
        {
            return Err(refuse(format!(
                "the EL's block {s} contradicts its own-L1 anchor {}",
                prefix.anchor
            )));
        }
        let (q, q_hash) = (anchor.inbox.last_checkpoint_height, anchor.inbox.last_checkpoint_hash);
        // q may sit one below the installed range (q = s - U): its child's parentHash proves it.
        let floor = header_floor(start, s, self.params.unsettled_limit).min(q + 1).min(s);
        let mut found =
            (q == s && q_hash == record.el_hash) || (q + 1 == s && head.parent_hash == q_hash);
        let mut child = head.clone();
        let mut grandparent_timestamp = None;
        for number in (floor..s).rev() {
            let header =
                self.required_header(number, floor, "a start at a landed checkpoint").await?;
            if header.hash_slow() != child.parent_hash {
                return Err(refuse(format!(
                    "the EL's block {number} is not the parent of its block {}: install the EL \
                     from a published snapshot",
                    number + 1
                )));
            }
            found |= (number == q && header.hash_slow() == q_hash) ||
                (number == q + 1 && header.parent_hash == q_hash);
            grandparent_timestamp.get_or_insert(header.timestamp);
            child = header;
        }
        if !found {
            return Err(refuse(format!(
                "the checkpoint {q} that block {s}'s anchor proves is not on the EL's chain"
            )));
        }
        self.check_state(&head).await?;
        let trust = TrustRoot { height: s, hash: record.comet_hash, app_hash: record.el_hash };
        let grandparent_timestamp = grandparent_timestamp.expect("the floor is below s > start");
        let parent = parent_info(&head, record.el_hash, grandparent_timestamp);
        Ok(Start::Landed { genesis, trust, anchor: Box::new(anchor), parent: Box::new(parent) })
    }

    /// The slot 257 record of `height` proven at the frontier, if it is a landing of the
    /// current generation, which starts at `start`.
    async fn landing(
        &self,
        frontier: &AnchorState,
        height: u64,
        start: u64,
    ) -> Result<Option<inbox::LandingRecord>, Blocked> {
        let slots = inbox::landing_record_slots(height);
        let storage = self.prove_inbox(frontier.number, frontier.state_root, &slots).await?;
        let record = inbox::LandingRecord::decode(
            slots.map(|slot| storage.get(slot).expect("verified slot")),
        );
        Ok(record.filter(|record| {
            height > start &&
                record.valid_at(height, start) &&
                record.generation == frontier.inbox.recovery_generation
        }))
    }

    /// The EL's head.
    async fn el_head(&self) -> Result<Header, Blocked> {
        within("EL head read", self.opts.engine_timeout, self.engine.latest_header())
            .await?
            .ok_or_else(|| refuse("the execution engine reports no head: install the EL first"))
    }

    /// The EL's canonical header at `number`, which `what` needs from `floor` on.
    async fn required_header(
        &self,
        number: u64,
        floor: u64,
        what: &str,
    ) -> Result<Header, Blocked> {
        let read = self.engine.header_by_number(number);
        within("EL header read", self.opts.engine_timeout, read).await?.ok_or_else(|| {
            refuse(format!(
                "the execution engine lacks block {number}; {what} needs its blocks from {floor}: \
                 install the EL with a header manifest that starts at or below {floor}"
            ))
        })
    }

    /// Refuses unless the EL holds the state at `head`.
    async fn check_state(&self, head: &Header) -> Result<(), Blocked> {
        let read = self.engine.historical_state_available(head.hash_slow());
        if within("EL state read", self.opts.engine_timeout, read).await? {
            return Ok(());
        }
        Err(refuse(format!("the execution engine lacks the state at its block {}", head.number)))
    }
}
