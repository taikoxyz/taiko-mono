//! The planter: writes Etna Inbox state into anvil following `abci::l1::layout`.
//!
//! Writes are real transactions, not `anvil_setStorageAt`: anvil stores block `n`'s historical
//! state when it starts mining block `n + 1`, so an out-of-band `anvil_setStorageAt` made in
//! between leaks into block `n`'s state, and `eth_getProof` / `eth_getStorageAt` at `n` then
//! disagree with `n`'s header `stateRoot`. [`Planter::install`] therefore places a tiny
//! storage-setter contract ([`setter_code`]) at the Inbox address once, before the genesis block,
//! and every later write is a transaction to it from anvil's first dev account.
//!
//! anvil also keeps every zero `SSTORE` as an explicit zero leaf, so zeros are never written:
//! a zero for a slot that reads zero is skipped and clearing a non-zero slot is an error.
//!
//! As the Inbox holds the setter, forced inclusion entries cannot be submitted through
//! `saveForcedInclusion`: [`Planter::plant_forced_transaction`] writes an entry's slots instead,
//! and emits the admission event in the same mined transaction. Likewise a fallback key list is
//! planted through the setter's `plantFallbackKeys` ([`Planter::plant_fallback_keys`]), which
//! writes its hash at slot 278, serves it from `getFallbackKeys()` and emits
//! `FallbackKeysUpdated`, as the Inbox's `setFallbackKeys` does.

use std::{sync::Arc, time::Duration};

use abci::{GenerationTiming, GenesisRecord, fallback::FallbackKeys, l1::layout::inbox};
use alloy::sol_types::SolCall;
use alloy_eips::{BlockId, BlockNumberOrTag};
alloy::sol!(InboxSetter, "contracts/InboxSetter.json");
use alloy_primitives::{Address, B256, Bytes, U256, address, keccak256};
use alloy_provider::{Provider, RootProvider};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use tokio::sync::{Mutex, OwnedMutexGuard};

use crate::{
    l1::{anvil_request, block_number, mine_l1_blocks, set_interval_mining},
    wait::wait_until,
};

/// Generated runtime for atomic forced-transaction admission and raw storage fallback.
fn setter_code() -> Bytes {
    let artifact: Value = serde_json::from_str(include_str!("../contracts/InboxSetter.json"))
        .expect("generated artifact");
    artifact["deployedBytecode"]["object"].as_str().expect("runtime").parse().expect("runtime hex")
}

/// The setter's `plantFallbackKeys(keys)` calldata: its selector, then `abi.encode(keys)` as
/// etna-core encodes the list.
fn fallback_keys_input(keys: &FallbackKeys) -> Bytes {
    [&InboxSetter::plantFallbackKeysCall::SELECTOR[..], &keys.abi_encode()].concat().into()
}

/// anvil's first dev account (unlocked), the sender of every planting transaction.
const SENDER: Address = address!("f39Fd6e51aad88F6F4ce6aB8827279cffFb92266");

/// Deadline for a planting transaction's receipt.
const RECEIPT_TIMEOUT: Duration = Duration::from_secs(30);

/// The fee recorded in every planted forced inclusion entry: 0.001 ETH, in gwei.
const FORCED_INCLUSION_FEE_GWEI: u64 = 1_000_000;

/// The mask of a `uint48` field of the forced inclusion queue's head/tail word.
const U48_MASK: u64 = (1 << 48) - 1;

/// One calldata entry admitted by a real mined setter transaction.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PlantedEntry {
    /// Queue index.
    pub index: u64,
    /// Hash of the exact admission bytes.
    pub tx_hash: B256,
    /// L1 submission timestamp.
    pub timestamp: u64,
    /// L1 block containing the matching event.
    pub l1_block: u64,
}

