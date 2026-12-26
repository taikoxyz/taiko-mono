//! The planter: writes Etna Inbox state into anvil following `abci::l1::layout`.
//!
//! Writes are transactions to a setter contract at the Inbox address, not `anvil_setStorageAt`,
//! which would leak into the previous block's state and break `eth_getProof` against its root.

use std::time::Duration;

use abci::{GenesisRecord, fallback::FallbackKeys, l1::layout::inbox};
use alloy::sol_types::SolCall;
use alloy_eips::BlockId;
alloy::sol!(InboxSetter, "contracts/InboxSetter.json");
use alloy_primitives::{Address, B256, Bytes, U256, address};
use alloy_provider::{Provider, RootProvider};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};

use crate::{
    l1::{anvil_request, mine_l1_blocks},
    wait::wait_until,
};

/// The setter's `plantFallbackKeys(keys)` calldata.
fn fallback_keys_input(keys: &FallbackKeys) -> Bytes {
    [&InboxSetter::plantFallbackKeysCall::SELECTOR[..], &keys.abi_encode()].concat().into()
}

/// anvil's first dev account (unlocked), the sender of every planting transaction.
const SENDER: Address = address!("f39Fd6e51aad88F6F4ce6aB8827279cffFb92266");

/// Deadline for a planting transaction's receipt.
const RECEIPT_TIMEOUT: Duration = Duration::from_secs(30);

/// Inbox values to write; `None` / empty fields are left untouched.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct InboxValues {
    /// `recoveryGeneration` (slot 251).
    pub recovery_generation: Option<u64>,
    /// `lastCheckpoint` `(height, blockHash)` (slots 253, 254).
    pub last_checkpoint: Option<(u64, B256)>,
    /// Native Comet hash in the checkpoint landing record.
    pub checkpoint_comet_hash: Option<B256>,
    /// The genesis record: slot 252, generation 0's record (slot 258) and S's landing record
    /// (slot 257).
    pub genesis: Option<GenesisRecord>,
    /// With `genesis`, the fifth word of generation 0's record.
    pub max_anchor_age: Option<u64>,
    /// Planted through the setter (slot 255); with `genesis`, also the fourth word of generation
    /// 0's record.
    pub fallback_keys: Option<FallbackKeys>,
    /// `minTotalStake` at slot 256, the whole word, as anchor witnesses prove it.
    pub min_total_stake: Option<U256>,
}

impl InboxValues {
    /// The raw `(slot, value)` writes of the present fields, except the fallback key list.
    fn writes(&self) -> Vec<(B256, U256)> {
        let slot = inbox::slot;
        let mut w = Vec::new();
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
            let record_slots = inbox::generation_slots(0);
            w.push((record_slots[0], U256::from(a.genesis_height)));
            w.push((record_slots[1], U256::from(a.l1_0)));
            if let Some(keys) = &self.fallback_keys {
                w.push((record_slots[3], keys.hash().into()));
            }
            if let Some(age) = self.max_anchor_age {
                w.push((record_slots[4], U256::from(age)));
            }
            let start_slots = inbox::landing_record_slots(a.genesis_height);
            w.push((start_slots[0], U256::from(a.genesis_height)));
            w.push((start_slots[1], a.genesis_hash.into()));
            w.push((slot(inbox::CONFIG_HASH), a.config_hash.into()));
        }
        if let Some(value) = self.min_total_stake {
            w.push((slot(inbox::MIN_TOTAL_STAKE), value));
        }
        w
    }
}

/// Writes Inbox storage into anvil (see the module docs).
#[derive(Clone, Debug)]
pub struct Planter {
    l1: RootProvider,
    inbox: Address,
}

impl Planter {
    /// A planter writing the Inbox at `inbox` through `l1`.
    pub fn new(l1: RootProvider, inbox: Address) -> Self {
        Self { l1, inbox }
    }

    /// Places the setter at the Inbox address and mines one block, before any planted state.
    pub async fn install(&self) -> Result<()> {
        anvil_request::<serde_json::Value>(
            &self.l1,
            "anvil_setCode",
            json!([self.inbox, InboxSetter::DEPLOYED_BYTECODE]),
        )
        .await?;
        mine_l1_blocks(&self.l1, 1).await
    }

