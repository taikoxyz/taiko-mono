//! The persisted app state and its atomic file store.
//!
//! `Commit` saves [`AppState`] by write, fsync, rename and directory fsync, so a crash leaves the
//! old or the new state. Per-height records live in [`SegmentLog`]s pruned below the anchor's
//! checkpoint.

use std::{
    collections::BTreeMap,
    fmt,
    fs::{self, File},
    io::{self, Write},
    path::{Path, PathBuf},
};

use alloy_primitives::{Address, B256, U256};
use serde::{Deserialize, Serialize, de::DeserializeOwned};

use crate::{
    committee::{SignerSource, Unusable},
    fallback::FallbackKeys,
    genesis::GenesisDoc,
    key::ConsensusKey,
    recovery::RecoveryStart,
    types::{AnchorState, GenesisRecord, ParentInfo},
};

/// Checksummed execution payloads retained for local EL crash recovery.
mod execution;
/// Append-only per-kind segment logs of the per-height records.
mod segments;

#[cfg(test)]
pub(crate) use segments::SEGMENT_HEIGHTS;
pub(crate) use segments::SegmentLog;

/// File name of the persisted state inside the data directory.
pub const STATE_FILE: &str = "abci-state.json";

/// File name [`Store::save`] writes before renaming it to [`STATE_FILE`]; a leftover one is an
/// interrupted save and is discarded by [`Store::load`].
pub const TMP_FILE: &str = "abci-state.json.tmp";

/// File name of a recovery generation's immutable bootstrap evidence.
const RECOVERY_BOOTSTRAP_FILE: &str = "recovery-bootstrap.json";

/// File name of the generation's immutable original genesis document.
const ORIGINAL_GENESIS_FILE: &str = "original-genesis.json";

/// The directory under the store where `taiko-client abci` publishes its CometBFT start
/// ([`crate::app::start`]) for the Comet launcher.
pub const START_DIR: &str = "comet";

/// The one [`AppState`] schema; a state file of any other schema is refused, never migrated.
pub const STATE_SCHEMA_VERSION: u32 = 28;

/// The app's committed state, persisted at every `Commit`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AppState {
    /// Always [`STATE_SCHEMA_VERSION`].
    pub schema_version: u32,
    /// Mandatory consensus format marker.
    pub app_version: u64,
    /// The 48-byte CometBFT deployment-domain chain ID.
    pub chain_id: String,
    /// Recovery generation authenticated in the deployment domain.
    pub generation: u64,
    /// The authenticated recovery boundary: `None` exactly at generation zero. Required:
    /// `deserialize_with` stops serde from reading a missing key as `None`.
    #[serde(deserialize_with = "Option::deserialize")]
    pub recovery: Option<RecoveryStart>,
    /// The landed checkpoint s this store starts at; `None` for a store started by `InitChain`.
    /// Required, like `recovery`.
    #[serde(deserialize_with = "Option::deserialize")]
    pub execution_floor: Option<ExecutionFloor>,
    /// Inbox account authenticated at genesis, so a restart cannot switch contracts.
    pub inbox: Address,
    /// The Etna genesis record verified at `InitChain`.
    pub genesis: GenesisRecord,
    /// The generation's maximum anchor age in seconds, from its generation record
    /// ([`RecoveryStart::max_anchor_age`]).
    pub max_anchor_age: u64,
    /// Logical EL boundary (== `parent.number`); before the first generation commit, the
    /// boundary preceding the generation's first block.
    pub last_height: u64,
    /// Exact new-generation Comet block ID; zero before the first generation commit.
    pub last_comet_hash: B256,
    /// Summary of the last committed L2 block, the parent of the next height.
    pub parent: ParentInfo,
    /// The L1 anchor of the last committed block and the Inbox facts proven at it.
    pub anchor: AnchorState,
    /// CometBFT's `NextValidators` after `last_height`: the keys and powers that sign
    /// `last_height + 2`, which the next block's validator updates change.
    pub next_validators: Vec<(ConsensusKey, u64)>,
    /// Where the sets that sign `last_height + 1` and `last_height + 2` come from. Node-local,
    /// outside the app hash.
    pub signers: Signers,
    /// The fallback key lists the node holds, keyed by hash: at most the anchor-proven list and
    /// a recovery start's. Node-local cache, outside the app hash.
    pub fallback_keys: BTreeMap<B256, FallbackKeys>,
}

/// Where the sets that sign the two heights after the committed one come from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Signers {
    /// The set that signs `last_height + 1`; `None` at the landed checkpoint a store starts at,
    /// where the node lacks the post-state that decided it.
    #[serde(deserialize_with = "Option::deserialize")]
    pub next: Option<SignerStatus>,
    /// The set that signs `last_height + 2`, [`AppState::next_validators`].
    pub after: SignerStatus,
}

impl Signers {
    /// A generation's start: its generation record's fallback keys `keys` sign its first two
    /// blocks.
    pub fn start(keys: &FallbackKeys) -> Self {
        let start = SignerStatus::start(keys);
        Self { next: Some(start), after: start }
    }
}

