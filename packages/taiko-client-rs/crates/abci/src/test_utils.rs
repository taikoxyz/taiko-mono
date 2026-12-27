//! Shared test builders (compiled only under `cfg(test)`).
//!
//! [`TestState`] builds real tries, so its witnesses carry genuine EIP-1186 proofs;
//! [`InboxStorage`] packs Inbox words as [`crate::l1::layout`] lays them out.

use std::{
    collections::BTreeMap,
    sync::{Arc, Mutex},
};

use alloy_consensus::Header;
use alloy_primitives::{Address, B256, Bytes, U256, keccak256};
use alloy_trie::{
    HashBuilder, Nibbles, TrieAccount,
    proof::{ProofNodes, ProofRetainer},
};

use crate::{
    config::ChainParamsExt,
    envelope::AnchorWitness,
    l1::{header::RawL1Header, layout::inbox},
    types::{AccountWitness, GenesisRecord, StorageProof},
};

/// The vectors that the Etna model generates (`testdata/etna_current_conformance`).
pub(crate) mod conformance;
mod fixture;
mod mocks;
pub(crate) mod vectors;

pub(crate) use fixture::{
    Fixture, GenesisSpec, RECOVERY_MAX_ANCHOR_AGE, Recovery, commit_info, committed_block,
    extended_commit_info, inbox_words_state, init_chain_request, recovery_fixture, test_options,
};
pub(crate) use mocks::{EngineCall, L1Call, MockEngine, MockL1, simple_block};

/// `(address, nonce, balance, code_hash, storage)`; zero values are absent slots and the last
/// duplicate wins.
pub(crate) type AccountSpec = (Address, u64, U256, B256, Vec<(B256, U256)>);

/// One account with its non-zero storage.
#[derive(Clone, Debug)]
struct TestAccount {
    trie: TrieAccount,
    storage: BTreeMap<B256, U256>,
}

impl TestAccount {
    /// Storage-trie leaves: `keccak256(slot) -> rlp(value)` for every non-zero slot.
    fn storage_leaves(&self) -> BTreeMap<B256, Vec<u8>> {
        self.storage
            .iter()
            .map(|(slot, value)| (keccak256(slot), alloy_rlp::encode(value)))
            .collect()
    }
}

/// An in-memory L1 state with real MPT roots and proofs.
#[derive(Clone, Debug)]
pub(crate) struct TestState {
    accounts: BTreeMap<Address, TestAccount>,
    state_root: B256,
}

impl TestState {
    /// Builds the storage tries and the account trie for `accounts`.
    pub(crate) fn new(accounts: Vec<AccountSpec>) -> Self {
        let accounts: BTreeMap<Address, TestAccount> = accounts
            .into_iter()
            .map(|(address, nonce, balance, code_hash, slots)| {
                let mut storage = BTreeMap::new();
                for (slot, value) in slots {
                    if value.is_zero() {
                        storage.remove(&slot);
                    } else {
                        storage.insert(slot, value);
                    }
                }
                let trie = TrieAccount { nonce, balance, storage_root: B256::ZERO, code_hash };
                let mut account = TestAccount { trie, storage };
                account.trie.storage_root = build_trie(&account.storage_leaves(), vec![]).0;
                (address, account)
            })
            .collect();
        let state_root = build_trie(&account_leaves(&accounts), vec![]).0;
        Self { accounts, state_root }
    }

    /// The state root over every account.
    pub(crate) fn state_root(&self) -> B256 {
        self.state_root
    }

    /// Whether `address` is part of the state.
    pub(crate) fn has_account(&self, address: Address) -> bool {
        self.accounts.contains_key(&address)
    }