/// Inbox values to write; `None` / empty fields are left untouched.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct InboxValues {
    /// `status` (slot 258, exposed by the compatibility `migrationState` getter).
    pub status: Option<u8>,
    /// `recoveryGeneration` (slot 268).
    pub recovery_generation: Option<u64>,
    /// `lastCheckpoint` `(height, blockHash)` (slots 270, 271).
    pub last_checkpoint: Option<(u64, B256)>,
    /// Native Comet hash in the checkpoint landing record.
    pub checkpoint_comet_hash: Option<B256>,
    /// The genesis record: the start write (slots 272–274, `S | L1_0 << 48` in 272), the
    /// configuration hash (slot 269) and generation 0's origin start height and L1 block
    /// (slot 290).
    pub genesis: Option<GenesisRecord>,
    /// The forced inclusion delay and maximum anchor age, packed into slot 282 and, with
    /// `genesis`, into generation 0's origin record's fifth word, which the start write copies
    /// from slot 282.
    pub timing: Option<GenerationTiming>,
    /// The fallback key list, planted through the setter's `plantFallbackKeys` (see
    /// [`Planter::plant_fallback_keys`]), which writes its hash whole at slot 278, as anchor
    /// witnesses prove it; with `genesis`, its hash is also generation 0's origin record's fourth
    /// word, which the start write takes from slot 278.
    pub fallback_keys: Option<FallbackKeys>,
    /// `minTotalStake` at slot 279, the whole word, as anchor witnesses prove it.
    pub min_total_stake: Option<U256>,
}

impl InboxValues {
    /// The raw `(slot, value)` writes of the present fields; the fallback key list is planted
    /// apart, through the setter.
    fn writes(&self) -> Vec<(B256, U256)> {
        let slot = inbox::slot;
        let mut w = Vec::new();
        if let Some(state) = self.status {
            w.push((slot(inbox::STATUS), U256::from(state)));
        }
        if let Some(generation) = self.recovery_generation {
            w.push((slot(inbox::RECOVERY_GENERATION), U256::from(generation)));
        }
        if let Some((height, hash)) = self.last_checkpoint {
            w.push((slot(inbox::LAST_CHECKPOINT_HEIGHT), U256::from(height)));
            w.push((slot(inbox::LAST_CHECKPOINT_HASH), hash.into()));
            let slots = inbox::landing_record_slots(height);
            w.push((slots[1], hash.into()));
            if let Some(hash) = self.checkpoint_comet_hash {
                w.push((slots[2], hash.into()));
            }
        }
        if let Some(a) = &self.genesis {
            let packed = U256::from(a.genesis_height) | (U256::from(a.l1_0) << 48);
            let origin = inbox::origin_slots(0);
            w.push((slot(inbox::GENESIS_PACKED), packed));
            w.push((origin[0], U256::from(a.genesis_height)));
            w.push((origin[1], U256::from(a.l1_0)));
            if let Some(keys) = &self.fallback_keys {
                w.push((origin[3], keys.hash().into()));
            }
            if let Some(timing) = self.timing {
                w.push((origin[4], timing_word(timing)));
            }
            w.push((slot(inbox::START_BLOCK_HASH), a.genesis_hash.into()));
            w.push((slot(inbox::START_STATE_ROOT), a.genesis_state_root.into()));
            w.push((slot(inbox::CONFIG_HASH), a.config_hash.into()));
        }
        if let Some(timing) = self.timing {
            w.push((slot(inbox::FORCED_INCLUSION_CONFIG), timing_word(timing)));
        }
        if let Some(value) = self.min_total_stake {
            w.push((slot(inbox::MIN_TOTAL_STAKE), value));
        }
        w
    }
}

/// `timing` packed as slot 282 and an origin record's fifth word hold it: the forced inclusion
/// delay in bits 0–47 and the maximum anchor age in bits 48–95.
fn timing_word(timing: GenerationTiming) -> U256 {
    U256::from(timing.forced_inclusion_delay) | (U256::from(timing.max_anchor_age) << 48)
}

/// Writes Inbox storage into anvil (see the module docs).
#[derive(Clone, Debug)]
pub struct Planter {
    /// The anvil provider.
    l1: RootProvider,
    /// The Inbox address.
    inbox: Address,
    /// Serializes [`NextBlock`] sections (pause / write / mine / resume).
    mining: Arc<Mutex<()>>,
}

impl Planter {
    /// A planter writing the Inbox at `inbox` through `l1`.
    pub fn new(l1: RootProvider, inbox: Address) -> Self {
        Self { l1, inbox, mining: Arc::new(Mutex::new(())) }
    }

    /// Places [`setter_code`] at the Inbox address (`anvil_setCode`, out of band) and mines one
    /// block so the code is in place before any planted state.
    pub async fn install(&self) -> Result<()> {
        anvil_request::<serde_json::Value>(
            &self.l1,
            "anvil_setCode",
            json!([self.inbox, setter_code()]),
        )
        .await?;
        mine_l1_blocks(&self.l1, 1).await
    }