/// Where one signing set comes from: the candidate snapshot or the fallback key list. Facts a set
/// lacks are `None` (`null` in JSON); every field is required.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignerStatus {
    /// Whether the candidate or the fallback key list signs.
    pub source: SignerSource,
    /// Why the fallback key list signs; `None` when the candidate signs.
    #[serde(deserialize_with = "Option::deserialize")]
    pub fallback_reason: Option<FallbackReason>,
    /// The candidate's `snapshotHeight` H when it signs; decided at H for H + 2.
    #[serde(deserialize_with = "Option::deserialize")]
    pub snapshot_height: Option<u64>,
    /// The candidate's stored `snapshotTotalStake`, read whether or not it signs; `None` when no
    /// snapshot was read (start, `MinTotalStakeMax`).
    #[serde(deserialize_with = "Option::deserialize")]
    pub total_stake: Option<U256>,
    /// The `minTotalStake` the deciding block's anchor proves; `None` at a generation's start.
    #[serde(deserialize_with = "Option::deserialize")]
    pub min_total_stake: Option<U256>,
    /// The hash of the fallback key list that signs, each key at power 1.
    #[serde(deserialize_with = "Option::deserialize")]
    pub fallback_keys_hash: Option<B256>,
    /// How many keys sign.
    pub size: usize,
}

impl SignerStatus {
    /// One of a generation's first two sets: its generation record's fallback key list `keys`.
    pub fn start(keys: &FallbackKeys) -> Self {
        Self {
            source: SignerSource::Fallback,
            fallback_reason: Some(FallbackReason::GenerationStart),
            snapshot_height: None,
            total_stake: None,
            min_total_stake: None,
            fallback_keys_hash: Some(keys.hash()),
            size: keys.keys().len(),
        }
    }

    /// The usable candidate snapshot of `snapshot_height`.
    pub fn candidate(
        snapshot_height: u64,
        total_stake: U256,
        min_total_stake: U256,
        size: usize,
    ) -> Self {
        Self {
            source: SignerSource::Candidate,
            fallback_reason: None,
            snapshot_height: Some(snapshot_height),
            total_stake: Some(total_stake),
            min_total_stake: Some(min_total_stake),
            fallback_keys_hash: None,
            size,
        }
    }

    /// The fallback key list `keys`, signing because the minimum total stake is `2^256 − 1`; the
    /// snapshot is not read, so no total stake is recorded.
    pub fn min_total_stake_max(keys: &FallbackKeys) -> Self {
        Self {
            fallback_reason: Some(FallbackReason::MinTotalStakeMax),
            min_total_stake: Some(U256::MAX),
            ..Self::start(keys)
        }
    }

    /// The fallback key list `keys`, signing because the candidate is unusable for `cause`.
    pub fn fallback(
        keys: &FallbackKeys,
        cause: Unusable,
        total_stake: U256,
        min_total_stake: U256,
    ) -> Self {
        Self {
            fallback_reason: Some(cause.into()),
            total_stake: Some(total_stake),
            min_total_stake: Some(min_total_stake),
            ..Self::start(keys)
        }
    }
}

/// Why the fallback key list signs a set.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FallbackReason {
    /// The set signs one of a generation's first two blocks.
    GenerationStart,
    /// The minimum total stake is `2^256 − 1` ([`Unusable::MinTotalStakeMax`]).
    MinTotalStakeMax,
    /// The deciding block's own block-start call did not write the snapshot
    /// ([`Unusable::StaleSnapshot`]).
    StaleSnapshot,
    /// The candidate's total stake is below the minimum ([`Unusable::BelowMinTotalStake`]).
    BelowMinTotalStake,
    /// The candidate's records form no valid set ([`Unusable::InvalidSet`]).
    InvalidSet,
}

impl FallbackReason {
    /// Every reason, in declaration order.
    pub const ALL: [Self; 5] = [
        Self::GenerationStart,
        Self::MinTotalStakeMax,
        Self::StaleSnapshot,
        Self::BelowMinTotalStake,
        Self::InvalidSet,
    ];

    /// The reason's name, as JSON writes it and metrics label it.
    pub const fn label(self) -> &'static str {
        match self {
            Self::GenerationStart => "generation_start",
            Self::MinTotalStakeMax => "min_total_stake_max",
            Self::StaleSnapshot => "stale_snapshot",
            Self::BelowMinTotalStake => "below_min_total_stake",
            Self::InvalidSet => "invalid_set",
        }
    }
}

impl From<Unusable> for FallbackReason {
    fn from(cause: Unusable) -> Self {
        match cause {
            Unusable::MinTotalStakeMax => Self::MinTotalStakeMax,
            Unusable::StaleSnapshot => Self::StaleSnapshot,
            Unusable::BelowMinTotalStake => Self::BelowMinTotalStake,
            Unusable::InvalidSet => Self::InvalidSet,
        }
    }
}

