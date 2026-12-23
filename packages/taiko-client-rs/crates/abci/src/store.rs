//! The persisted app state and its atomic file store.
//!
//! `Commit` saves one [`AppState`] file per height by write, fsync, rename and directory fsync, so
//! a crash leaves the old or the new state. States below the anchor's checkpoint are pruned.

use std::{
    collections::BTreeMap,
    fs::{self, File},
    io::{self, Write},
    path::{Path, PathBuf},
};

use alloy_primitives::{Address, B256, U256};
use serde::{Deserialize, Serialize, de::DeserializeOwned};

use crate::{
    committee::{SignerSource, Unusable},
    fallback::FallbackKeys,
    generation::RecoveryStart,
    genesis::GenesisDoc,
    key::ConsensusKey,
    types::{AnchorState, GenesisRecord, ParentInfo},
};

/// The directory of the committed states inside the data directory, one file per height.
pub const STATES_DIR: &str = "state";

/// The staging file of a save; no height is named like it.
const STATE_TMP: &str = "tmp";

/// File name of the generation's immutable original genesis document.
const ORIGINAL_GENESIS_FILE: &str = "original-genesis.json";

/// The directory under the store where `taiko-client abci` publishes its CometBFT start
/// ([`crate::app::start`]) for the Comet launcher.
pub const START_DIR: &str = "comet";

/// The one [`AppState`] schema; a state file of any other schema is refused, never migrated.
pub const STATE_SCHEMA_VERSION: u32 = 29;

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
    /// Where a store that joined below a landed checkpoint starts; `None` for a store started by
    /// `InitChain`. Required, like `recovery`.
    #[serde(deserialize_with = "Option::deserialize")]
    pub trust_root: Option<TrustRoot>,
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
    /// Exact new-generation Comet block ID; zero before this store's first commit.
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
    /// The set that signs `last_height + 1`; `None` at the height a store joined at, where
    /// the node lacks the post-state that decided it.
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

/// Where a store that joined below a landed checkpoint s starts, and what `etna-comet start`
/// bootstraps CometBFT's stores from.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TrustRoot {
    /// The height the store starts at, s − 2: CometBFT's state after it takes the headers up to s.
    pub height: u64,
    /// The app hash after `height`, which is its EL block hash.
    #[serde(serialize_with = "upper_hex")]
    pub app_hash: B256,
    /// The checkpoint's height s, the light client's `trust_height`.
    pub trust_height: u64,
    /// The Comet block hash landed at s, the light client's `trust_hash`.
    #[serde(serialize_with = "upper_hex")]
    pub trust_hash: B256,
}

/// `hash` as the bare upper-case hex CometBFT prints.
fn upper_hex<S: serde::Serializer>(hash: &B256, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&alloy_primitives::hex::encode_upper(hash))
}

impl AppState {
    /// The fixed global L2 boundary preceding this generation's first block.
    pub fn start_height(&self) -> u64 {
        self.recovery.as_ref().map_or(self.genesis.genesis_height, |recovery| recovery.height)
    }