    /// Pauses interval mining and returns the section whose writes land in exactly the next
    /// block; [`NextBlock::commit`] mines it and resumes interval mining. If pausing or reading
    /// the block number fails, interval mining is resumed before the error is returned.
    pub async fn next_block(&self) -> Result<NextBlock> {
        let guard = self.mining.clone().lock_owned().await;
        // The number must be read while paused, or a block could be mined in between.
        let paused = async {
            set_interval_mining(&self.l1, 0).await?;
            block_number(&self.l1).await
        }
        .await;
        match paused {
            Ok(latest) => Ok(NextBlock {
                planter: self.clone(),
                number: latest + 1,
                sent: Vec::new(),
                guard: Some(guard),
            }),
            Err(e) => {
                if let Err(resume) = set_interval_mining(&self.l1, 1).await {
                    eprintln!("resuming L1 interval mining: {resume:#}");
                }
                Err(e)
            }
        }
    }

    /// Writes the present fields of `v` into the Inbox, the fallback key list through the setter,
    /// and waits until every transaction is mined (interval mining must be running); returns the
    /// block the last one landed in.
    pub async fn plant_inbox(&self, v: &InboxValues) -> Result<Option<u64>> {
        let mut landed = None;
        for tx in self.send_inbox(&v.writes(), v.fallback_keys.as_ref()).await? {
            landed = landed.max(Some(self.mined_in(tx).await?));
        }
        Ok(landed)
    }

    /// Plants `keys` as the Inbox's fallback key list through the setter's `plantFallbackKeys`:
    /// slot 278 then holds its hash, `getFallbackKeys()` returns it and a `FallbackKeysUpdated`
    /// log carries it. Waits until the transaction is mined and returns its block.
    pub async fn plant_fallback_keys(&self, keys: &FallbackKeys) -> Result<u64> {
        let tx = self.send_fallback_keys(keys).await?;
        self.mined_in(tx).await
    }

    /// The raw storage word of the Inbox at `slot` in the latest block.
    pub async fn inbox_word(&self, slot: B256) -> Result<U256> {
        self.word(self.inbox, slot).await
    }

    /// Writes an entry and emits its authenticated admission event in one mined transaction.
    pub async fn plant_forced_transaction(&self, tx: Bytes) -> Result<PlantedEntry> {
        Ok(self.plant_forced_transactions(&[tx]).await?.remove(0))
    }

    /// Admits consecutive entries with genuine logs in one mined block.
    pub async fn plant_forced_transactions(
        &self,
        transactions: &[Bytes],
    ) -> Result<Vec<PlantedEntry>> {
        let mut next = self.next_block().await?;
        let head_tail = self.inbox_word(inbox::slot(inbox::FORCED_INCLUSION_HEAD_TAIL)).await?;
        let first = u64::try_from((head_tail >> 48) & U256::from(U48_MASK))?;
        ensure!(first + transactions.len() as u64 <= U48_MASK, "forced queue is full");
        for (offset, tx) in transactions.iter().enumerate() {
            let input = InboxSetter::plantForcedTransactionCall {
                _index: alloy_primitives::aliases::U48::from(first + offset as u64),
                _tx: tx.clone(),
                _feeInGwei: FORCED_INCLUSION_FEE_GWEI,
            }
            .abi_encode();
            let hash = anvil_request(
                &self.l1,
                "eth_sendTransaction",
                json!([{"from":SENDER,"to":self.inbox,"data":Bytes::from(input),"gas":"0x100000"}]),
            )
            .await?;
            next.sent.push(hash);
        }
        let l1_block = next.commit().await?;
        let block = self
            .l1
            .get_block_by_number(BlockNumberOrTag::Number(l1_block))
            .await?
            .context("mined block missing")?;
        Ok(transactions
            .iter()
            .enumerate()
            .map(|(offset, tx)| PlantedEntry {
                index: first + offset as u64,
                tx_hash: keccak256(tx),
                timestamp: block.header.timestamp,
                l1_block,
            })
            .collect())
    }