/// The oldest EL block a store that starts at a landed checkpoint holds with its state.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExecutionFloor {
    /// The checkpoint's height s.
    pub number: u64,
    /// The EL block hash at height s.
    pub hash: B256,
}

impl AppState {
    /// The fixed global L2 boundary preceding this generation's first block.
    pub fn start_height(&self) -> u64 {
        self.recovery.as_ref().map_or(self.genesis.genesis_height, |recovery| recovery.height)
    }

    /// The lowest height whose Comet block ID checkpoint trust may still read: the committed
    /// anchor's checkpoint.
    pub fn comet_history_floor(&self) -> u64 {
        self.anchor.inbox.last_checkpoint_height
    }

    /// Whether this generation has actually committed a new Comet block after its start.
    pub fn has_generation_commit(&self) -> bool {
        self.last_height > self.start_height()
    }

    /// Earliest L1 anchor/snapshot allowed for a block in this generation.
    pub fn anchor_floor(&self) -> u64 {
        self.recovery.as_ref().map_or(self.genesis.l1_0, |recovery| recovery.l1_number)
    }
}

/// Why the state could not be loaded or saved.
#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    /// A filesystem operation failed.
    #[error("cannot {op} {}: {source}", path.display())]
    Io {
        /// The operation, e.g. `"read"` or `"rename"`.
        op: &'static str,
        /// The file or directory it acted on.
        path: PathBuf,
        /// The underlying I/O error.
        #[source]
        source: io::Error,
    },
    /// The state file exists but is not a valid [`AppState`] JSON document.
    #[error("corrupt state file {}: {source}", path.display())]
    Corrupt {
        /// The state file.
        path: PathBuf,
        /// The JSON decoding error.
        #[source]
        source: serde_json::Error,
    },
    /// Replaying a committed height produced a different Comet block ID.
    #[error("conflicting durable Comet block hash at height {0}")]
    CometConflict(u64),
    /// A committed Comet block ID record does not load; never read as absence.
    #[error("corrupt durable Comet block hash at height {height}: {reason}")]
    CometCorrupt {
        /// The height of the record.
        height: u64,
        /// Why it does not load.
        reason: String,
    },
    /// Replaying a finalized height produced a different execution block.
    #[error("conflicting durable execution block at height {0}")]
    ExecutionConflict(u64),
    /// A segment log holds damage past which nothing can be framed; it is never appended to,
    /// truncated or re-framed there.
    #[error("damaged segment {} from byte {offset}", path.display())]
    SegmentDamaged {
        /// The segment file.
        path: PathBuf,
        /// Where the damage starts.
        offset: u64,
    },
    /// An immutable bootstrap record (the recovery bootstrap or the original genesis document)
    /// already exists with different contents.
    #[error("conflicting immutable bootstrap record")]
    BootstrapConflict,
    /// The state could not be serialized to JSON.
    #[error("cannot serialize the app state: {0}")]
    Encode(#[source] serde_json::Error),
}

/// A per-height record as the store finds it on disk.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Record<T> {
    /// No record exists at that height.
    Missing,
    /// A record, or one a derived value needs, does not load. Missing data, never a
    /// contradiction.
    Corrupt(String),
    /// A well-formed record of that height.
    Valid(T),
}

impl Record<Vec<u8>> {
    /// The record with its body decoded by `decode`; a failure is [`Record::Corrupt`] naming it.
    fn decode<T, E: fmt::Display>(self, decode: impl FnOnce(&[u8]) -> Result<T, E>) -> Record<T> {
        match self {
            Record::Valid(body) => match decode(&body) {
                Ok(value) => Record::Valid(value),
                Err(error) => Record::Corrupt(error.to_string()),
            },
            Record::Missing => Record::Missing,
            Record::Corrupt(reason) => Record::Corrupt(reason),
        }
    }
}

/// Decode one exact durable image of the single [`AppState`] schema, with no migration.
pub(crate) fn decode_journal(bytes: &[u8], path: &Path) -> Result<AppState, StoreError> {
    serde_json::from_slice(bytes)
        .map_err(|source| StoreError::Corrupt { path: path.to_owned(), source })
}

/// Atomic JSON file store for [`AppState`] in one data directory.
#[derive(Clone, Debug)]
pub struct Store {
    /// The data directory holding [`STATE_FILE`]; created on the first save.
    dir: PathBuf,
    /// Whether saves fsync the file and its directory. Only [`Store::volatile`] clears it.
    durable: bool,
}

impl Store {
    /// A store over `dir`. Touches nothing on disk.
    pub fn new(dir: PathBuf) -> Self {
        Self { dir, durable: true }
    }

    /// A store that saves without fsyncing, for unit tests that do not test durability.
    #[cfg(test)]
    pub(crate) fn volatile(dir: PathBuf) -> Self {
        Self { dir, durable: false }
    }

    /// Directory for node-local sidecars and private checkpoint control.
    pub fn directory(&self) -> &Path {
        &self.dir
    }