    /// Plants the genesis values `v` into L1 block `l1_0`, which it mines at `timestamp`. Interval
    /// mining must be paused.
    pub(crate) async fn plant_genesis(
        &self,
        v: &InboxValues,
        l1_0: u64,
        timestamp: u64,
    ) -> Result<()> {
        anvil_request::<Value>(&self.l1, "evm_setNextBlockTimestamp", json!([timestamp])).await?;
        let mut writes = v.writes();
        // The generation record holds the timestamp of its own block.
        writes.push((inbox::generation_slots(0)[2], U256::from(timestamp)));
        let sent = self.send_inbox(&writes, v.fallback_keys.as_ref()).await?;
        mine_l1_blocks(&self.l1, 1).await?;
        for tx in sent {
            let block = self.mined_in(tx).await?;
            ensure!(block == l1_0, "{tx} landed in L1 block {block}, expected {l1_0}");
        }
        Ok(())
    }

    /// Writes `v` into the Inbox and waits until mined (interval mining must be running); returns
    /// the last block.
    pub async fn plant_inbox(&self, v: &InboxValues) -> Result<Option<u64>> {
        let mut landed = None;
        for tx in self.send_inbox(&v.writes(), v.fallback_keys.as_ref()).await? {
            landed = landed.max(Some(self.mined_in(tx).await?));
        }
        Ok(landed)
    }

    /// Plants `keys` as the Inbox's fallback key list; returns the block it was mined in.
    pub async fn plant_fallback_keys(&self, keys: &FallbackKeys) -> Result<u64> {
        let tx = self.send_fallback_keys(keys).await?;
        self.mined_in(tx).await
    }

    /// The raw storage word of the Inbox at `slot` in the latest block.
    pub async fn inbox_word(&self, slot: B256) -> Result<U256> {
        self.l1
            .get_storage_at(self.inbox, U256::from_be_bytes(slot.0))
            .block_id(BlockId::latest())
            .await
            .with_context(|| format!("reading Inbox slot {slot}"))
    }

    /// Sends the setter transactions for `writes`, then `keys`.
    async fn send_inbox(
        &self,
        writes: &[(B256, U256)],
        keys: Option<&FallbackKeys>,
    ) -> Result<Vec<B256>> {
        let mut sent = Vec::from_iter(self.submit(writes).await?);
        if let Some(keys) = keys {
            sent.push(self.send_fallback_keys(keys).await?);
        }
        Ok(sent)
    }

    /// Sends the setter's `plantFallbackKeys(keys)` transaction.
    async fn send_fallback_keys(&self, keys: &FallbackKeys) -> Result<B256> {
        // Two fresh words per key, the list length, slot 255 and the event.
        let gas = 100_000 + 60_000 * keys.keys().len() as u64;
        let tx = json!([{
            "from": SENDER,
            "to": self.inbox,
            "data": fallback_keys_input(keys),
            "gas": format!("{gas:#x}"),
        }]);
        anvil_request(&self.l1, "eth_sendTransaction", tx).await
    }

    /// Sends one setter transaction with `writes`; `None` when there is nothing to
    /// write. anvil keeps zero `SSTORE`s as zero leaves that proofs reject, so zeros are skipped
    /// and clearing a non-zero slot is refused.
    async fn submit(&self, writes: &[(B256, U256)]) -> Result<Option<B256>> {
        let mut kept = Vec::with_capacity(writes.len());
        for &(slot, value) in writes {
            if value.is_zero() {
                let current = self.inbox_word(slot).await?;
                ensure!(
                    current.is_zero(),
                    "cannot clear Inbox slot {slot} ({current}): anvil would keep a zero leaf"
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
            "to": self.inbox,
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

#[cfg(test)]
mod tests {
    use alloy_primitives::keccak256;

    use super::*;

    /// The artifact matches its source and the Inbox's fallback key ABI.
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
    }
}