    /// The raw storage word of `address` at `slot` in the latest block.
    async fn word(&self, address: Address, slot: B256) -> Result<U256> {
        self.l1
            .get_storage_at(address, U256::from_be_bytes(slot.0))
            .block_id(BlockId::latest())
            .await
            .with_context(|| format!("reading {address} slot {slot}"))
    }

    /// Sends the setter transactions that write `writes` and plant `keys` into the Inbox, in that
    /// order; none for nothing to write.
    async fn send_inbox(
        &self,
        writes: &[(B256, U256)],
        keys: Option<&FallbackKeys>,
    ) -> Result<Vec<B256>> {
        let mut sent = Vec::from_iter(self.submit(self.inbox, writes).await?);
        if let Some(keys) = keys {
            sent.push(self.send_fallback_keys(keys).await?);
        }
        Ok(sent)
    }

    /// Sends the setter's `plantFallbackKeys(keys)` transaction.
    async fn send_fallback_keys(&self, keys: &FallbackKeys) -> Result<B256> {
        // Two fresh words per key, the list length, slot 278 and the event.
        let gas = 100_000 + 60_000 * keys.keys().len() as u64;
        let tx = json!([{
            "from": SENDER,
            "to": self.inbox,
            "data": fallback_keys_input(keys),
            "gas": format!("{gas:#x}"),
        }]);
        anvil_request(&self.l1, "eth_sendTransaction", tx).await
    }

    /// Sends one setter transaction writing `writes` to `to`; `None` when there is nothing to
    /// write.
    ///
    /// anvil keeps every zero `SSTORE` as an explicit zero leaf in the storage trie (Ethereum
    /// never stores zeros), which the node's proof checks rightly reject. So a zero written to a
    /// slot that already reads zero is dropped (a no-op anyway), and clearing a non-zero slot is
    /// refused.
    async fn submit(&self, to: Address, writes: &[(B256, U256)]) -> Result<Option<B256>> {
        let mut kept = Vec::with_capacity(writes.len());
        for &(slot, value) in writes {
            if value.is_zero() {
                let current = self.word(to, slot).await?;
                ensure!(
                    current.is_zero(),
                    "cannot clear {to} slot {slot} ({current}): anvil would keep a zero leaf"
                );
                continue;
            }
            kept.push((slot, value));
        }
        if kept.is_empty() {
            return Ok(None);
        }
        let mut data = Vec::with_capacity(64 * kept.len());
        for (slot, value) in &kept {
            data.extend_from_slice(slot.as_slice());
            data.extend_from_slice(&value.to_be_bytes::<32>());
        }
        let gas = 100_000 + 30_000 * kept.len() as u64;
        let tx = json!([{
            "from": SENDER,
            "to": to,
            "data": Bytes::from(data),
            "gas": format!("{gas:#x}"),
        }]);
        Ok(Some(anvil_request(&self.l1, "eth_sendTransaction", tx).await?))
    }

    /// Waits for `tx`'s receipt, requires success and returns its block number.
    async fn mined_in(&self, tx: B256) -> Result<u64> {
        let receipt = wait_until(
            &format!("receipt of {tx}"),
            RECEIPT_TIMEOUT,
            Duration::from_millis(100),
            || async move { Ok(self.l1.get_transaction_receipt(tx).await?) },
        )
        .await?;
        if !receipt.status() {
            bail!("planting transaction {tx} reverted");
        }
        receipt.block_number.with_context(|| format!("receipt of {tx} has no block number"))
    }
}

/// A section with interval mining paused: writes made through it land in block
/// [`NextBlock::number`]. Dropping it without [`NextBlock::commit`] resumes interval mining in the
/// background without mining.
#[derive(Debug)]
pub struct NextBlock {
    /// The planter.
    planter: Planter,
    /// The number the next mined block will have.
    number: u64,
    /// The section's transactions.
    sent: Vec<B256>,
    /// Keeps other sections out until this one ends.
    guard: Option<OwnedMutexGuard<()>>,
}

impl NextBlock {
    /// The number of the block the section's writes land in.
    pub fn number(&self) -> u64 {
        self.number
    }

