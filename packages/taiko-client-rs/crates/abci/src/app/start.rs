//! The start decision: before the ABCI socket opens, the own finalized L1, the local EL and the
//! store decide where this node starts. [`App::open`] installs the state of a start below a landed
//! checkpoint, then publishes the CometBFT genesis document, and for such a start the trust root
//! CometBFT bootstraps its stores from, for its Comet launcher.
//!
//! A local install that cannot start the current generation is refused with what the operator
//! must do, and so is own-L1 or EL data that fails its checks before the publication; nothing is
//! moved or deleted, and no fatal evidence is recorded. Own-L1 input that is missing or not final
//! yet is waited for.

use alloy_consensus::Header;
use alloy_primitives::B256;
use tracing::info;

use super::{
    AbciError, App, AppOptions, ErrorClass, classify, finalize::Backoff, init::parent_info, within,
};
use crate::{
    config::ChainParams,
    engine::Engine,
    generation::{GenerationStart, read_generation_start},
    genesis::{GenesisDoc, GenesisError},
    l1::{L1Source, ReadBounded, layout::inbox},
    rules::decode_extra_data_prefix,
    store::{AppState, Store, StoreError, TrustRoot},
    types::{AnchorState, ParentInfo},
};

/// The file of the published genesis document, under [`Store::start_dir`].
pub const GENESIS_FILE: &str = "genesis.json";

/// The file of the published trust root, under [`Store::start_dir`]; only a start below a landed
/// checkpoint has one.
pub const TRUST_ROOT_FILE: &str = "bootstrap.json";

/// How far below a landed checkpoint s a node starts. CometBFT's state after b takes the headers
/// b, b + 1 and b + 2, and a chain that halted at s has none above it.
const START_DEPTH: u64 = 2;

/// What the operator does with the stores of a superseded generation.
pub(super) const SET_STORES_ASIDE: &str =
    "move the app data directory and CometBFT's data directory aside, then start again";

/// Where this node starts.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Start {
    /// The store holds the current generation's state: CometBFT resumes from its own data.
    Resume {
        /// The generation's stored genesis document.
        genesis: Box<GenesisDoc>,
        /// The trust root the store started from, until it commits a block: CometBFT may not have
        /// bootstrapped before that. One that stored a block ignores it.
        trust: Option<TrustRoot>,
    },
    /// The store is empty and the EL head is a landed checkpoint: the app and CometBFT start
    /// [`START_DEPTH`] below it, at `trust`, and CometBFT block-syncs from the next height.
    Landed {
        /// The current generation's start.
        start: Box<GenerationStart>,
        /// Where the node starts.
        trust: TrustRoot,
        /// The own-L1 anchor of the block there.
        anchor: Box<AnchorState>,
        /// That block as the parent of the next one.
        parent: Box<ParentInfo>,
    },
    /// The store is empty and no checkpoint has landed more than [`START_DEPTH`] above the
    /// generation's start: CometBFT starts from genesis.
    Genesis(Box<GenerationStart>),
}

/// Why the node does not start.
#[derive(Debug, thiserror::Error)]
pub enum StartError {
    /// The local store or EL cannot start the current generation, or own-L1 or EL data fails its
    /// checks; the value says why.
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
            Self::Resume { genesis, .. } => genesis,
            Self::Genesis(start) | Self::Landed { start, .. } => &start.doc,
        }
    }

    /// The trust root, if CometBFT starts from one.
    pub fn trust_root(&self) -> Option<TrustRoot> {
        match self {
            Self::Landed { trust, .. } => Some(*trust),
            Self::Resume { trust, .. } => *trust,
            Self::Genesis(_) => None,
        }
    }

    /// Replaces the start published in `store` with this one: the genesis document's exact
    /// `genesis.json` bytes and the trust root, if any.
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
            ErrorClass::Contradiction | ErrorClass::Other => Self::Refuse(refusal(error)),
        }
    }
}

/// The reason to refuse the start on `error`, which is no safety halt before the publication.
fn refusal(error: AbciError) -> String {
    match error {
        AbciError::SafetyHalt(reason) => reason,
        error => error.to_string(),
    }
}

/// A refusal for `reason`.
fn refuse(reason: impl Into<String>) -> Blocked {
    Blocked::Refuse(reason.into())
}

/// Whether the start waits out `error` or is refused.
fn genesis_blocked(error: GenesisError) -> Blocked {
    match error {
        GenesisError::StartNotWritten | GenesisError::FallbackKeysUnavailable { .. } => {
            Blocked::Wait(error.to_string())
        }
        GenesisError::L1(error) if !error.is_integrity_failure() => {
            Blocked::Wait(error.to_string())
        }
        error => refuse(error.to_string()),
    }
}