    /// An EIP-1186 witness for `address` and `slots`, as `eth_getProof` would return it.
    pub(crate) fn witness(&self, address: Address, slots: &[B256]) -> AccountWitness {
        let account = self.accounts.get(&address).expect("address is part of the test state");

        let account_key = keccak256(address);
        let (_, account_nodes) =
            build_trie(&account_leaves(&self.accounts), vec![Nibbles::unpack(account_key)]);

        let storage_keys = slots.iter().map(|slot| Nibbles::unpack(keccak256(slot))).collect();
        let (_, storage_nodes) = build_trie(&account.storage_leaves(), storage_keys);

        AccountWitness {
            address,
            nonce: account.trie.nonce,
            balance: account.trie.balance,
            storage_root: account.trie.storage_root,
            code_hash: account.trie.code_hash,
            account_proof: proof_for(&account_nodes, account_key),
            storage: slots
                .iter()
                .map(|slot| StorageProof {
                    slot: *slot,
                    value: account.storage.get(slot).copied().unwrap_or_default(),
                    proof: proof_for(&storage_nodes, keccak256(slot)),
                })
                .collect(),
        }
    }

    pub(crate) fn absent_witness(&self, address: Address, slots: &[B256]) -> AccountWitness {
        assert!(!self.has_account(address));
        let key = keccak256(address);
        let (_, nodes) = build_trie(&account_leaves(&self.accounts), vec![Nibbles::unpack(key)]);
        let zero = |slot: &B256| StorageProof { slot: *slot, value: U256::ZERO, proof: vec![] };
        AccountWitness {
            address,
            nonce: 0,
            balance: U256::ZERO,
            storage_root: alloy_trie::EMPTY_ROOT_HASH,
            code_hash: B256::ZERO,
            account_proof: proof_for(&nodes, key),
            storage: slots.iter().map(zero).collect(),
        }
    }
}

/// Account-trie leaves: `keccak256(address) -> rlp(TrieAccount)`.
fn account_leaves(accounts: &BTreeMap<Address, TestAccount>) -> BTreeMap<B256, Vec<u8>> {
    accounts
        .iter()
        .map(|(address, account)| (keccak256(address), alloy_rlp::encode(account.trie)))
        .collect()
}

/// Builds a trie over `leaves`, retaining the proof nodes on the paths to `targets`.
pub(crate) fn build_trie(
    leaves: &BTreeMap<B256, Vec<u8>>,
    targets: Vec<Nibbles>,
) -> (B256, ProofNodes) {
    let mut builder = HashBuilder::default().with_proof_retainer(ProofRetainer::new(targets));
    for (key, value) in leaves {
        builder.add_leaf(Nibbles::unpack(key), value);
    }
    let root = builder.root();
    (root, builder.take_proof_nodes())
}

/// The proof nodes on the path to `key`, root first.
pub(crate) fn proof_for(nodes: &ProofNodes, key: B256) -> Vec<Bytes> {
    nodes.matching_nodes_sorted(&Nibbles::unpack(key)).into_iter().map(|(_, node)| node).collect()
}

/// The Inbox's storage as [`crate::l1::layout::inbox`] lays it out, before packing into words.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct InboxStorage {
    /// Slot 251, `uint48` at bits 0–47.
    pub(crate) recovery_generation: u64,
    /// Slot 253, `uint48` at bits 0–47.
    pub(crate) last_checkpoint_height: u64,
    /// Slot 254, `bytes32`.
    pub(crate) last_checkpoint_hash: B256,
    /// Authenticated Comet block hash in the checkpoint landing record.
    pub(crate) last_checkpoint_comet_hash: B256,
    /// Slot 252, generation 0's record (slot 258) and S's landing record (slot 257); `None`
    /// leaves them uninitialized. At a checkpoint at S, S's record is the checkpoint's.
    pub(crate) genesis: Option<GenesisRecord>,
    /// The generation record's fourth word, written with `genesis`.
    pub(crate) generation_keys_hash: B256,
    /// The generation record's fifth word, written with `genesis`.
    pub(crate) generation_max_anchor_age: u64,
    /// Slot 255, `fallbackKeysHash`, a whole `bytes32`.
    pub(crate) fallback_keys_hash: B256,
    /// Slot 256, `minTotalStake`, a whole `uint256`.
    pub(crate) min_total_stake: U256,
}

