//! Etna client conformance: the client's block rules and signing-set decisions against the
//! vector files in `tests/fixtures/etna_conformance/` (schema `etna-client-conformance-1`).
//!
//! `miss_bitmap` and `candidate` transcribe the spec's accept/reject vectors. Both families judge a
//! whole envelope with [`validate_block`]; a rejection for a reason the vector does not vary is a
//! harness fault.

use std::{collections::BTreeMap, ops::RangeInclusive, sync::OnceLock};

use abci::{
    AccountWitness, AnchorState, AnchorWitness, ChainParams, ChainParamsExt, Engine, EngineError,
    EtnaEnvelope, ExecutionBlock, GenesisRecord, InboxFacts, L1Error, L1Source, ParentInfo,
    RawL1Header, StorageProof,
    app::{ChainContext, Rejection, Validated, validate_block},
    committee,
    engine::{
        PayloadVerdict,
        staking::{seat_words, staking_words},
    },
    fallback::{FALLBACK_KEYS_UPDATED, FallbackKeys, fetch_fallback_keys, getFallbackKeysCall},
    key::ConsensusKey,
    l1::layout::inbox,
    rules::RuleViolation,
    valstate::{ValEntry, comet_order},
};
use alethia_reth_primitives::payload::attributes::TaikoPayloadAttributes;
use alloy_consensus::{EMPTY_OMMER_ROOT_HASH, EMPTY_ROOT_HASH, Header};
use alloy_eips::eip7685::EMPTY_REQUESTS_HASH;
use alloy_primitives::{Address, B64, B256, Bytes, U256, hex, keccak256};
use alloy_sol_types::SolCall;
use alloy_trie::{
    HashBuilder, Nibbles, TrieAccount,
    proof::{ProofNodes, ProofRetainer},
};
use etna_core::{
    miss::{miss_bitmap, missing_addresses},
    staking::{RECORD_COUNT, key_to_seat_slot, record_slots, snapshot_slots},
};
use k256::elliptic_curve::sec1::ToEncodedPoint;
use protocol::shasta::{
    calculate_shasta_mix_hash,
    constants::{
        TAIKO_DEVNET_CHAIN_ID, calculate_next_etna_block_eip4396_base_fee_for_parent,
        min_base_fee_for_chain,
    },
};
use serde_json::{Value, json};
use tendermint::block::BlockIdFlag;

/// The revision of the Etna specification every family follows.
const SPEC_COMMIT: &str = "54994dc92ba3367fd98820ab2b5334936438dfca";

fn document(family: &str) -> &'static Value {
    static FILES: OnceLock<BTreeMap<&'static str, Value>> = OnceLock::new();
    let files = FILES.get_or_init(|| {
        [
            ("miss_bitmap", include_str!("fixtures/etna_conformance/miss_bitmap.json")),
            ("candidate", include_str!("fixtures/etna_conformance/candidate.json")),
        ]
        .into_iter()
        .map(|(name, text)| {
            (name, serde_json::from_str(text).expect("conformance vectors are JSON"))
        })
        .collect()
    });
    let doc = &files[family];
    assert_eq!(doc["schema"], "etna-client-conformance-1", "{family}: schema");
    assert_eq!(doc["family"], family);
    assert_eq!(doc["provenance"]["specCommit"], SPEC_COMMIT, "{family}: provenance.specCommit");
    doc
}

fn u64_of(value: &Value) -> u64 {
    value.as_u64().unwrap_or_else(|| panic!("{value} is not a u64"))
}

fn u256_of(value: &Value) -> U256 {
    let text = value.as_str().unwrap_or_else(|| panic!("{value} is not a hex string"));
    text.parse().unwrap_or_else(|_| panic!("{text} is not a word"))
}

fn u128_of(value: &Value) -> u128 {
    let text = value.as_str().unwrap_or_else(|| panic!("{value} is not a hex string"));
    let digits = text.strip_prefix("0x").unwrap_or_else(|| panic!("{text} has no 0x prefix"));
    u128::from_str_radix(digits, 16).unwrap_or_else(|_| panic!("{text} is not a u128"))
}

/// The client's decision on one vector, or why the harness cannot encode it faithfully.
type Decision = Result<Value, String>;