/// The oldest EL header the next block's BLOCKHASH context and the unsettled-depth ancestry fence
/// need below the head `height` of a generation that starts at `start`.
pub(super) fn header_floor(start: u64, height: u64, unsettled_limit: u64) -> u64 {
    height
        .saturating_sub(255)
        .min(start.max(height.saturating_sub(unsettled_limit.saturating_sub(1))))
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
            Start::Landed { start, trust, anchor, parent } => {
                app.install_landed(start, *trust, anchor, parent).await
            }
            Start::Genesis(start) => app.install_start(start).await,
            Start::Resume { .. } => Ok(()),
        }
        .map_err(|error| StartError::Refused(refusal(error)))?;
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

    /// One attempt: the EL's capabilities, the current generation at the own finalized L1 block,
    /// then the store.
    pub(super) async fn try_start(&self) -> Result<Start, Blocked> {
        self.engine.check_capabilities().await.map_err(AbciError::Engine)?;
        let finalized =
            within("L1 finalized read", self.opts.l1_timeout, self.l1.finalized_number()).await?;
        let frontier = self.own_anchor(finalized).await?;
        if frontier.inbox.last_checkpoint_hash.is_zero() {
            let inbox = self.params.inbox;
            return Err(match &self.state {
                Some(state) if finalized >= state.genesis.l1_0 => refuse(format!(
                    "the app store's chain started at L1 block {}, but Inbox {inbox} has no Etna \
                     start at the own finalized L1 block {finalized}: check the L1 endpoint and \
                     the Inbox address",
                    state.genesis.l1_0
                )),
                _ => Blocked::Wait(format!(
                    "the Etna start is not written in Inbox {inbox} at the own finalized L1 block \
                     {finalized}"
                )),
            });
        }
        match &self.state {
            Some(state) => self.resume(state, &frontier),
            None => self.fresh_start(&frontier).await,
        }
    }

    /// A store's start: its own generation's, unless own finalized L1 superseded it.
    fn resume(&self, state: &AppState, frontier: &AnchorState) -> Result<Start, Blocked> {
        let current = frontier.inbox.recovery_generation;
        if state.generation < current {
            return Err(refuse(format!(
                "the app store holds generation {}, which generation {current} superseded on own \
                 finalized L1: {SET_STORES_ASIDE}",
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
            Ok(Some(genesis)) => Ok(Start::Resume {
                genesis: Box::new(genesis),
                trust: state.trust_root.filter(|root| root.height == state.last_height),
            }),
            Ok(None) => Err(refuse("the app store holds a state but no original genesis document")),
            Err(error) => Err(refuse(error.to_string())),
        }
    }

    /// An empty store's start: below the landed checkpoint that the EL head is at, or else below
    /// the latest one, once the EL has synced to it. It is the generation's start (also under a
    /// superseded chain's blocks) only while no checkpoint has landed more than [`START_DEPTH`]
    /// above that, so a replay from genesis to the latest checkpoint stays that short.
    async fn fresh_start(&self, frontier: &AnchorState) -> Result<Start, Blocked> {
        let generation = frontier.inbox.recovery_generation;
        let fixed = self.generation_start(frontier).await?;
        let start = fixed.start_height();
        let head = self.el_head().await?;
        // Above the start, a head of an older generation, or without Etna `extraData` (an Unzen
        // preconf block the switch dropped), is on a superseded chain: InitChain builds on the
        // start and the first commit replaces it.
        let current = decode_extra_data_prefix(&head.extra_data)
            .is_ok_and(|prefix| prefix.generation >= generation);
        let (latest, hash) =
            (frontier.inbox.last_checkpoint_height, frontier.inbox.last_checkpoint_hash);
        let lowest = latest.min(start + START_DEPTH + 1);
        if head.number > start && head.number >= lowest && current {
            return self.landed_start(fixed, frontier, head).await;
        }
        if head.number < start || latest > start {
            return Err(self.sync_el(latest, hash, head.number).await);
        }
        self.genesis_start(fixed).await
    }

    /// The start from genesis on the EL's block at the generation's start.
    async fn genesis_start(&self, fixed: GenerationStart) -> Result<Start, Blocked> {
        let start = fixed.start_height();
        let block = self.required_header(start, start, "the generation's start").await?;
        if block.hash_slow() != fixed.start_hash() {
            return Err(refuse(format!(
                "the EL's block {start} is {}, not generation {}'s start {}: restore or roll the \
                 EL back to the start",
                block.hash_slow(),
                fixed.anchor.inbox.recovery_generation,
                fixed.start_hash()
            )));
        }
        self.check_state(&block).await?;
        Ok(Start::Genesis(Box::new(fixed)))
    }

    /// The start of the generation current at `frontier`.
    pub(super) async fn generation_start(
        &self,
        frontier: &AnchorState,
    ) -> Result<GenerationStart, Blocked> {
        let l1 = ReadBounded { l1: self.l1.clone(), limit: self.opts.list_read_timeout() };
        read_generation_start(&l1, &self.params, frontier).await.map_err(genesis_blocked)
    }

    /// The start below the EL head s, which must be a landed checkpoint on the settled chain own
    /// finalized L1 retains, with its parent-linked headers down to the floor. Its landing record
    /// authenticates the block the node starts at.
    async fn landed_start(
        &self,
        fixed: GenerationStart,
        frontier: &AnchorState,
        head: Header,
    ) -> Result<Start, Blocked> {
        let start = fixed.start_height();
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
        // Same-generation rollbacks can strand old records: only the parent links from the
        // latest landing count.
        let (mut record, mut height) = (landed, latest);
        while height != s {
            let parent = record.parent_height;
            if parent < s {
                return Err(self.sync_el(latest, landed.el_hash, s).await);
            }
            let found = self.landing(frontier, parent, start).await?;
            record = match found {
                Some(found) => found,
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
        if s <= start + START_DEPTH {
            return self.genesis_start(fixed).await;
        }
        let b = s - START_DEPTH;
        let mut base = head;
        while base.number > b {
            base = self.parent_of(&base, b).await?;
        }
        let prefix = decode_extra_data_prefix(&base.extra_data).map_err(|error| {
            refuse(format!("the EL's block {b} has no Etna extraData: {error}"))
        })?;
        let anchor = self.own_anchor(prefix.anchor).await?;
        if prefix.generation != generation ||
            anchor.inbox.recovery_generation != generation ||
            base.parent_beacon_block_root != Some(anchor.state_root)
        {
            return Err(refuse(format!(
                "the EL's block {b} contradicts its own-L1 anchor {}",
                prefix.anchor
            )));
        }
        let (q, q_hash) = (anchor.inbox.last_checkpoint_height, anchor.inbox.last_checkpoint_hash);
        // q may sit one below the installed range (q = b - U): its child's parentHash proves it.
        let proves_q = |header: &Header| {
            (header.number == q && header.hash_slow() == q_hash) ||
                (header.number == q + 1 && header.parent_hash == q_hash)
        };
        let floor = header_floor(start, b, self.params.unsettled_limit).min(q + 1).min(b);
        let mut found = proves_q(&base);
        let mut child = base.clone();
        let mut grandparent_timestamp = None;
        while child.number > floor {
            child = self.parent_of(&child, floor).await?;
            found |= proves_q(&child);
            grandparent_timestamp.get_or_insert(child.timestamp);
        }
        if !found {
            return Err(refuse(format!(
                "the checkpoint {q} that block {b}'s anchor proves is not on the EL's chain"
            )));
        }
        self.check_state(&base).await?;
        let trust = TrustRoot {
            height: b,
            app_hash: base.hash_slow(),
            trust_height: s,
            trust_hash: record.comet_hash,
        };
        let grandparent_timestamp = grandparent_timestamp.expect("the floor is below b > start");
        let parent = parent_info(&base, trust.app_hash, grandparent_timestamp);
        Ok(Start::Landed {
            start: Box::new(fixed),
            trust,
            anchor: Box::new(anchor),
            parent: Box::new(parent),
        })
    }

    /// The EL's canonical parent of its block `child`, for a landed start that needs the EL's
    /// blocks from `floor` on.
    async fn parent_of(&self, child: &Header, floor: u64) -> Result<Header, Blocked> {
        let number = child.number - 1;
        let header =
            self.required_header(number, floor, "a start below a landed checkpoint").await?;
        if header.hash_slow() != child.parent_hash {
            return Err(refuse(format!(
                "the EL's block {number} is not the parent of its block {}: install the EL from a \
                 published snapshot",
                child.number
            )));
        }
        Ok(header)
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

    /// Points the EL, whose head is `head`, at the settled block `hash` at `number`.
    async fn sync_el(&self, number: u64, hash: B256, head: u64) -> Blocked {
        match self.sync_el_to(number, hash).await {
            Ok(()) => Blocked::Wait(format!(
                "the EL, at block {head}, syncs to block {number} from its peers"
            )),
            Err(error) => error.into(),
        }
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
                 use an EL that kept them"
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