impl InboxStorage {
    /// An Inbox right after genesis, with a minimum total stake of 2^256 − 1 so no candidate is
    /// usable.
    pub(crate) fn genesis(genesis: GenesisRecord, fallback_keys_hash: B256) -> Self {
        Self {
            recovery_generation: 0,
            last_checkpoint_height: genesis.genesis_height,
            last_checkpoint_hash: genesis.genesis_hash,
            last_checkpoint_comet_hash: B256::ZERO,
            genesis: Some(genesis),
            generation_keys_hash: fallback_keys_hash,
            generation_max_anchor_age: SAMPLE_MAX_ANCHOR_AGE,
            fallback_keys_hash,
            min_total_stake: U256::MAX,
        }
    }

    /// The `(slot, word)` pairs of this storage, packed low-order-first like Solidity.
    pub(crate) fn slots(&self) -> Vec<(B256, U256)> {
        let mut slots = vec![
            (inbox::slot(inbox::RECOVERY_GENERATION), U256::from(self.recovery_generation)),
            (inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT), U256::from(self.last_checkpoint_height)),
            (inbox::slot(inbox::LAST_CHECKPOINT_HASH), self.last_checkpoint_hash.into()),
            (inbox::slot(inbox::FALLBACK_KEYS_HASH), self.fallback_keys_hash.into()),
            (inbox::slot(inbox::MIN_TOTAL_STAKE), self.min_total_stake),
        ];
        let start = self.genesis.as_ref().map(|a| a.genesis_height);
        let packed = if start == Some(self.last_checkpoint_height) {
            U256::from(self.last_checkpoint_height)
        } else {
            U256::from(self.last_checkpoint_height.saturating_sub(6)) |
                (U256::from(self.recovery_generation) << 48)
        };
        let landing = inbox::landing_record_slots(self.last_checkpoint_height);
        slots.extend([
            (landing[0], packed),
            (landing[1], self.last_checkpoint_hash.into()),
            (landing[2], self.last_checkpoint_comet_hash.into()),
        ]);
        if let Some(a) = &self.genesis {
            let record_slots = inbox::generation_slots(0);
            slots.extend([
                (record_slots[0], U256::from(a.genesis_height)),
                (record_slots[1], U256::from(a.l1_0)),
                (record_slots[2], U256::from(1_760_000_000u64 + 12 * a.l1_0)),
                (record_slots[3], self.generation_keys_hash.into()),
                (record_slots[4], U256::from(self.generation_max_anchor_age)),
            ]);
            if a.genesis_height != self.last_checkpoint_height {
                let start_slots = inbox::landing_record_slots(a.genesis_height);
                slots.extend([
                    (start_slots[0], U256::from(a.genesis_height)),
                    (start_slots[1], a.genesis_hash.into()),
                    (start_slots[2], U256::ZERO),
                ]);
            }
            slots.push((inbox::slot(inbox::CONFIG_HASH), a.config_hash.into()));
        }
        slots
    }
}

/// The `extraData` of an Etna block with no missing signers.
pub(crate) fn extra_data(generation: u64, anchor: u64) -> Bytes {
    crate::rules::encode_extra_data(&crate::rules::ExtraData {
        basefee_sharing_pctg: crate::rules::BASEFEE_SHARING_PCTG,
        generation,
        anchor,
        miss_bitmap: 0,
    })
    .expect("fits uint48")
}

pub(crate) const SAMPLE_MAX_ANCHOR_AGE: u64 = 7_200;

/// A sample genesis record with the devnet configuration hash.
pub(crate) fn sample_genesis_record() -> GenesisRecord {
    GenesisRecord {
        config_hash: crate::config::ChainParams::builtin(
            protocol::shasta::constants::TAIKO_DEVNET_CHAIN_ID,
        )
        .unwrap()
        .config_hash(),
        genesis_height: 0,
        l1_0: 64,
        genesis_hash: B256::repeat_byte(0x48),
    }
}