    /// The lowest height whose state is retained: the committed anchor's checkpoint.
    pub fn retained_floor(&self) -> u64 {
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
    /// The original genesis document already exists with different contents.
    #[error("conflicting immutable bootstrap record")]
    BootstrapConflict,
    /// The state could not be serialized to JSON.
    #[error("cannot serialize the app state: {0}")]
    Encode(#[source] serde_json::Error),
}

/// Atomic JSON file store for [`AppState`]s in one data directory.
#[derive(Clone, Debug)]
pub struct Store {
    /// The data directory; created on the first save.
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

    /// The newest committed state, or `None` when none was ever saved.
    pub fn load(&self) -> Result<Option<AppState>, StoreError> {
        match self.state_heights()?.last() {
            Some(&height) => self.load_at(height),
            None => Ok(None),
        }
    }

    /// The state committed at `height`, if retained.
    pub fn load_at(&self, height: u64) -> Result<Option<AppState>, StoreError> {
        self.load_json(&format!("{STATES_DIR}/{height}"))
    }

    /// The heights of the retained states, ascending.
    pub(crate) fn state_heights(&self) -> Result<Vec<u64>, StoreError> {
        let dir = self.dir.join(STATES_DIR);
        let entries = match fs::read_dir(&dir) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(vec![]),
            Err(source) => return Err(io_err("list", &dir, source)),
        };
        let mut heights = Vec::new();
        for entry in entries {
            let name = entry.map_err(|source| io_err("list", &dir, source))?.file_name();
            heights.extend(name.to_str().and_then(|name| name.parse::<u64>().ok()));
        }
        heights.sort_unstable();
        Ok(heights)
    }

    /// Deletes the states below `floor`. No directory fsync: a deletion lost to a crash is redone
    /// by the next pruning.
    pub(crate) fn prune_states(&self, floor: u64) -> Result<(), StoreError> {
        for height in self.state_heights()?.into_iter().take_while(|height| *height < floor) {
            let path = self.dir.join(STATES_DIR).join(height.to_string());
            fs::remove_file(&path).map_err(|source| io_err("remove", &path, source))?;
        }
        Ok(())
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

    /// Persists `s` atomically as the state of its height.
    pub fn save(&self, s: &AppState) -> Result<(), StoreError> {
        let json = serde_json::to_vec(s).map_err(StoreError::Encode)?;
        let dir = self.dir.join(STATES_DIR);
        if !dir.exists() {
            fs::create_dir_all(&dir).map_err(|source| io_err("create", &dir, source))?;
            if self.durable {
                sync_dir(&self.dir)?;
            }
        }
        write_atomic(&dir, &s.last_height.to_string(), STATE_TMP, &json, self.durable)
    }

    /// Fsyncs and atomically replaces one bounded file in the data directory.
    fn save_bytes(&self, bytes: &[u8], name: &str, temporary_name: &str) -> Result<(), StoreError> {
        fs::create_dir_all(&self.dir).map_err(|source| io_err("create", &self.dir, source))?;
        write_atomic(&self.dir, name, temporary_name, bytes, self.durable)
    }
}

/// Writes `bytes` to `dir/tmp` and renames it to `dir/name`, fsyncing both when `durable`.
fn write_atomic(
    dir: &Path,
    name: &str,
    tmp: &str,
    bytes: &[u8],
    durable: bool,
) -> Result<(), StoreError> {
    let tmp = dir.join(tmp);
    let mut file = File::create(&tmp).map_err(|source| io_err("create", &tmp, source))?;
    file.write_all(bytes).map_err(|source| io_err("write", &tmp, source))?;
    if durable {
        file.sync_all().map_err(|source| io_err("fsync", &tmp, source))?;
    }
    drop(file);
    fs::rename(&tmp, dir.join(name)).map_err(|source| io_err("rename", &tmp, source))?;
    if durable { sync_dir(dir) } else { Ok(()) }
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
            trust_root: None,
        }
    }

    #[test]
    fn the_original_genesis_document_is_written_once() {
        let doc = crate::test_utils::Fixture::genesis(1).doc();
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
        assert!(dir.path().join(STATES_DIR).join(s.last_height.to_string()).is_file());
        assert!(!dir.path().join(STATES_DIR).join(STATE_TMP).exists(), "no temp file is left");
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
            ("", "trust_root"),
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
            fs::create_dir_all(dir.path().join(STATES_DIR)).unwrap();
            fs::write(dir.path().join("state/105"), serde_json::to_vec(&json).unwrap()).unwrap();
            let err = store.load().expect_err("a state without the field must not load");
            assert!(matches!(err, StoreError::Corrupt { .. }), "{field}: {err:?}");
        }
    }

    #[test]
    fn each_height_keeps_its_state_until_pruned() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Store::new(dir.path().to_path_buf());
        let at = |height| AppState { last_height: height, ..state() };
        for height in 98..=105 {
            store.save(&at(height)).expect("saves");
        }
        assert_eq!(store.load().unwrap(), Some(at(105)), "numeric order, not name order");
        store.prune_states(101).unwrap();
        assert_eq!(store.state_heights().unwrap(), [101, 102, 103, 104, 105]);
        assert_eq!(store.load_at(100).unwrap(), None);
        assert_eq!(store.load_at(101).unwrap(), Some(at(101)));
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
    fn a_leftover_temp_file_is_ignored() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Store::new(dir.path().to_path_buf());
        store.save(&state()).expect("saves");
        fs::write(dir.path().join(STATES_DIR).join(STATE_TMP), b"garbage").expect("writes tmp");
        assert_eq!(store.load().expect("loads"), Some(state()));
    }

    #[test]
    fn corrupt_state_file_is_an_error() {
        let dir = tempfile::tempdir().expect("tempdir");
        let store = Store::new(dir.path().to_path_buf());
        fs::create_dir_all(dir.path().join(STATES_DIR)).unwrap();
        for bad in [&b"{not json"[..], b"", b"{\"chain_id\":\"x\"}"] {
            fs::write(dir.path().join("state/105"), bad).expect("writes state");
            let err = store.load().expect_err("corrupt file must not load");
            assert!(matches!(err, StoreError::Corrupt { .. }), "{err:?}");
        }
    }
}