    /// Queues the Inbox writes of `v`, the fallback key list through the setter, into the block.
    pub async fn plant_inbox(&mut self, v: &InboxValues) -> Result<()> {
        let mut writes = v.writes();
        if v.genesis.is_some() {
            // Bind the immutable origin timestamp to the actual initialization block.
            // Mining is paused for this section, so this explicit next timestamp is stable.
            let parent = self
                .planter
                .l1
                .get_block_by_number(BlockNumberOrTag::Latest)
                .await?
                .context("initialization parent")?;
            let timestamp = parent.header.timestamp + 1;
            anvil_request::<Value>(
                &self.planter.l1,
                "evm_setNextBlockTimestamp",
                json!([timestamp]),
            )
            .await?;
            writes.push((inbox::origin_slots(0)[2], U256::from(timestamp)));
        }
        let sent = self.planter.send_inbox(&writes, v.fallback_keys.as_ref()).await?;
        self.sent.extend(sent);
        Ok(())
    }

    /// Mines the block, checks every queued transaction landed in it, and resumes interval
    /// mining (1 s); returns the block number.
    pub async fn commit(mut self) -> Result<u64> {
        let planter = self.planter.clone();
        let mined = async {
            mine_l1_blocks(&planter.l1, 1).await?;
            for tx in &self.sent {
                let block = planter.mined_in(*tx).await?;
                ensure!(block == self.number, "{tx} landed in block {block}, not {}", self.number);
            }
            let latest = block_number(&planter.l1).await?;
            ensure!(latest == self.number, "mined block {latest}, expected {}", self.number);
            Ok(latest)
        }
        .await;
        let resumed = set_interval_mining(&planter.l1, 1).await;
        self.guard.take();
        let number = mined?;
        resumed?;
        Ok(number)
    }
}

