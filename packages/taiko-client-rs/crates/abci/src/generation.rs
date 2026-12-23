//! A generation's fixed start, read from the Inbox's write-once records at the own finalized L1.
//!
//! Every node derives the same genesis document from any finalized L1 block after the record was
//! written, with no older L1 state.

use alloy_primitives::{Address, B256, U256};
use serde::{Deserialize, Serialize};

use crate::{
    ChainParams, L1Source, MIN_MAX_ANCHOR_AGE,
    fallback::{FallbackFetchError, FallbackKeys, fetch_fallback_keys},
    genesis::{GenesisDoc, GenesisError},
    l1::{
        WitnessError, header_at,
        layout::inbox,
        mpt::{VerifiedStorage, verify_account_witness},
        verify_anchor_witness,
        witness::{anchor_state, check_contract},
    },
    store::{AppState, STATE_SCHEMA_VERSION, Signers},
    types::{AnchorState, GenerationRecord, GenesisRecord, InboxFacts, ParentInfo},
};

/// The fixed start of a recovery generation, distinct from the latest checkpoint.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryStart {
    /// The generation, at least 1.
    pub generation: u64,
    /// Global L2 height c, the retained checkpoint, at any height a landing ended.
    pub height: u64,
    /// Recovery execution block R on L1.
    pub l1_number: u64,
    /// The EL hash landed at c.
    pub el_hash: B256,
    /// The older generation's Comet block hash landed at c, zero only at the Etna start.
    pub comet_hash: B256,
    /// The generation record's `fallbackKeysHash`, whose list signs c + 1 and c + 2. Never zero.
    pub fallback_keys_hash: B256,
    /// The generation's maximum anchor age in seconds, from the generation record.
    pub max_anchor_age: u64,
}

/// Where a generation starts, and the CometBFT genesis document that names it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GenerationStart {
    /// The Etna start, the same for every generation.
    pub genesis: GenesisRecord,
    /// The recovery that created the generation; `None` for generation 0.
    pub recovery: Option<RecoveryStart>,
    /// The generation key list.
    pub fallback_keys: FallbackKeys,
    /// The generation's maximum anchor age in seconds.
    pub max_anchor_age: u64,
    /// The L1 block that wrote the generation's record, the floor of its anchors. Its rules
    /// schedule and minimum stake are placeholders; the first block proves its own anchor.
    pub anchor: AnchorState,
    /// The Inbox proxy.
    pub inbox: Address,
    /// The CometBFT genesis document.
    pub doc: GenesisDoc,
}

/// Reads the start of the generation current at `at`, a verified anchor at an own finalized block.
pub async fn read_generation_start<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    at: &AnchorState,
) -> Result<GenerationStart, GenesisError> {
    let generation = at.inbox.recovery_generation;
    let config = inbox::slot(inbox::CONFIG_HASH);
    let config_hash = prove(l1, params, at, &[config]).await?.get(config).expect("proven").into();
    let local = params.config_hash();
    if local != config_hash {
        return Err(GenesisError::ConfigMismatch { local, proven: config_hash });
    }

    let first = read_record(l1, params, at, 0).await?;
    let s = first.start_height;
    let etna_start = read_landing(l1, params, at, s, s).await?;
    let genesis = GenesisRecord {
        config_hash,
        genesis_height: s,
        l1_0: first.l1_number,
        genesis_hash: etna_start.el_hash,
    };
    let (record, start_hash, recovery) = if generation == 0 {
        (first, etna_start.el_hash, None)
    } else {
        let record = read_record(l1, params, at, generation).await?;
        let landing = read_landing(l1, params, at, record.start_height, s).await?;
        if landing.generation >= generation {
            return Err(WitnessError::InvalidStartLanding.into());
        }
        let recovery = RecoveryStart {
            generation,
            height: record.start_height,
            l1_number: record.l1_number,
            el_hash: landing.el_hash,
            comet_hash: landing.comet_hash,
            fallback_keys_hash: record.fallback_keys_hash,
            max_anchor_age: record.max_anchor_age,
        };
        (record, landing.el_hash, Some(recovery))
    };
    if record.max_anchor_age < MIN_MAX_ANCHOR_AGE {
        return Err(WitnessError::InvalidMaxAnchorAge(record.max_anchor_age).into());
    }

    // The list was announced at or below the block that recorded its hash. Once the Inbox has
    // replaced it, only an older state such as that block's holds it.
    let hash = record.fallback_keys_hash;
    let start_header = header_at(l1, record.l1_number).await?;
    let holder = if at.inbox.fallback_keys_hash == hash { at.hash } else { start_header.hash() };
    let fallback_keys = fetch_fallback_keys(l1, params.inbox, hash, holder, record.l1_number, 0)
        .await
        .map_err(|error| match error {
            FallbackFetchError::L1(error) => error.into(),
            FallbackFetchError::Unavailable(reason) => {
                GenesisError::FallbackKeysUnavailable { hash, reason }
            }
        })?;
    let doc = GenesisDoc::new(params, generation, &record, start_hash, &fallback_keys)?;
    let anchor = anchor_state(
        &start_header,
        InboxFacts {
            rules_schedule: U256::ZERO,
            recovery_generation: generation,
            last_checkpoint_height: record.start_height,
            last_checkpoint_hash: start_hash,
            fallback_keys_hash: hash,
            min_total_stake: U256::MAX,
        },
    );
    Ok(GenerationStart {
        genesis,
        recovery,
        fallback_keys,
        max_anchor_age: record.max_anchor_age,
        anchor,
        inbox: params.inbox,
        doc,
    })
}