    /// Where the CometBFT start is published: [`START_DIR`] under the store.
    pub fn start_dir(&self) -> PathBuf {
        self.dir.join(START_DIR)
    }

    /// Removes the published start, so a launcher waits for this process's decision. Like a
    /// replacement, it renames the directory away before deleting it: a published directory is
    /// never changed in place.
    pub fn withdraw_start(&self) -> Result<(), StoreError> {
        let (path, old) = (self.start_dir(), self.dir.join(format!("{START_DIR}.old")));
        remove_dir(&old)?;
        match fs::rename(&path, &old) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(source) => return Err(io_err("rename", &path, source)),
        }
        if self.durable {
            sync_dir(&self.dir)?;
        }
        remove_dir(&old)
    }

    /// Replaces the published start with exactly `files` (name, bytes) in one rename, so a reader
    /// that opens the directory, reads it and finds it still published read one start's files.
    pub(crate) fn publish_start(&self, files: &[(&str, Vec<u8>)]) -> Result<(), StoreError> {
        let (path, staged) = (self.start_dir(), self.dir.join(format!("{START_DIR}.new")));
        fs::create_dir_all(&self.dir).map_err(|source| io_err("create", &self.dir, source))?;
        remove_dir(&staged)?;
        fs::create_dir(&staged).map_err(|source| io_err("create", &staged, source))?;
        for (name, bytes) in files {
            let file = staged.join(name);
            let mut out = File::create(&file).map_err(|source| io_err("create", &file, source))?;
            out.write_all(bytes).map_err(|source| io_err("write", &file, source))?;
            if self.durable {
                out.sync_all().map_err(|source| io_err("fsync", &file, source))?;
            }
        }
        if self.durable {
            sync_dir(&staged)?;
        }
        self.withdraw_start()?;
        fs::rename(&staged, &path).map_err(|source| io_err("rename", &staged, source))?;
        if self.durable {
            sync_dir(&self.dir)?;
        }
        Ok(())
    }

    /// Loads the persisted state, or `Ok(None)` when none was ever saved. A leftover
    /// [`TMP_FILE`] is removed first.
    pub fn load(&self) -> Result<Option<AppState>, StoreError> {
        let tmp = self.dir.join(TMP_FILE);
        match fs::remove_file(&tmp) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(source) => return Err(StoreError::Io { op: "remove", path: tmp, source }),
        }

        let path = self.dir.join(STATE_FILE);
        let bytes = match fs::read(&path) {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(source) => return Err(StoreError::Io { op: "read", path, source }),
        };
        let state = decode_journal(&bytes, &path)?;
        Ok(Some(state))
    }

    /// The segment log of the committed Comet block IDs: `comet-hash-<f>.log`.
    pub(crate) fn comet_hashes(&self) -> SegmentLog {
        self.log("comet-hash", StoreError::CometConflict)
    }

    /// The segment log of `kind` in the data directory, whose appends meet another body at a
    /// height with `conflict`.
    fn log(&self, kind: &'static str, conflict: fn(u64) -> StoreError) -> SegmentLog {
        SegmentLog::new(self.dir.clone(), kind, self.durable, conflict)
    }

    /// Reads committed Comet history. Absence keeps checkpoint trust closed; entries above the
    /// committed height are never evidence of a commit; a bad record is an error, never absence.
    pub fn load_comet_hash(&self, height: u64) -> Result<Option<B256>, StoreError> {
        let corrupt = |reason| StoreError::CometCorrupt { height, reason };
        match self.comet_hashes().read(height)? {
            Record::Missing => Ok(None),
            Record::Valid(body) => B256::try_from(body.as_slice())
                .map(Some)
                .map_err(|_| corrupt(format!("it holds {} bytes", body.len()))),
            Record::Corrupt(reason) => Err(corrupt(reason)),
        }
    }

    /// Durably records one immutable Comet block ID before publishing its committed AppState:
    /// an equal record succeeds unchanged, another is [`StoreError::CometConflict`].
    pub fn save_comet_hash(&self, height: u64, hash: B256) -> Result<(), StoreError> {
        self.comet_hashes().append(height, hash.as_slice())
    }

    /// Deletes the Comet block ID segments wholly below `floor` and returns how many files it
    /// removed ([`SegmentLog::prune_below`]).
    pub fn prune_comet_hashes(&self, floor: u64) -> Result<usize, StoreError> {
        self.comet_hashes().prune_below(floor)
    }

    /// Reads sticky fatal evidence. Its presence requires explicit operator repair before restart.
    pub(crate) fn fatal_evidence(&self) -> Result<Option<String>, StoreError> {
        let path = self.dir.join("fatal-evidence.txt");
        match fs::read(&path) {
            Ok(bytes) => Ok(Some(String::from_utf8_lossy(&bytes).into_owned())),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(source) => Err(StoreError::Io { op: "read", path, source }),
        }
    }

    /// Durably retains the first fatal observation without rewriting earlier evidence.
    pub(crate) fn record_fatal(&self, reason: &str) -> Result<(), StoreError> {
        if self.fatal_evidence()?.is_none() {
            self.save_bytes(reason.as_bytes(), "fatal-evidence.txt", "fatal-evidence.tmp")?;
        }
        Ok(())
    }

    /// Loads immutable bootstrap evidence; absence is never permission to reconstruct a saved
    /// recovery.
    pub(crate) fn load_recovery_bootstrap(
        &self,
    ) -> Result<Option<crate::recovery::RecoveryBootstrap>, StoreError> {
        self.load_json(RECOVERY_BOOTSTRAP_FILE)
    }

    /// Saves authenticated bootstrap evidence before AppState, refusing conflicting retries.
    pub fn save_recovery_bootstrap(
        &self,
        bootstrap: &crate::recovery::RecoveryBootstrap,
    ) -> Result<(), StoreError> {
        self.save_immutable_json(bootstrap, RECOVERY_BOOTSTRAP_FILE)
    }

    /// The file of the generation's original genesis document, which every start writes and an
    /// operator may place in an empty store ([`crate::app::start`]).
    pub fn original_genesis_path(&self) -> PathBuf {
        self.dir.join(ORIGINAL_GENESIS_FILE)
    }

    /// Loads the generation's original genesis document.
    pub(crate) fn load_original_genesis(&self) -> Result<Option<GenesisDoc>, StoreError> {
        self.load_json(ORIGINAL_GENESIS_FILE)
    }

    /// Saves the verified original genesis document before AppState, refusing another one.
    pub(crate) fn save_original_genesis(&self, doc: &GenesisDoc) -> Result<(), StoreError> {
        self.save_immutable_json(doc, ORIGINAL_GENESIS_FILE)
    }

    /// Reads the JSON file `name`; a missing file is `None`.
    fn load_json<T: DeserializeOwned>(&self, name: &str) -> Result<Option<T>, StoreError> {
        let path = self.dir.join(name);
        match fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes)
                .map(Some)
                .map_err(|source| StoreError::Corrupt { path, source }),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(source) => Err(StoreError::Io { op: "read", path, source }),
        }
    }

    /// Writes `value` as the JSON file `name` once: an equal file succeeds, another conflicts.
    fn save_immutable_json<T: Serialize + DeserializeOwned + PartialEq>(
        &self,
        value: &T,
        name: &str,
    ) -> Result<(), StoreError> {
        if let Some(existing) = self.load_json::<T>(name)? {
            return if existing == *value { Ok(()) } else { Err(StoreError::BootstrapConflict) };
        }
        let bytes = serde_json::to_vec(value).map_err(StoreError::Encode)?;
        self.save_bytes(&bytes, name, &format!("{name}.tmp"))
    }

    /// Persists `s` atomically, replacing any previous state.
    pub fn save(&self, s: &AppState) -> Result<(), StoreError> {
        let json = serde_json::to_vec_pretty(s).map_err(StoreError::Encode)?;
        self.save_bytes(&json, STATE_FILE, TMP_FILE)
    }

    /// Fsyncs and atomically replaces one bounded file in the data directory.
    fn save_bytes(&self, bytes: &[u8], name: &str, temporary_name: &str) -> Result<(), StoreError> {
        fs::create_dir_all(&self.dir).map_err(|source| io_err("create", &self.dir, source))?;

        let tmp = self.dir.join(temporary_name);
        let mut file = File::create(&tmp).map_err(|source| io_err("create", &tmp, source))?;
        file.write_all(bytes).map_err(|source| io_err("write", &tmp, source))?;
        if self.durable {
            file.sync_all().map_err(|source| io_err("fsync", &tmp, source))?;
        }
        drop(file);

        let path = self.dir.join(name);
        fs::rename(&tmp, &path).map_err(|source| io_err("rename", &tmp, source))?;
        if self.durable { sync_dir(&self.dir) } else { Ok(()) }
    }
}