/// An L1 header template; the witness builders set its `state_root`.
pub(crate) fn l1_header(number: u64, timestamp: u64) -> Header {
    Header {
        parent_hash: B256::repeat_byte(0x01),
        beneficiary: Address::repeat_byte(0x02),
        number,
        timestamp,
        gas_limit: 36_000_000,
        gas_used: 21_000,
        base_fee_per_gas: Some(7),
        ..Header::default()
    }
}

/// The RLP list of the encoded `items`.
pub(crate) fn rlp_list(items: &[Vec<u8>]) -> Vec<u8> {
    let payload = items.concat();
    let mut out = Vec::new();
    alloy_rlp::Header { list: true, payload_length: payload.len() }.encode(&mut out);
    out.extend_from_slice(&payload);
    out
}

/// `header`'s RLP list with `extra` items appended, as a newer L1 fork serves it.
pub(crate) fn raw_with_fields(header: &Header, extra: &[Vec<u8>]) -> Vec<u8> {
    let encoded = alloy_rlp::encode(header);
    let fields = alloy_rlp::Header::decode_bytes(&mut encoded.as_slice(), true)
        .expect("an alloy header encodes as a list");
    rlp_list(&[[fields.to_vec()].as_slice(), extra].concat())
}

/// `header`'s RLP with two fields of a future L1 fork appended.
pub(crate) fn raw_with_future_fields(header: &Header) -> Bytes {
    let hash = alloy_rlp::encode(B256::repeat_byte(0xba));
    raw_with_fields(header, &[hash, alloy_rlp::encode(0x0102_0304u64), vec![0xc0]]).into()
}

/// `raw` re-encoded after `edit`; `raw` must hold only fields alloy knows.
pub(crate) fn edit_l1_header(raw: &RawL1Header, edit: impl FnOnce(&mut Header)) -> RawL1Header {
    let mut header: Header =
        alloy_rlp::Decodable::decode(&mut raw.raw().as_ref()).expect("an alloy header");
    edit(&mut header);
    RawL1Header::from(&header)
}

/// Filler accounts so account proofs walk through branch nodes.
pub(crate) fn filler_accounts() -> Vec<AccountSpec> {
    (1..=16u8)
        .map(|i| {
            (
                Address::repeat_byte(0xf0 ^ i),
                u64::from(i),
                U256::from(i),
                keccak256([i]),
                vec![(B256::from(U256::from(i)), U256::from(i))],
            )
        })
        .collect()
}

/// An anchor witness for the Inbox at `inbox_address` in `state`.
pub(crate) fn anchor_witness_in(
    state: &TestState,
    inbox_address: Address,
    mut header: Header,
) -> AnchorWitness {
    header.state_root = state.state_root();
    AnchorWitness {
        l1_header: RawL1Header::from(&header),
        inbox: state.witness(inbox_address, &inbox::anchor_slots()),
    }
}

/// Captures every log line emitted on the current thread while alive, without colours.
pub(crate) struct LogCapture {
    /// The formatted lines so far.
    lines: Arc<Mutex<Vec<u8>>>,
    /// Keeps the capturing subscriber the thread's default.
    _guard: tracing::subscriber::DefaultGuard,
}

impl LogCapture {
    /// Starts capturing at every level.
    pub(crate) fn start() -> Self {
        let lines = Arc::new(Mutex::new(Vec::new()));
        let sink = Arc::clone(&lines);
        let subscriber = tracing_subscriber::fmt()
            .with_ansi(false)
            .with_max_level(tracing::Level::TRACE)
            .with_writer(move || LogSink(Arc::clone(&sink)))
            .finish();
        Self { lines, _guard: tracing::subscriber::set_default(subscriber) }
    }