/// The genesis document of the generation current at the own finalized L1 block.
pub async fn build_genesis<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
) -> Result<GenesisDoc, GenesisError> {
    let number = l1.finalized_number().await?;
    let witness = crate::AnchorWitness {
        l1_header: header_at(l1, number).await?,
        inbox: l1.account_witness(params.inbox, &inbox::anchor_slots(), number).await?,
    };
    let at = verify_anchor_witness(&witness, params.inbox)?;
    Ok(read_generation_start(l1, params, &at).await?.doc)
}

/// The Inbox's `slots`, proven at `at`.
async fn prove<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    at: &AnchorState,
    slots: &[B256],
) -> Result<VerifiedStorage, GenesisError> {
    let proof = l1.account_witness(params.inbox, slots, at.number).await?;
    check_contract(&proof, params.inbox)?;
    Ok(verify_account_witness(at.state_root, &proof, slots).map_err(WitnessError::from)?)
}

/// The slot 258 record of `generation`.
async fn read_record<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    at: &AnchorState,
    generation: u64,
) -> Result<GenerationRecord, GenesisError> {
    let slots = inbox::generation_slots(generation);
    let storage = prove(l1, params, at, &slots).await?;
    let record =
        inbox::decode_generation_record(slots.map(|slot| storage.get(slot).expect("proven")))
            .ok_or(WitnessError::InvalidGenerationRecord)?;
    if record.l1_number == 0 {
        return Err(GenesisError::StartNotWritten);
    }
    if record.fallback_keys_hash.is_zero() {
        return Err(WitnessError::InvalidGenerationRecord.into());
    }
    Ok(record)
}

/// The slot 257 record of `height` on a chain whose Etna start is `s`.
async fn read_landing<L: L1Source + ?Sized>(
    l1: &L,
    params: &ChainParams,
    at: &AnchorState,
    height: u64,
    s: u64,
) -> Result<inbox::LandingRecord, GenesisError> {
    let slots = inbox::landing_record_slots(height);
    let storage = prove(l1, params, at, &slots).await?;
    Ok(inbox::LandingRecord::decode(slots.map(|slot| storage.get(slot).expect("proven")))
        .filter(|record| record.valid_at(height, s))
        .ok_or(WitnessError::InvalidStartLanding)?)
}

impl GenerationStart {
    /// The generation's start height: S at generation zero, c for a recovery.
    pub fn start_height(&self) -> u64 {
        self.recovery.as_ref().map_or(self.genesis.genesis_height, |recovery| recovery.height)
    }

    /// The EL hash at the generation's start.
    pub fn start_hash(&self) -> B256 {
        self.recovery.as_ref().map_or(self.genesis.genesis_hash, |recovery| recovery.el_hash)
    }