/// Builds a [`StoreError::Io`].
fn io_err(op: &'static str, path: &Path, source: io::Error) -> StoreError {
    StoreError::Io { op, path: path.to_path_buf(), source }
}

/// Removes the directory tree at `path`; a missing one is fine.
fn remove_dir(path: &Path) -> Result<(), StoreError> {
    match fs::remove_dir_all(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(source) => Err(io_err("remove", path, source)),
    }
}

/// Fsyncs `dir` so a rename inside it survives a crash.
fn sync_dir(dir: &Path) -> Result<(), StoreError> {
    File::open(dir).and_then(|d| d.sync_all()).map_err(|source| io_err("fsync", dir, source))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{config::ChainParamsExt, types::InboxFacts};
    use alloy_primitives::{B256, U256};
    use std::fs;

    fn state() -> AppState {
        let genesis = GenesisRecord {
            config_hash: crate::config::ChainParams::builtin(
                protocol::shasta::constants::TAIKO_DEVNET_CHAIN_ID,
            )
            .unwrap()
            .config_hash(),
            genesis_height: 0,
            l1_0: 1_000,
            genesis_hash: B256::repeat_byte(0x66),
        };
        AppState {
            schema_version: STATE_SCHEMA_VERSION,
            recovery: None,
            app_version: crate::app::APP_VERSION,
            chain_id: "taiko-etna-167001-g0".to_string(),
            generation: 0,
            inbox: alloy_primitives::address!("00000000000000000000000000000000E7A10001"),
            genesis,
            max_anchor_age: 7_200,
            last_height: 105,
            last_comet_hash: B256::repeat_byte(5),
            parent: ParentInfo {
                number: 105,
                hash: B256::repeat_byte(0xbb),
                timestamp: 1_791_526_500,
                gas_limit: 45_000_000,
                gas_used: 21_000,
                base_fee: 25_000_000,
                difficulty: U256::from(243_000u64),
                grandparent_timestamp: 1_791_526_499,
            },
            anchor: AnchorState {
                number: 1_004,
                hash: B256::repeat_byte(0xa1),
                state_root: B256::repeat_byte(0x5a),
                timestamp: 1_791_526_400,
                inbox: InboxFacts {
                    rules_schedule: alloy_primitives::U256::ZERO,
                    recovery_generation: 0,
                    last_checkpoint_height: 101,
                    last_checkpoint_hash: B256::repeat_byte(0x33),
                    fallback_keys_hash: B256::repeat_byte(0x44),
                    min_total_stake: U256::MAX,
                },
            },
            next_validators: crate::test_utils::fallback_list(&[1, 2, 3]).validator_set(),
            signers: Signers {
                next: Some(SignerStatus::fallback(
                    &crate::test_utils::fallback_list(&[1, 2, 3]),
                    Unusable::BelowMinTotalStake,
                    U256::from(999),
                    U256::from(1_000),
                )),
                after: SignerStatus::candidate(105, U256::from(4_000), U256::from(1_000), 3),
            },
            fallback_keys: [crate::test_utils::fallback_list(&[1, 2])]
                .into_iter()
                .map(|keys| (keys.hash(), keys))
                .collect(),
            execution_floor: None,
        }
    }

    #[test]
    fn the_original_genesis_document_is_written_once() {
        let fx = crate::test_utils::Fixture::genesis(1);
        let validators = fx.fallback_keys.validator_set();
        let doc =
            GenesisDoc::assemble(&fx.witness, fx.request.chain_id.clone(), &validators).unwrap();
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path().into());
        assert_eq!(store.load_original_genesis().unwrap(), None);
        store.save_original_genesis(&doc).unwrap();
        store.save_original_genesis(&doc).expect("an equal document");
        let mut other = doc.clone();
        other.genesis_time = "2000-01-01T00:00:00Z".into();
        assert!(matches!(store.save_original_genesis(&other), Err(StoreError::BootstrapConflict)));
        assert_eq!(Store::new(dir.path().into()).load_original_genesis().unwrap(), Some(doc));
    }

    #[test]
    fn save_then_load_round_trips() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Store::new(dir.path().to_path_buf());
        let s = state();
        store.save(&s).expect("saves");
        assert!(dir.path().join(STATE_FILE).is_file());
        assert!(!dir.path().join(TMP_FILE).exists(), "save leaves no temp file");
        assert_eq!(store.load().expect("loads"), Some(s));
    }

    #[test]
    fn fallback_key_lists_are_saved_by_their_hash() {
        let s = state();
        let json = serde_json::to_value(&s).unwrap();
        let (hash, keys) = s.fallback_keys.first_key_value().unwrap();
        assert_eq!(json["fallback_keys"][hash.to_string()], serde_json::to_value(keys).unwrap());
        assert_eq!(serde_json::from_value::<AppState>(json).unwrap(), s);
    }

    /// An unknown name, a missing fact or an unknown field does not load.
    #[test]
    fn signers_are_saved_by_name() {
        let s = state();
        let json = serde_json::to_value(&s).unwrap();
        let hash = crate::test_utils::fallback_list(&[1, 2, 3]).hash();
        assert_eq!(
            json["signers"],
            serde_json::json!({
                "next": {
                    "source": "fallback",
                    "fallback_reason": "below_min_total_stake",
                    "snapshot_height": null,
                    "total_stake": "0x3e7",
                    "min_total_stake": "0x3e8",
                    "fallback_keys_hash": hash,
                    "size": 3,
                },
                "after": {
                    "source": "candidate",
                    "fallback_reason": null,
                    "snapshot_height": 105,
                    "total_stake": "0xfa0",
                    "min_total_stake": "0x3e8",
                    "fallback_keys_hash": null,
                    "size": 3,
                },
            })
        );
        assert_eq!(serde_json::from_value::<AppState>(json.clone()).unwrap(), s);
        for (pointer, field, value) in [
            ("/signers/next", "source", Some(serde_json::json!("staked"))),
            ("/signers/next", "fallback_reason", Some(serde_json::json!("offline"))),
            ("/signers/next", "fallback_reason", None),
            ("/signers/next", "total_stake", None),
            ("/signers/after", "min_total_stake", None),
            ("/signers/after", "snapshot_height", None),
            ("/signers/after", "members", Some(serde_json::json!([]))),
            ("/signers", "after", None),
        ] {
            let mut json = json.clone();
            let object = json.pointer_mut(pointer).unwrap().as_object_mut().unwrap();
            match value {
                Some(value) => object.insert(field.into(), value),
                None => object.remove(field),
            };
            assert!(serde_json::from_value::<AppState>(json).is_err(), "{pointer}/{field}");
        }
    }

    #[test]
    fn fallback_reason_labels_are_their_json_names() {
        for reason in FallbackReason::ALL {
            assert_eq!(serde_json::to_value(reason).unwrap(), reason.label());
        }
    }

    #[test]
    fn load_rejects_a_state_missing_a_required_field() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path().into());
        let current = serde_json::to_value(state()).unwrap();
        for (object, field) in [
            ("", "app_version"),
            ("", "schema_version"),
            ("", "recovery"),
            ("", "execution_floor"),
            ("", "inbox"),
            ("", "last_comet_hash"),
            ("", "next_validators"),
            ("", "signers"),
            ("/signers", "next"),
            ("", "fallback_keys"),
            ("", "max_anchor_age"),
            ("/anchor/inbox", "rules_schedule"),
        ] {
            let mut json = current.clone();
            json.pointer_mut(object)
                .and_then(|value| value.as_object_mut())
                .and_then(|value| value.remove(field))
                .unwrap_or_else(|| panic!("{object}/{field} is saved"));
            fs::write(dir.path().join(STATE_FILE), serde_json::to_vec(&json).unwrap()).unwrap();
            let err = store.load().expect_err("a state without the field must not load");
            assert!(matches!(err, StoreError::Corrupt { .. }), "{field}: {err:?}");
        }
    }

    #[test]
    fn save_replaces_the_previous_state() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Store::new(dir.path().to_path_buf());
        let mut s = state();
        store.save(&s).expect("first save");
        s.last_height += 1;
        s.parent.number += 1;
        store.save(&s).expect("second save");
        assert_eq!(store.load().expect("loads"), Some(s));
    }

    #[test]
    fn save_creates_a_missing_directory() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Store::new(dir.path().join("nested").join("data"));
        store.save(&state()).expect("saves");
        assert_eq!(store.load().expect("loads"), Some(state()));
    }

    #[test]
    fn missing_state_file_loads_as_none() {
        let dir = tempfile::tempdir().expect("tempdir");
        assert_eq!(Store::new(dir.path().to_path_buf()).load().expect("loads"), None);
        assert_eq!(Store::new(dir.path().join("absent")).load().expect("loads"), None);
    }

    #[test]
    fn leftover_temp_file_is_ignored_and_removed() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Store::new(dir.path().to_path_buf());
        let tmp = dir.path().join(TMP_FILE);

        fs::write(&tmp, b"{\"half-written").expect("writes tmp");
        assert_eq!(store.load().expect("loads"), None);
        assert!(!tmp.exists(), "load removes the leftover temp file");

        store.save(&state()).expect("saves");
        fs::write(&tmp, b"garbage").expect("writes tmp");
        assert_eq!(store.load().expect("loads"), Some(state()));
        assert!(!tmp.exists(), "load removes the leftover temp file");
    }

    #[test]
    fn corrupt_state_file_is_an_error() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Store::new(dir.path().to_path_buf());
        for bad in [&b"{not json"[..], b"", b"{\"chain_id\":\"x\"}"] {
            fs::write(dir.path().join(STATE_FILE), bad).expect("writes state");
            let err = store.load().expect_err("corrupt file must not load");
            assert!(matches!(err, StoreError::Corrupt { .. }), "{err:?}");
        }
    }
}