    /// The lines captured so far.
    pub(crate) fn text(&self) -> String {
        String::from_utf8_lossy(&self.lines.lock().expect("log capture lock")).into_owned()
    }

    /// The captured lines logged at `level` (e.g. `"ERROR"`).
    pub(crate) fn at(&self, level: &str) -> Vec<String> {
        let marker = format!(" {level} ");
        self.text().lines().filter(|line| line.contains(&marker)).map(str::to_owned).collect()
    }
}

/// The writer [`LogCapture`]'s subscriber formats into.
struct LogSink(Arc<Mutex<Vec<u8>>>);

impl std::io::Write for LogSink {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0.lock().expect("log capture lock").extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

/// Set in the child process [`in_own_process`] re-runs a test in.
const OWN_PROCESS_ENV: &str = "ABCI_TEST_OWN_PROCESS";

/// Whether the test runs alone in its process, so Prometheus collectors see no other test.
/// Otherwise re-runs it in a child process, asserts it passed, and returns false: return at once.
pub(crate) fn in_own_process(module: &str, test: &str) -> bool {
    let nextest = std::env::var("NEXTEST_EXECUTION_MODE").is_ok_and(|m| m == "process-per-test");
    if nextest || std::env::var_os(OWN_PROCESS_ENV).is_some() {
        return true;
    }
    let path = module.split_once("::").map_or(module, |(_, path)| path);
    let name = format!("{path}::{test}");
    let output = std::process::Command::new(std::env::current_exe().expect("test binary path"))
        .args(["--exact", &name, "--nocapture"])
        .env(OWN_PROCESS_ENV, "1")
        .output()
        .expect("the child test process spawns");
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        output.status.success(),
        "{name} failed in its own process\nstdout:\n{stdout}\nstderr:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    // libtest exits 0 when the filter matches nothing, so check that the child ran the test.
    assert!(stdout.contains("1 passed"), "the child did not run {name}\nstdout:\n{stdout}");
    false
}

/// Deterministic valid consensus key derived from a nonzero test scalar.
pub(crate) fn test_key(seed: u64) -> crate::key::ConsensusKey {
    let scalar = U256::from(seed.saturating_add(1)).to_be_bytes::<32>();
    let key = k256::SecretKey::from_slice(&scalar).unwrap();
    use k256::elliptic_curve::sec1::ToEncodedPoint;
    crate::key::ConsensusKey::from_slice(key.public_key().to_encoded_point(true).as_bytes())
        .unwrap()
}

/// The fallback key list of the [`test_key`]s of `seeds`, in ascending order.
pub(crate) fn fallback_list(seeds: &[u64]) -> crate::fallback::FallbackKeys {
    let mut keys: Vec<_> = seeds.iter().map(|seed| test_key(*seed)).collect();
    keys.sort();
    crate::fallback::FallbackKeys::new(keys).expect("distinct test keys form a list")
}

/// Makes the Inbox `inbox` of `l1` answer `getFallbackKeys()` with `keys` at every block hash.
pub(crate) fn serve_fallback_keys(
    l1: &MockL1,
    inbox: Address,
    keys: &crate::fallback::FallbackKeys,
) {
    use alloy_sol_types::SolCall;
    l1.state().call_answers.insert(
        (inbox, crate::fallback::getFallbackKeysCall {}.abi_encode().into()),
        keys.abi_encode().into(),
    );
}

/// Reads one HTTP request with a `content-length` from `socket`; returns its JSON body.
pub(crate) async fn read_request(socket: &mut tokio::net::TcpStream) -> serde_json::Value {
    use tokio::io::AsyncReadExt;

    let mut request = Vec::new();
    loop {
        let mut buf = [0u8; 4096];
        let n = socket.read(&mut buf).await.unwrap();
        assert_ne!(n, 0);
        request.extend_from_slice(&buf[..n]);
        if let Some(end) = request.windows(4).position(|w| w == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&request[..end]).to_lowercase();
            let len = head.lines().find_map(|l| l.strip_prefix("content-length:")).unwrap();
            let len = len.trim().parse::<usize>().unwrap();
            if request.len() >= end + 4 + len {
                return serde_json::from_slice(&request[end + 4..end + 4 + len]).unwrap();
            }
        }
    }
}