/// Runs `client` on every vector of `family`, failing with every mismatch and harness fault.
async fn run_family(family: &str, mut client: impl AsyncFnMut(&Value) -> Decision) {
    let doc = document(family);
    let vectors = doc["vectors"].as_array().expect("vectors");
    assert_eq!(u64_of(&doc["vectorCount"]) as usize, vectors.len(), "{family}: vectorCount");
    assert!(!vectors.is_empty(), "{family}: no vectors");
    let by_id: BTreeMap<&str, &Value> =
        vectors.iter().map(|v| (v["id"].as_str().expect("id"), v)).collect();
    assert_eq!(by_id.len(), vectors.len(), "{family}: duplicate vector ids");
    for id in by_id.keys() {
        assert!(id.starts_with(&format!("{family}.")), "{id}: not an id of {family}");
    }

    let mut mismatches = Vec::new();
    for v in vectors {
        let id = v["id"].as_str().expect("id");
        let expected = &v["expect"];
        match client(&v["input"]).await {
            Ok(got) if got == *expected => {}
            Ok(got) => mismatches.push(format!("{id}: expected {expected}, client {got}")),
            Err(fault) => {
                mismatches.push(format!("{id}: harness cannot encode the vector: {fault}"))
            }
        }
    }
    eprintln!("{family}: {} vectors", vectors.len());
    assert!(
        mismatches.is_empty(),
        "{family}: {} mismatches\n{}",
        mismatches.len(),
        mismatches.join("\n")
    );
}

fn params() -> ChainParams {
    ChainParams::builtin(TAIKO_DEVNET_CHAIN_ID).expect("devnet parameters")
}

/// The consensus key a vector names: the public key of the secret
/// `keccak256("etna conformance key " ‖ name)`.
fn named_key(name: &str) -> ConsensusKey {
    let secret = keccak256(format!("etna conformance key {name}"));
    let secret = k256::SecretKey::from_slice(secret.as_slice()).expect("a valid secret");
    ConsensusKey::from_slice(secret.public_key().to_encoded_point(true).as_bytes()).expect("key")
}

fn split_name(name: &str) -> (&str, u64) {
    let at = name.find(|c: char| c.is_ascii_digit()).unwrap_or_else(|| panic!("{name}: no number"));
    (&name[..at], name[at..].parse().unwrap_or_else(|_| panic!("{name}: not a number")))
}

fn span(text: &str) -> RangeInclusive<u64> {
    let (a, b) = text.split_once("..").unwrap_or((text, text));
    a.parse().expect("a span start")..=b.parse().expect("a span end")
}

/// Space-separated names; a run `C0..C3` expands to every name from the first to the last.
fn names(list: &str) -> Vec<String> {
    list.split_whitespace()
        .flat_map(|item| match item.split_once("..") {
            Some((first, last)) => {
                let ((letters, a), (other, b)) = (split_name(first), split_name(last));
                assert_eq!(letters, other, "{item}: one run of one letter");
                (a..=b).map(|n| format!("{letters}{n}")).collect()
            }
            None => vec![item.to_string()],
        })
        .collect()
}

fn fallback_list(list: &str) -> FallbackKeys {
    let mut keys: Vec<_> = names(list).iter().map(|name| named_key(name)).collect();
    keys.sort();
    FallbackKeys::new(keys).expect("a valid fallback key list")
}

/// With a minimum total stake of all ones, these keys also sign every block the harness judges.
fn default_fallback() -> FallbackKeys {
    fallback_list("F1..F4")
}

fn members(value: &Value) -> Vec<(ConsensusKey, u64)> {
    let set = value.as_object().unwrap_or_else(|| panic!("{value} is not a set"));
    set.iter().map(|(name, power)| (named_key(name), u64_of(power))).collect()
}