impl Drop for NextBlock {
    /// Resumes interval mining when the section was abandoned.
    fn drop(&mut self) {
        if let Some(guard) = self.guard.take() {
            let l1 = self.planter.l1.clone();
            tokio::spawn(async move {
                if let Err(e) = set_interval_mining(&l1, 1).await {
                    eprintln!("resuming L1 interval mining: {e:#}");
                }
                drop(guard);
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use abci::fallback::{FALLBACK_KEYS_UPDATED, getFallbackKeysCall};
    use alloy::sol_types::SolEvent;

    use super::*;

    /// The committed artifact is the compiled source, and its ABI serves the Inbox's fallback
    /// key interface as etna-core declares it: `getFallbackKeys()` and `FallbackKeysUpdated`
    /// match, and `plantFallbackKeys` takes the list in its canonical encoding.
    #[test]
    fn generated_setter_matches_source_provenance() {
        let manifest: Value =
            serde_json::from_str(include_str!("../contracts/manifest.json")).unwrap();
        assert_eq!(
            manifest["source"]["keccak256"],
            keccak256(include_bytes!("../contracts/InboxSetter.sol")).to_string()
        );
        assert_eq!(manifest["settings"]["evmVersion"], "osaka");
        assert_eq!(manifest["settings"]["optimizer"]["runs"], 200);
        use sha2::{Digest, Sha256};
        assert_eq!(
            manifest["artifact"]["sha256"],
            format!("{:x}", Sha256::digest(include_bytes!("../contracts/InboxSetter.json")))
        );
        assert_eq!(manifest["compiler"]["version"], "0.8.30+commit.73712a01");
        assert!(!setter_code().is_empty());

        assert_eq!(InboxSetter::getFallbackKeysCall::SELECTOR, getFallbackKeysCall::SELECTOR);
        assert_eq!(InboxSetter::FallbackKeysUpdated::SIGNATURE_HASH, FALLBACK_KEYS_UPDATED);
        let keys = k1_list();
        let entries: Vec<_> = keys
            .keys()
            .iter()
            .map(|key| InboxSetter::FallbackKey { ckPrefix: key.prefix(), ckX: key.x() })
            .collect();
        assert_eq!(
            InboxSetter::getFallbackKeysCall::abi_encode_returns(&entries),
            keys.abi_encode()
        );
        assert_eq!(
            InboxSetter::plantFallbackKeysCall { _keys: entries }.abi_encode(),
            fallback_keys_input(&keys)
        );
    }

    #[test]
    fn zk_gas_fixture_matches_source_provenance() {
        use sha2::{Digest, Sha256};
        let manifest: Value =
            serde_json::from_str(include_str!("../contracts/ZkGasFixture.manifest.json")).unwrap();
        let source = include_bytes!("../contracts/ZkGasFixture.sol");
        assert_eq!(manifest["source"]["sha256"], format!("{:x}", Sha256::digest(source)));
        assert_eq!(manifest["source"]["keccak256"], keccak256(source).to_string());
        assert_eq!(
            manifest["artifact"]["sha256"],
            format!("{:x}", Sha256::digest(include_bytes!("../contracts/ZkGasFixture.json")))
        );
        assert_eq!(manifest["compiler"]["version"], "0.8.30+commit.73712a01");
        assert_eq!(manifest["settings"]["evmVersion"], "osaka");
        assert_eq!(manifest["settings"]["optimizer"]["runs"], 200);
    }

    #[test]
    fn inbox_values_write_only_present_fields() {
        // The write list keeps zeros; `submit` drops the no-op ones against L1.
        let v = InboxValues { recovery_generation: Some(0), ..Default::default() };
        assert_eq!(v.writes(), vec![(inbox::slot(inbox::RECOVERY_GENERATION), U256::ZERO)]);
        assert!(InboxValues::default().writes().is_empty());
    }

    /// Slot 279 is written whole, as every anchor witness proves it.
    #[test]
    fn inbox_values_write_the_minimum_total_stake_whole() {
        let v = InboxValues { min_total_stake: Some(U256::MAX), ..Default::default() };
        assert_eq!(v.writes(), vec![(inbox::slot(279), U256::MAX)]);
    }

    /// The one-key list of the compressed public key of private key 1.
    fn k1_list() -> FallbackKeys {
        let k1 = abci::key::ConsensusKey::from_slice(&alloy_primitives::hex!(
            "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        ))
        .unwrap();
        FallbackKeys::new(vec![k1]).unwrap()
    }

    /// A fallback key list is planted only through the setter, which writes its hash at slot 278
    /// itself: the list writes no raw word.
    #[test]
    fn fallback_keys_are_planted_through_the_setter() {
        let v = InboxValues { fallback_keys: Some(k1_list()), ..Default::default() };
        assert!(v.writes().is_empty());
    }

    /// The genesis record writes the start write (`S | L1_0 << 48` at slot 272), generation 0's
    /// origin start height, L1 block and, with a fallback key list, its hash as the fourth origin
    /// word and, with the forced inclusion delay and maximum anchor age, their word as the fifth,
    /// the start hash and state root, the configuration hash and slot 282, which holds the same
    /// word; slot 278 is left to the setter, which plants the list.
    #[test]
    fn inbox_values_write_the_genesis_with_its_origin_and_forced_inclusion_config() {
        let genesis = GenesisRecord {
            config_hash: B256::repeat_byte(9),
            genesis_height: 1,
            l1_0: 2,
            genesis_hash: B256::repeat_byte(5),
            genesis_state_root: B256::repeat_byte(6),
        };
        let keys = k1_list();
        let v = InboxValues {
            genesis: Some(genesis),
            fallback_keys: Some(keys.clone()),
            timing: Some(GenerationTiming { forced_inclusion_delay: 10, max_anchor_age: 11 }),
            ..Default::default()
        };
        let packed = U256::from(1u64) | U256::from(2u64) << 48;
        let origin = inbox::origin_slots(0);
        assert_eq!(
            v.writes(),
            vec![
                (inbox::slot(272), packed),
                (origin[0], U256::from(1u64)),
                (origin[1], U256::from(2u64)),
                (origin[3], keys.hash().into()),
                (origin[4], U256::from(10u64) | U256::from(11u64) << 48),
                (inbox::slot(273), U256::from_be_bytes([5; 32])),
                (inbox::slot(274), U256::from_be_bytes([6; 32])),
                (inbox::slot(269), U256::from_be_bytes([9; 32])),
                (inbox::slot(282), U256::from(10u64) | U256::from(11u64) << 48),
            ]
        );
        // Without the genesis record, the delay and age are written to slot 282 alone, as an
        // Inbox upgrade rewrites it: no origin record changes.
        let rewrite = InboxValues {
            timing: Some(GenerationTiming { forced_inclusion_delay: 12, max_anchor_age: 13 }),
            ..Default::default()
        };
        assert_eq!(
            rewrite.writes(),
            vec![(inbox::slot(282), U256::from(12u64) | U256::from(13u64) << 48)]
        );
    }
}