/// An [`RpcL1Source`](crate::l1::RpcL1Source) whose node answers one request with `result`; the
/// handle yields the request.
pub(crate) async fn json_rpc_server(
    result: serde_json::Value,
) -> (crate::l1::RpcL1Source, tokio::task::JoinHandle<serde_json::Value>) {
    use alloy_provider::ProviderBuilder;
    use tokio::io::AsyncWriteExt;

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap()).parse().unwrap();
    let handle = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let body = read_request(&mut socket).await;
        let mut response = serde_json::json!({"jsonrpc":"2.0", "id":body["id"]});
        response.as_object_mut().unwrap().extend(result.as_object().unwrap().clone());
        let response = response.to_string();
        socket.write_all(format!("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}", response.len(), response).as_bytes()).await.unwrap();
        body
    });
    (crate::l1::RpcL1Source::new(ProviderBuilder::default().connect_http(url)), handle)
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy_primitives::b256;

    fn word(slots: &[(B256, U256)], slot: B256) -> U256 {
        slots.iter().find(|(s, _)| *s == slot).map(|(_, v)| *v).expect("slot is packed")
    }

    #[test]
    fn inbox_storage_packing_matches_hand_written_words() {
        let genesis = GenesisRecord {
            config_hash: B256::repeat_byte(0x44),
            genesis_height: 0x11,
            l1_0: 0x2222,
            genesis_hash: B256::repeat_byte(0x55),
        };
        let storage = InboxStorage {
            recovery_generation: 0x0102,
            last_checkpoint_height: 0x0a0b_0c0d,
            last_checkpoint_hash: B256::repeat_byte(0x77),
            last_checkpoint_comet_hash: B256::ZERO,
            generation_max_anchor_age: 0x1c20,
            ..InboxStorage::genesis(genesis, B256::repeat_byte(0x99))
        };
        let slots = storage.slots();
        let at = |n| B256::from(word(&slots, inbox::slot(n)));

        assert_eq!(
            at(inbox::RECOVERY_GENERATION),
            b256!("0000000000000000000000000000000000000000000000000000000000000102")
        );
        assert_eq!(
            at(inbox::LAST_CHECKPOINT_HEIGHT),
            b256!("000000000000000000000000000000000000000000000000000000000a0b0c0d")
        );
        let record = inbox::generation_slots(0).map(|slot| B256::from(word(&slots, slot)));
        assert_eq!(
            record[0],
            b256!("0000000000000000000000000000000000000000000000000000000000000011")
        );
        assert_eq!(
            record[1],
            b256!("0000000000000000000000000000000000000000000000000000000000002222")
        );
        assert_eq!(
            record[4],
            b256!("0000000000000000000000000000000000000000000000000000000000001c20")
        );
        let landing = inbox::landing_record_slots(0x0a0b_0c0d);
        assert_eq!(
            B256::from(word(&slots, landing[0])),
            b256!("000000000000000000000000000000000000000000000000010200000a0b0c07")
        );
        let start = inbox::landing_record_slots(0x11).map(|slot| B256::from(word(&slots, slot)));
        assert_eq!(
            start[0],
            b256!("0000000000000000000000000000000000000000000000000000000000000011")
        );
        assert_eq!(start[1], B256::repeat_byte(0x55));
        assert_eq!(at(inbox::FALLBACK_KEYS_HASH), B256::repeat_byte(0x99));
        assert_eq!(at(inbox::MIN_TOTAL_STAKE), B256::repeat_byte(0xff));
        assert_eq!(slots.len(), 5 + 3 + 5 + 3 + 1);
    }
}