/// `members` as `name:power` items, runs written `first..last:power`; unknown keys are `?`.
fn render(members: &[(ConsensusKey, u64)]) -> String {
    static NAMES: OnceLock<BTreeMap<ConsensusKey, (char, u64)>> = OnceLock::new();
    let table = NAMES.get_or_init(|| {
        ['C', 'F']
            .into_iter()
            .flat_map(|letter| (0..256).map(move |n| (letter, n)))
            .map(|(letter, n)| (named_key(&format!("{letter}{n}")), (letter, n)))
            .collect()
    });
    let mut named: Vec<(char, u64, u64)> = members
        .iter()
        .map(|(key, power)| {
            let (letter, n) = table.get(key).copied().unwrap_or(('?', 0));
            (letter, n, *power)
        })
        .collect();
    named.sort_unstable();
    let mut runs: Vec<(char, u64, u64, u64)> = Vec::new();
    for (letter, n, power) in named {
        match runs.last_mut() {
            Some(run) if run.0 == letter && run.2 + 1 == n && run.3 == power => run.2 = n,
            _ => runs.push((letter, n, n, power)),
        }
    }
    runs.iter()
        .map(|&(letter, first, last, power)| {
            if first == last {
                format!("{letter}{first}:{power}")
            } else {
                format!("{letter}{first}..{letter}{last}:{power}")
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// The two words of a snapshot seat record holding `key` at `power`: `ckX`, then
/// `ckPrefix | power << 8`.
fn record_words(key: ConsensusKey, power: u64) -> [U256; 2] {
    [U256::from_be_bytes(key.x().0), U256::from(key.prefix()) | (U256::from(power) << 8usize)]
}

fn build_trie(leaves: &BTreeMap<B256, Vec<u8>>, targets: Vec<Nibbles>) -> (B256, ProofNodes) {
    let mut builder = HashBuilder::default().with_proof_retainer(ProofRetainer::new(targets));
    for (key, value) in leaves {
        builder.add_leaf(Nibbles::unpack(key), value);
    }
    let root = builder.root();
    (root, builder.take_proof_nodes())
}

fn proof_for(nodes: &ProofNodes, key: B256) -> Vec<Bytes> {
    nodes.matching_nodes_sorted(&Nibbles::unpack(key)).into_iter().map(|(_, node)| node).collect()
}

/// Each account's storage words; zero words are absent from its trie.
struct L1State(BTreeMap<Address, BTreeMap<B256, U256>>);

impl L1State {
    fn storage(&self, address: Address, slots: &[B256]) -> (B256, Vec<StorageProof>) {
        let words = &self.0[&address];
        let leaves = words
            .iter()
            .filter(|(_, value)| !value.is_zero())
            .map(|(slot, value)| (keccak256(slot), alloy_rlp::encode(value)))
            .collect();
        let targets = slots.iter().map(|slot| Nibbles::unpack(keccak256(slot))).collect();
        let (root, nodes) = build_trie(&leaves, targets);
        let proofs = slots
            .iter()
            .map(|slot| StorageProof {
                slot: *slot,
                value: words.get(slot).copied().unwrap_or_default(),
                proof: proof_for(&nodes, keccak256(slot)),
            })
            .collect();
        (root, proofs)
    }

    fn account(&self, address: Address) -> TrieAccount {
        TrieAccount {
            nonce: 1,
            balance: U256::ZERO,
            storage_root: self.storage(address, &[]).0,
            code_hash: keccak256(address),
        }
    }

    fn state(&self, target: Address) -> (B256, Vec<Bytes>) {
        let leaves = self
            .0
            .keys()
            .map(|address| (keccak256(address), alloy_rlp::encode(self.account(*address))))
            .collect();
        let (root, nodes) = build_trie(&leaves, vec![Nibbles::unpack(keccak256(target))]);
        (root, proof_for(&nodes, keccak256(target)))
    }

    fn root(&self) -> B256 {
        let any = *self.0.keys().next().expect("a state with an account");
        self.state(any).0
    }

    fn witness(&self, address: Address, slots: &[B256]) -> AccountWitness {
        let account = self.account(address);
        let (storage_root, storage) = self.storage(address, slots);
        AccountWitness {
            address,
            nonce: account.nonce,
            balance: account.balance,
            storage_root,
            code_hash: account.code_hash,
            account_proof: self.state(address).1,
            storage,
        }
    }
}

/// An L1 that serves only `getFallbackKeys()` at the anchor hashes in `served` and the
/// `FallbackKeysUpdated` logs in `logged`.
struct ListL1 {
    served: BTreeMap<B256, FallbackKeys>,
    logged: Vec<FallbackKeys>,
}

fn no_l1_read(name: &str) -> L1Error {
    L1Error::Rpc(format!("unexpected L1 read {name}"))
}

#[async_trait::async_trait]
impl L1Source for ListL1 {
    async fn finalized_number(&self) -> Result<u64, L1Error> {
        Err(no_l1_read("finalized_number"))
    }

    async fn canonical_hash(&self, _: u64) -> Result<B256, L1Error> {
        Err(no_l1_read("canonical_hash"))
    }

    async fn header(&self, _: u64) -> Result<RawL1Header, L1Error> {
        Err(no_l1_read("header"))
    }

    async fn account_witness(
        &self,
        _: Address,
        _: &[B256],
        _: u64,
    ) -> Result<AccountWitness, L1Error> {
        Err(no_l1_read("account_witness"))
    }

    async fn call_at(&self, address: Address, input: Bytes, hash: B256) -> Result<Bytes, L1Error> {
        if address != params().inbox || input[..] != (getFallbackKeysCall {}).abi_encode()[..] {
            return Err(no_l1_read("call_at"));
        }
        let keys = self.served.get(&hash).ok_or_else(|| no_l1_read("call_at another hash"))?;
        Ok(keys.abi_encode().into())
    }

    async fn inbox_logs(
        &self,
        inbox: Address,
        topic0: B256,
        topic1: B256,
        _: u64,
        _: u64,
    ) -> Result<Vec<Bytes>, L1Error> {
        if inbox != params().inbox || topic0 != FALLBACK_KEYS_UPDATED {
            return Err(no_l1_read("inbox_logs"));
        }
        let logs = self.logged.iter().filter(|keys| keys.hash() == topic1);
        Ok(logs.map(|keys| keys.abi_encode().into()).collect())
    }

    async fn storage_at(&self, _: Address, _: B256, _: u64) -> Result<U256, L1Error> {
        Err(no_l1_read("storage_at"))
    }
}

/// An anchor L1 block's header facts and the Inbox words it proves.
#[derive(Clone)]
struct AnchorFacts {
    number: u64,
    timestamp: u64,
    checkpoint_height: u64,
    generation: u64,
    fallback_keys: FallbackKeys,
    min_total_stake: U256,
}

impl AnchorFacts {
    fn new(number: u64, timestamp: u64, checkpoint_height: u64, generation: u64) -> Self {
        Self {
            number,
            timestamp,
            checkpoint_height,
            generation,
            fallback_keys: default_fallback(),
            min_total_stake: U256::MAX,
        }
    }

    fn l1_state(&self) -> L1State {
        let words = BTreeMap::from([
            (inbox::slot(inbox::RECOVERY_GENERATION), U256::from(self.generation)),
            (inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT), U256::from(self.checkpoint_height)),
            (inbox::slot(inbox::LAST_CHECKPOINT_HASH), U256::from_be_bytes([0x0c; 32])),
            (
                inbox::slot(inbox::FALLBACK_KEYS_HASH),
                U256::from_be_bytes(self.fallback_keys.hash().0),
            ),
            (inbox::slot(inbox::MIN_TOTAL_STAKE), self.min_total_stake),
        ]);
        L1State(BTreeMap::from([(params().inbox, words)]))
    }

    fn header(&self, state_root: B256) -> RawL1Header {
        RawL1Header::from(&Header {
            parent_hash: B256::repeat_byte(0x0a),
            number: self.number,
            timestamp: self.timestamp,
            state_root,
            ..Header::default()
        })
    }

    fn witness(&self) -> AnchorWitness {
        let state = self.l1_state();
        AnchorWitness {
            l1_header: self.header(state.root()),
            inbox: state.witness(params().inbox, &inbox::anchor_slots()),
        }
    }

    fn anchor_state(&self) -> AnchorState {
        let header = self.header(self.l1_state().root());
        AnchorState {
            number: header.number(),
            hash: header.hash(),
            state_root: header.state_root(),
            timestamp: header.timestamp(),
            inbox: InboxFacts {
                rules_schedule: alloy_primitives::U256::ZERO,
                recovery_generation: self.generation,
                last_checkpoint_height: self.checkpoint_height,
                last_checkpoint_hash: B256::repeat_byte(0x0c),
                fallback_keys_hash: self.fallback_keys.hash(),
                min_total_stake: self.min_total_stake,
            },
        }
    }
}

/// The 29-byte `extraData` `[fee share | generation u48 | anchor u48 | missBitmap u128]`; a
/// value above `uint48` keeps its low 48 bits (no header can encode it).
fn extra_data(fee_share: u8, generation: u64, anchor: u64, miss_bitmap: u128) -> Bytes {
    let mut out = vec![fee_share];
    out.extend_from_slice(&generation.to_be_bytes()[2..]);
    out.extend_from_slice(&anchor.to_be_bytes()[2..]);
    out.extend_from_slice(&miss_bitmap.to_be_bytes());
    out.into()
}

struct BlockCase {
    generation: u64,
    l1_0: u64,
    max_anchor_age: u64,
    unsettled: u64,
    parent_height: u64,
    parent_timestamp: u64,
    parent_anchor: AnchorFacts,
    anchor: AnchorFacts,
    height: u64,
    /// `floor(time_H)`, in seconds.
    bft: u64,
    timestamp: u64,
    fee_share: u8,
    extra_generation: u64,
    transactions: Vec<Bytes>,
    parent_signers: Vec<(ConsensusKey, u64)>,
    /// Flags of parent signers whose vote is not a commit; every other signer committed.
    flags: BTreeMap<ConsensusKey, BlockIdFlag>,
    /// Staking words; every other slot is zero.
    parent_post_state: BTreeMap<B256, U256>,
    /// Staking words; every other slot is zero.
    block_post_state: BTreeMap<B256, U256>,
    miss_bitmap: u128,
    /// Replaces the `extraData` the fields above encode.
    raw_extra_data: Option<Bytes>,
}

impl BlockCase {
    /// A valid block 5 on parent 4 moving the anchor from 110 to 111, signed by the default
    /// fallback keys, all of which committed the parent.
    fn ordinary(anchor_timestamp: u64) -> Self {
        let fallback = default_fallback().validator_set();
        Self {
            generation: 0,
            l1_0: 100,
            max_anchor_age: 7200,
            unsettled: params().unsettled_limit,
            parent_height: 4,
            parent_timestamp: anchor_timestamp - 2,
            parent_anchor: AnchorFacts::new(110, anchor_timestamp - 100, 2, 0),
            anchor: AnchorFacts::new(111, anchor_timestamp, 2, 0),
            height: 5,
            bft: anchor_timestamp - 1,
            timestamp: anchor_timestamp,
            fee_share: 100,
            extra_generation: 0,
            transactions: Vec::new(),
            parent_signers: fallback,
            flags: BTreeMap::new(),
            parent_post_state: BTreeMap::new(),
            block_post_state: BTreeMap::new(),
            miss_bitmap: 0,
            raw_extra_data: None,
        }
    }

    /// The devnet parameters with this case's U, unvalidated: some vectors set U = 1.
    fn params(&self) -> ChainParams {
        ChainParams { unsettled_limit: self.unsettled, ..params() }
    }

    fn parent(&self) -> ParentInfo {
        let p = params();
        ParentInfo {
            number: self.parent_height,
            hash: B256::repeat_byte(0x01),
            timestamp: self.parent_timestamp,
            gas_limit: p.block_gas_limit,
            gas_used: p.block_gas_limit / 2,
            base_fee: 10_000_000,
            difficulty: U256::ZERO,
            grandparent_timestamp: self.parent_timestamp.saturating_sub(4),
        }
    }

    /// The parent's signers in CometBFT order; empty at the start, which has no LastCommit.
    fn parent_set(&self) -> Vec<ValEntry> {
        if self.parent_height == 0 {
            return Vec::new();
        }
        comet_order(&self.parent_signers).expect("a valid parent signing set")
    }

    /// The generation's first block and every block that moves the anchor carry a witness.
    fn carries_anchor(&self) -> bool {
        self.parent_height == 0 || self.anchor.number != self.parent_anchor.number
    }

    /// Every field not set by the case is derived by the header rules.
    fn header(&self) -> Header {
        let parent = self.parent();
        let p = self.params();
        let base_fee = calculate_next_etna_block_eip4396_base_fee_for_parent(
            parent.number,
            parent.gas_limit,
            parent.gas_used,
            parent.timestamp,
            Some(parent.base_fee),
            parent.grandparent_timestamp,
            min_base_fee_for_chain(p.l2_chain_id),
        )
        .expect("the parent carries a base fee");
        let extra = self.raw_extra_data.clone().unwrap_or_else(|| {
            extra_data(self.fee_share, self.extra_generation, self.anchor.number, self.miss_bitmap)
        });
        Header {
            parent_hash: parent.hash,
            number: self.height,
            timestamp: self.timestamp,
            beneficiary: Address::repeat_byte(0x04),
            extra_data: extra,
            parent_beacon_block_root: Some(self.anchor.l1_state().root()),
            gas_limit: p.block_gas_limit,
            base_fee_per_gas: Some(base_fee),
            mix_hash: calculate_shasta_mix_hash(B256::from(parent.difficulty), self.height),
            withdrawals_root: Some(EMPTY_ROOT_HASH),
            blob_gas_used: Some(0),
            excess_blob_gas: Some(0),
            requests_hash: Some(EMPTY_REQUESTS_HASH),
            block_access_list_hash: Some(alloy_eips::eip7928::EMPTY_BLOCK_ACCESS_LIST_HASH),
            slot_number: Some(self.height),
            ommers_hash: EMPTY_OMMER_ROOT_HASH,
            nonce: B64::ZERO,
            ..Header::default()
        }
    }

    fn engine(&self) -> FixtureEngine {
        FixtureEngine {
            post_states: BTreeMap::from([
                (self.parent().hash, self.parent_post_state.clone()),
                (self.header().hash_slow(), self.block_post_state.clone()),
            ]),
        }
    }

    /// The `missBitmap` the client derives, as `ProcessProposal` and `FinalizeBlock` do.
    async fn derived_bitmap(&self) -> Result<u128, String> {
        let signers = self.parent_set();
        let addresses: Vec<Address> = signers.iter().map(|entry| entry.key.address()).collect();
        let committed: Vec<bool> = signers
            .iter()
            .map(|entry| self.flags.get(&entry.key).is_none_or(|f| *f == BlockIdFlag::Commit))
            .collect();
        let missing =
            missing_addresses(&addresses, &committed).expect("one flag per parent signer");
        let words = seat_words(&self.engine(), params().staking, self.parent().hash, &missing)
            .await
            .map_err(|error| format!("the seat words cannot be read: {error}"))?;
        Ok(miss_bitmap(&missing, |address| words[&address]))
    }

    #[allow(clippy::result_large_err, reason = "validate_block's own result")]
    async fn judge(&self) -> Result<Result<Validated, Rejection>, String> {
        let bitmap = self.derived_bitmap().await?;
        Ok(self.validate(bitmap))
    }

    #[allow(clippy::result_large_err, reason = "validate_block's own result")]
    fn validate(&self, miss_bitmap: u128) -> Result<Validated, Rejection> {
        let params = self.params();
        let genesis = GenesisRecord {
            config_hash: params.config_hash(),
            genesis_height: 0,
            l1_0: self.l1_0,
            genesis_hash: B256::repeat_byte(0x0e),
        };
        let (parent, parent_anchor) = (self.parent(), self.parent_anchor.anchor_state());
        let chain = ChainContext {
            recovery: None,
            genesis: &genesis,
            max_anchor_age: self.max_anchor_age,
            generation: self.generation,
            parent: &parent,
            anchor: &parent_anchor,
        };
        let env = EtnaEnvelope {
            block: ExecutionBlock {
                header: self.header(),
                transactions: self.transactions.clone(),
            },
            anchor: self.carries_anchor().then(|| self.anchor.witness()),
        };
        validate_block(&chain, &params, env, self.height, self.bft, miss_bitmap)
    }
}

fn unexpected(rejection: &Rejection) -> String {
    format!("rejected for a reason the vector does not vary: {rejection}")
}

struct FixtureEngine {
    /// Staking words by block hash; every absent slot is zero.
    post_states: BTreeMap<B256, BTreeMap<B256, U256>>,
}

#[async_trait::async_trait]
impl Engine for FixtureEngine {
    async fn check_capabilities(&self) -> Result<(), EngineError> {
        Err(EngineError::BadReply("unexpected check_capabilities".into()))
    }

    async fn build_block(
        &self,
        _: B256,
        _: TaikoPayloadAttributes,
    ) -> Result<ExecutionBlock, EngineError> {
        Err(EngineError::BadReply("unexpected build_block".into()))
    }

    async fn new_payload(&self, _: &ExecutionBlock) -> Result<PayloadVerdict, EngineError> {
        Err(EngineError::BadReply("unexpected new_payload".into()))
    }

    async fn forkchoice(&self, _: B256, _: B256, _: B256) -> Result<PayloadVerdict, EngineError> {
        Err(EngineError::BadReply("unexpected forkchoice".into()))
    }

    async fn finalized_header(&self) -> Result<Option<Header>, EngineError> {
        Err(EngineError::Setup("fixture has no finalized boundary".into()))
    }

    async fn storage_at(
        &self,
        address: Address,
        slots: &[B256],
        hash: B256,
    ) -> Result<Vec<U256>, EngineError> {
        if address != params().staking {
            return Err(EngineError::BadReply(format!("unexpected storage read of {address}")));
        }
        let words = self.post_states.get(&hash).ok_or_else(|| {
            EngineError::BadReply(format!("no post-state of block {hash} in the fixture"))
        })?;
        Ok(slots.iter().map(|slot| words.get(slot).copied().unwrap_or_default()).collect())
    }

    async fn historical_state_available(&self, _: B256) -> Result<bool, EngineError> {
        Err(EngineError::Setup("fixture has no historical state".into()))
    }

    async fn header_by_number(&self, _: u64) -> Result<Option<Header>, EngineError> {
        Err(EngineError::BadReply("unexpected header_by_number".into()))
    }

    async fn latest_header(&self) -> Result<Option<Header>, EngineError> {
        Err(EngineError::BadReply("unexpected latest_header".into()))
    }
}

/// The `keyToSeat` words and the power-1 seat `records` a vector's post-state names.
fn post_state(value: &Value) -> BTreeMap<B256, U256> {
    let mut words = BTreeMap::new();
    for (name, word) in value["keyToSeat"].as_object().expect("keyToSeat") {
        words.insert(key_to_seat_slot(named_key(name).address()), u256_of(word));
    }
    for (seat, name) in value.get("records").and_then(Value::as_object).into_iter().flatten() {
        let key = named_key(name.as_str().expect("a key name"));
        let seat = seat.parse().expect("a seat number");
        words.extend(record_slots(seat).into_iter().zip(record_words(key, 1)));
    }
    words
}

fn block_id_flag(value: &Value) -> BlockIdFlag {
    match value.as_str() {
        Some("commit") => BlockIdFlag::Commit,
        Some("absent") => BlockIdFlag::Absent,
        Some("nil") => BlockIdFlag::Nil,
        other => panic!("unknown LastCommit flag {other:?}"),
    }
}

/// The derived `missBitmap`, and whether a header carrying the vector's bitmap or whole
/// `extraData` is valid.
async fn miss_bitmap_client(input: &Value) -> Decision {
    let mut case = BlockCase::ordinary(1_700_000_000);
    case.parent_signers = members(&input["parentSigners"]);
    if input["firstBlock"] == true {
        if !case.parent_signers.is_empty() {
            return Err("the start has no signers".into());
        }
        (case.parent_height, case.height) = (0, 1);
    }
    let last_commit = input["lastCommit"].as_object().expect("lastCommit");
    let listed: Vec<ConsensusKey> = last_commit.keys().map(|name| named_key(name)).collect();
    if listed != case.parent_signers.iter().map(|(key, _)| *key).collect::<Vec<_>>() {
        return Err("the LastCommit does not list exactly the parent signers".into());
    }
    case.flags = last_commit
        .iter()
        .map(|(name, flag)| (named_key(name), block_id_flag(flag)))
        .filter(|(_, flag)| *flag != BlockIdFlag::Commit)
        .collect();
    case.parent_post_state = post_state(&input["parentPostState"]);
    case.block_post_state = input.get("blockPostState").map(post_state).unwrap_or_default();
    match (input.get("missBitmap"), input.get("extraData")) {
        (Some(bitmap), None) => case.miss_bitmap = u128_of(bitmap),
        (None, Some(raw)) => {
            let raw = hex::decode(raw.as_str().expect("extraData hex")).expect("extraData hex");
            case.raw_extra_data = Some(raw.into());
        }
        _ => return Err("the header needs exactly one of missBitmap and extraData".into()),
    }
    let derived = case.derived_bitmap().await?;
    let raw = case.raw_extra_data.is_some();
    let valid = match case.validate(derived) {
        Ok(_) => true,
        Err(Rejection::Rule(RuleViolation::MissBitmap { .. })) => false,
        Err(Rejection::Rule(
            RuleViolation::ExtraDataLength { .. } | RuleViolation::ExtraDataTooShort { .. },
        )) if raw => false,
        Err(Rejection::Rule(RuleViolation::HeaderField { field, .. }))
            if raw && field == "extra_data" =>
        {
            false
        }
        Err(other) => return Err(unexpected(&other)),
    };
    Ok(json!({"missBitmap": format!("{derived:#x}"), "valid": valid}))
}

#[tokio::test]
async fn miss_bitmap_vectors() {
    run_family("miss_bitmap", miss_bitmap_client).await;
}

/// The staking words of a vector's candidate snapshot; unlisted records are empty.
fn snapshot_state(snapshot: &Value) -> BTreeMap<B256, U256> {
    let mut records = [[U256::ZERO; 2]; RECORD_COUNT];
    for record in snapshot["records"].as_array().expect("records") {
        if let Some(seats) = record["seats"].as_str() {
            for seat in span(seats) {
                records[seat as usize] =
                    record_words(named_key(&format!("C{seat}")), u64_of(&record["power"]));
            }
            continue;
        }
        let seat = u64_of(&record["seat"]) as usize;
        records[seat] = match record.get("words") {
            Some(words) => [u256_of(&words[0]), u256_of(&words[1])],
            None => {
                let key = named_key(record["key"].as_str().expect("a key name"));
                let [x, mut packed] = record_words(key, u64_of(&record["power"]));
                if let Some(prefix) = record.get("prefix") {
                    packed = (packed & !U256::from(0xff)) | U256::from(u64_of(prefix));
                }
                if let Some(bits) = record.get("orPacked") {
                    packed |= u256_of(bits);
                }
                [x, packed]
            }
        };
    }
    let header = [u256_of(&snapshot["snapshotHeight"]), u256_of(&snapshot["totalStake"])];
    let values = header.into_iter().chain(records.into_iter().flatten());
    snapshot_slots().into_iter().zip(values).collect()
}

fn anchor_proving(value: &Value, base: AnchorFacts) -> AnchorFacts {
    AnchorFacts {
        min_total_stake: u256_of(&value["minTotalStake"]),
        fallback_keys: fallback_list(value["fallbackKeys"].as_str().expect("fallbackKeys")),
        ..base
    }
}

/// The sets that sign H + 2, H + 3, …, decided as `FinalizeBlock(H)` does: one block per
/// snapshot from height H on.
async fn candidate_client(input: &Value) -> Decision {
    let height = u64_of(&input["height"]);
    let ordinary = BlockCase::ordinary(1_700_000_000);
    let mut anchor = anchor_proving(&input["anchor"], ordinary.anchor.clone());
    let mut parent_anchor = match input.get("parentAnchor") {
        _ if input["inheritsAnchor"] == true => anchor.clone(),
        Some(parent) => anchor_proving(parent, ordinary.parent_anchor.clone()),
        None => AnchorFacts {
            fallback_keys: anchor.fallback_keys.clone(),
            min_total_stake: anchor.min_total_stake,
            ..ordinary.parent_anchor.clone()
        },
    };
    let mut served = BTreeMap::new();
    for facts in [&parent_anchor, &anchor] {
        served.insert(facts.anchor_state().hash, facts.fallback_keys.clone());
    }
    if let Some(list) = input.get("servedList") {
        let list = fallback_list(list.as_str().expect("servedList"));
        served.insert(anchor.anchor_state().hash, list);
    }
    let mut l1 = ListL1 {
        served,
        logged: vec![parent_anchor.fallback_keys.clone(), anchor.fallback_keys.clone()],
    };

    let mut signs = Vec::new();
    for (offset, snapshot) in (0..).zip(input["snapshots"].as_array().expect("snapshots")) {
        let h = height + offset;
        if let Some(minimum) = snapshot.get("minTotalStake") {
            parent_anchor = anchor.clone();
            anchor.number += 1;
            anchor.timestamp += 12;
            anchor.min_total_stake = u256_of(minimum);
            l1.served.insert(anchor.anchor_state().hash, anchor.fallback_keys.clone());
        }
        let case = BlockCase {
            height: h,
            parent_height: h - 1,
            parent_anchor: parent_anchor.clone(),
            anchor: anchor.clone(),
            block_post_state: snapshot_state(snapshot),
            ..BlockCase::ordinary(anchor.timestamp)
        };
        let validated = case.judge().await?.map_err(|rejection| unexpected(&rejection))?;
        let facts = &validated.anchor;
        let (min_total_stake, list) = (facts.inbox.min_total_stake, facts.inbox.fallback_keys_hash);
        let keys = fetch_fallback_keys(&l1, params().inbox, list, facts.hash, facts.number, 0)
            .await
            .map_err(|error| format!("no fallback key list: {error}"))?;
        let hash = validated.block.header.hash_slow();
        let words = staking_words(&case.engine(), params().staking, hash, h, min_total_stake)
            .await
            .map_err(|error| format!("the snapshot cannot be read: {error}"))?;
        let set = committee::decide(h, &words, min_total_stake, &keys);
        signs.push(json!({"source": set.source, "members": render(&set.members)}));
    }
    Ok(json!({"signs": signs}))
}

#[tokio::test]
async fn candidate_vectors() {
    run_family("candidate", candidate_client).await;
}

/// The app hash of a fixed block hash and validator-state hash matches the shared vector.
#[test]
fn app_hash_matches_29b_g() {
    let block_hash = B256::repeat_byte(0x11);
    let val_state_hash =
        alloy_primitives::b256!("368f341ba9eb8b6d6cadbd5b944daed7ed417b273d1257911a7fd18320f2a81b");
    assert_eq!(
        abci::valstate::app_hash(block_hash, val_state_hash),
        alloy_primitives::b256!("381ceb5a317bd34b0b19b9972191a994c384b4873a3694cfd46cb155c7d8b451")
    );
}