    /// The `AppState` the generation starts from. `parent` must be authenticated against
    /// [`GenerationStart::start_hash`].
    pub fn state(&self, parent: ParentInfo, anchor: AnchorState) -> AppState {
        AppState {
            schema_version: STATE_SCHEMA_VERSION,
            app_version: crate::app::APP_VERSION,
            chain_id: self.doc.chain_id.clone(),
            generation: self.anchor.inbox.recovery_generation,
            recovery: self.recovery.clone(),
            inbox: self.inbox,
            genesis: self.genesis.clone(),
            max_anchor_age: self.max_anchor_age,
            last_height: self.start_height(),
            last_comet_hash: B256::ZERO,
            parent,
            anchor,
            next_validators: self.fallback_keys.validator_set(),
            signers: Signers::start(&self.fallback_keys),
            fallback_keys: [(self.fallback_keys.hash(), self.fallback_keys.clone())].into(),
            execution_floor: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use alloy_primitives::Bytes;

    use super::*;
    use crate::{
        fallback::FALLBACK_KEYS_UPDATED,
        l1::L1Error,
        test_utils::{
            Fixture, GenesisSpec, L1Call, MockL1, fallback_list, inbox_words_state, l1_header,
            recovery_fallback_keys, recovery_fixture, serve_fallback_keys,
        },
    };

    async fn read_at(
        fx: &Fixture,
        l1: &MockL1,
        number: u64,
        words: Vec<(B256, U256)>,
    ) -> Result<GenerationStart, GenesisError> {
        let state = inbox_words_state(&fx.params, words);
        l1.insert_block(l1_header(number, Fixture::l1_timestamp(number)), state);
        l1.set_finalized(number);
        read_generation_start(l1, &fx.params, &fx.anchor_state(l1, number)).await
    }

    #[tokio::test]
    async fn a_start_is_read_at_the_finalized_block_alone() {
        let fx = Fixture::build(GenesisSpec { genesis_height: 6, ..GenesisSpec::new(3) });
        let mut inbox = fx.inbox_with(9);
        inbox.fallback_keys_hash = B256::repeat_byte(0x77);
        let l1 = fx.l1();
        l1.state().states.clear();
        let start = read_at(&fx, &l1, 900, inbox.slots()).await.unwrap();
        assert_eq!((start.start_height(), start.start_hash()), (6, fx.genesis_hash()));
        assert_eq!(start.doc, fx.doc());
        assert_eq!(start.doc.initial_height, "7");
        let parent = fx.expected_state().parent;
        assert_eq!(start.state(parent, start.anchor.clone()), fx.expected_state());

        let (fx, l1, _, w) = recovery_fixture(2, 6);
        let start = read_at(&fx, &l1, 900, w.words.clone()).await.unwrap();
        assert_eq!((start.start_height(), start.start_hash()), (6, w.el_header.hash_slow()));
        assert_eq!(start.doc, w.doc(&fx.params));
        assert_eq!(start.fallback_keys, recovery_fallback_keys());
        assert_eq!(start.anchor.hash, w.recovery_header.hash());
        for call in l1.calls() {
            if let L1Call::AccountWitness { block, .. } = call {
                assert_eq!(block, 900);
            }
        }
    }

    #[tokio::test]
    async fn a_replaced_key_list_is_read_at_the_start_or_found_by_its_log() {
        let (fx, l1, _, w) = recovery_fixture(1, 6);
        let (keys, replacement) = (recovery_fallback_keys(), fallback_list(&[5]));
        let mut words = w.words;
        words.push((inbox::slot(inbox::FALLBACK_KEYS_HASH), replacement.hash().into()));
        serve_fallback_keys(&l1, fx.params.inbox, &replacement);
        let missing = read_at(&fx, &l1, 900, words.clone()).await;
        assert!(matches!(missing, Err(GenesisError::FallbackKeysUnavailable { .. })));

        let data = Bytes::from(keys.abi_encode());
        let topics = [FALLBACK_KEYS_UPDATED, keys.hash()];
        l1.insert_log(90, fx.params.inbox, topics, data.clone());
        assert_eq!(read_at(&fx, &l1, 900, words.clone()).await.unwrap().fallback_keys, keys);

        l1.state().log_fail = Some(L1Error::Rpc("receipts are pruned".into()));
        l1.state().call_answers_at.insert(w.recovery_header.hash(), data);
        assert_eq!(read_at(&fx, &l1, 900, words).await.unwrap().fallback_keys, keys);
    }

    #[tokio::test]
    async fn an_invalid_record_or_landing_is_refused() {
        let first = inbox::generation_slots(0);
        let etna = inbox::landing_record_slots(0);
        let record = inbox::generation_slots(1);
        let landing = inbox::landing_record_slots(6);
        let bit = |n: usize| U256::from(1) << n;
        for (name, slot, value) in [
            ("the configuration hash", inbox::slot(inbox::CONFIG_HASH), bit(0)),
            ("no generation 0", first[1], U256::ZERO),
            ("no Etna start landing", etna[1], U256::ZERO),
            ("another generation's Etna start", etna[0], bit(48)),
            ("no generation 1", record[1], U256::ZERO),
            ("a start height above uint48", record[0], bit(48)),
            ("a start without a landing", record[0], U256::from(5)),
            ("no key list", record[3], U256::ZERO),
            ("a short maximum anchor age", record[4], U256::from(MIN_MAX_ANCHOR_AGE - 1)),
            ("a landing of this generation", landing[0], bit(48)),
            ("a reserved landing bit", landing[0], bit(96)),
            ("no landed hash", landing[1], U256::ZERO),
        ] {
            let (fx, l1, _, w) = recovery_fixture(1, 6);
            let mut words = w.words;
            words.push((slot, value));
            assert!(read_at(&fx, &l1, 900, words).await.is_err(), "{name}");
        }
    }
}