#[cfg(test)]
mod record_tests {
    use super::*;
    use crate::envelope::ExecutionBlock;

    #[test]
    fn durable_comet_hashes_are_immutable_and_corruption_is_not_absence() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path().into());
        assert_eq!(store.load_comet_hash(6).unwrap(), None);
        let hash = B256::repeat_byte(6);
        store.save_comet_hash(6, hash).unwrap();
        let reopened = Store::new(dir.path().into());
        assert_eq!(reopened.load_comet_hash(6).unwrap(), Some(hash));
        reopened.save_comet_hash(6, hash).unwrap();
        assert!(matches!(
            reopened.save_comet_hash(6, B256::repeat_byte(7)),
            Err(StoreError::CometConflict(6))
        ));
        reopened.comet_hashes().corrupt(6);
        assert!(matches!(
            reopened.load_comet_hash(6),
            Err(StoreError::CometCorrupt { height: 6, .. })
        ));
        reopened.comet_hashes().replace(6, b"short");
        assert!(matches!(
            reopened.load_comet_hash(6),
            Err(StoreError::CometCorrupt { height: 6, .. })
        ));
        reopened.comet_hashes().corrupt(6);
        reopened.save_comet_hash(6, hash).unwrap();
        assert_eq!(reopened.load_comet_hash(6).unwrap(), Some(hash));
    }

    /// Heights from the flipped record on are corrupt, never absent, and saves there change
    /// nothing.
    #[test]
    fn flipped_header_height_is_corruption_not_another_heights_value() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::new(dir.path().into());
        let comet = dir.path().join("comet-hash-00000000000000000000.log");
        store.save_comet_hash(6, B256::repeat_byte(6)).unwrap();
        let at = fs::read(&comet).unwrap().len();
        store.save_comet_hash(7, B256::repeat_byte(7)).unwrap();
        store.save_comet_hash(8, B256::repeat_byte(8)).unwrap();
        let mut bytes = fs::read(&comet).unwrap();
        assert_eq!(bytes[at + 7], 7);
        bytes[at + 7] = 6;
        fs::write(&comet, bytes).unwrap();

        assert_eq!(store.load_comet_hash(6).unwrap(), Some(B256::repeat_byte(6)));
        for height in [7, 8, 9] {
            let error = store.load_comet_hash(height).unwrap_err();
            assert!(
                matches!(error, StoreError::CometCorrupt { height: h, .. } if h == height),
                "{error:?}"
            );
        }

        let damaged = fs::read(&comet).unwrap();
        let error = store.save_comet_hash(9, B256::repeat_byte(9)).unwrap_err();
        assert!(matches!(error, StoreError::SegmentDamaged { .. }), "{error:?}");
        store.save_comet_hash(6, B256::repeat_byte(6)).unwrap();
        assert_eq!(fs::read(&comet).unwrap(), damaged, "nothing is written or truncated");
    }

    #[test]
    fn pruning_removes_only_comet_hash_segments_below_the_floor() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::volatile(dir.path().into());
        let heights = [5, SEGMENT_HEIGHTS - 1, SEGMENT_HEIGHTS, SEGMENT_HEIGHTS + 7];
        for height in heights {
            store.save_comet_hash(height, B256::repeat_byte(height as u8)).unwrap();
        }
        let unrelated = [STATE_FILE, "comet-hash-5.json", "comet-hash-0.log", "comet-hash-x.log"];
        for name in unrelated {
            std::fs::write(dir.path().join(name), b"kept").unwrap();
        }

        assert_eq!(store.prune_comet_hashes(SEGMENT_HEIGHTS + 3).unwrap(), 1);

        for height in [5, SEGMENT_HEIGHTS - 1] {
            assert_eq!(store.load_comet_hash(height).unwrap(), None, "height {height}");
        }
        for height in [SEGMENT_HEIGHTS, SEGMENT_HEIGHTS + 7] {
            let hash = Some(B256::repeat_byte(height as u8));
            assert_eq!(store.load_comet_hash(height).unwrap(), hash, "height {height}");
        }
        for name in unrelated {
            assert!(dir.path().join(name).exists(), "{name} is not committed Comet history");
        }
        let again = store.prune_comet_hashes(SEGMENT_HEIGHTS + 3).unwrap();
        assert_eq!(again, 0, "pruning again finds nothing");
    }

    /// A bare-header execution block at `height`.
    fn execution_block(height: u64) -> ExecutionBlock {
        let header = alloy_consensus::Header { number: height, ..Default::default() };
        ExecutionBlock { header, transactions: vec![] }
    }

    #[test]
    fn files_stay_bounded() {
        const HEIGHTS: u64 = 5_000;
        let dir = tempfile::tempdir().unwrap();
        let store = Store::volatile(dir.path().into());
        let start = SEGMENT_HEIGHTS - 24;
        for height in start + 1..=start + HEIGHTS {
            store.save_comet_hash(height, B256::with_last_byte(height as u8)).unwrap();
            store.save_execution_block(&execution_block(height)).unwrap();
        }
        let names = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name().into_string().unwrap())
            .collect::<Vec<_>>();
        let bound = (HEIGHTS / SEGMENT_HEIGHTS + 2) as usize;
        for kind in ["comet-hash-", "execution-block-"] {
            let files = names.iter().filter(|name| name.starts_with(kind)).count();
            assert!((1..=bound).contains(&files), "{kind}: {files} files, bound {bound}");
        }
        assert!(names.len() <= 2 * bound, "{names:?}");
        let head = start + HEIGHTS;
        for height in [start + 1, SEGMENT_HEIGHTS, 3_333, head] {
            let hash = B256::with_last_byte(height as u8);
            assert_eq!(store.load_comet_hash(height).unwrap(), Some(hash), "{height}");
            let block = store.load_execution_block(height).unwrap();
            assert_eq!(block, Record::Valid(execution_block(height)), "{height}");
        }
    }
}
