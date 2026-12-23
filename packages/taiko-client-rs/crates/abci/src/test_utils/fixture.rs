//! A complete, mutually consistent genesis for app tests: L1 Inbox state, EL chain, genesis
//! witness and `InitChain` request, plus helpers that plant later L1 blocks.

use crate::wire::request::InitChain;
use std::path::Path;

use alloy_consensus::Header;
use alloy_primitives::{Address, B256, Bytes, U256};
use tendermint::{
    Time,
    abci::types::{
        BlockSignatureInfo, CommitInfo, ExtendedCommitInfo, ExtendedVoteInfo, Validator, VoteInfo,
    },
    block::{BlockIdFlag, Height, Round},
    vote,
};

use super::{
    InboxStorage, MockEngine, MockL1, TestState, fallback_list, filler_accounts, inbox_account,
    l1_header, serve_fallback_keys,
};
use crate::{
    app::{App, AppOptions},
    config::{ChainParams, ChainParamsExt},
    envelope::AnchorWitness,
    fallback::FallbackKeys,
    genesis::GenesisDoc,
    key::ConsensusKey,
    l1::{header::RawL1Header, layout::inbox, verify_anchor_witness},
    rules::chain_id_for,
    store::{AppState, Store},
    types::{AnchorState, GenerationRecord, GenesisRecord, InboxFacts, ParentInfo},
};

/// The knobs of a [`Fixture`]; [`GenesisSpec::new`] gives a valid default.
#[derive(Clone, Debug)]
pub(crate) struct GenesisSpec {
    /// Number of generation keys (test-key seeds `1..=n_validators`).
    pub(crate) n_validators: usize,
    /// The Etna start S, the start block's L2 block number.
    pub(crate) genesis_height: u64,
    /// `L1_0`, the genesis's L1 block number.
    pub(crate) l1_0: u64,
    /// `maxAnchorAge` of generation 0's record, in seconds.
    pub(crate) max_anchor_age: u64,
    /// The Inbox's `recoveryGeneration`; the `chain_id` uses the same generation.
    pub(crate) recovery_generation: u64,
    /// Overrides the generation record's fallback keys hash (default: the generation key list's
    /// hash).
    pub(crate) generation_keys_hash: Option<B256>,
    /// Overrides the generation key list, making `n_validators` irrelevant.
    pub(crate) generation_keys: Option<FallbackKeys>,
    /// The chain parameters (default: devnet).
    pub(crate) params: ChainParams,
}

impl GenesisSpec {
    /// A valid genesis with `n_validators` generation keys and devnet parameters, U = 12.
    pub(crate) fn new(n_validators: usize) -> Self {
        Self {
            n_validators,
            genesis_height: 0,
            l1_0: 64,
            max_anchor_age: 7_200,
            recovery_generation: 0,
            generation_keys_hash: None,
            generation_keys: None,
            params: ChainParams {
                unsettled_limit: 12,
                ..ChainParams::builtin(protocol::shasta::constants::TAIKO_DEVNET_CHAIN_ID).unwrap()
            },
        }
    }
}

/// A consistent genesis: L1 state, genesis witness, EL chain and `InitChain` request.
#[derive(Clone, Debug)]
pub(crate) struct Fixture {
    /// The chain parameters the app runs with.
    pub(crate) params: ChainParams,
    /// The genesis record planted in the Inbox.
    pub(crate) genesis: GenesisRecord,
    /// Maximum anchor age in generation 0’s record.
    pub(crate) max_anchor_age: u64,
    /// The Inbox storage at `L1_0`.
    pub(crate) inbox: InboxStorage,
    /// The L1 state at `L1_0` (filler accounts, Inbox).
    pub(crate) l1_state: TestState,
    /// The header of block `L1_0`.
    pub(crate) l1_header: RawL1Header,
    /// The generation key list: the genesis validators, each at power 1.
    pub(crate) fallback_keys: FallbackKeys,
    /// The EL's canonical chain: `[S − 1, S]`, or `[S]` when `S = 0`.
    pub(crate) el_chain: Vec<Header>,
    /// The `InitChain` request CometBFT sends for this genesis.
    pub(crate) request: InitChain,
}

impl Fixture {
    /// The default genesis ([`GenesisSpec::new`]) with `n_validators` validators.
    pub(crate) fn genesis(n_validators: usize) -> Self {
        Self::build(GenesisSpec::new(n_validators))
    }

    /// Builds the genesis described by `spec`.
    pub(crate) fn build(spec: GenesisSpec) -> Self {
        let params = spec.params.clone();

        let el_chain = el_chain(spec.genesis_height);
        let b_star = el_chain.last().expect("the EL chain holds the Etna start block");
        let genesis = GenesisRecord {
            config_hash: params.config_hash(),
            genesis_height: spec.genesis_height,
            l1_0: spec.l1_0,
            genesis_hash: b_star.hash_slow(),
        };
        let max_anchor_age = spec.max_anchor_age;

        let seeds: Vec<u64> = (1..=spec.n_validators as u64).collect();
        let fallback_keys = spec.generation_keys.clone().unwrap_or_else(|| fallback_list(&seeds));
        let inbox = InboxStorage {
            recovery_generation: spec.recovery_generation,
            generation_keys_hash: spec.generation_keys_hash.unwrap_or(fallback_keys.hash()),
            generation_max_anchor_age: max_anchor_age,
            ..InboxStorage::genesis(genesis.clone(), fallback_keys.hash())
        };
        let l1_state = l1_state_with(&params, &inbox);

        let mut header = l1_header(spec.l1_0, Self::l1_timestamp(spec.l1_0));
        header.state_root = l1_state.state_root();
        let l1_header = RawL1Header::from(&header);

        let request = InitChain {
            time: Time::from_unix_timestamp(
                i64::try_from(l1_header.timestamp()).expect("timestamp fits i64"),
                0,
            )
            .expect("valid genesis time"),
            chain_id: chain_id_for(&params, spec.recovery_generation).unwrap(),
            consensus_params: consensus_params(),
            validators: validator_updates(&fallback_keys.validator_set()),
            app_state_bytes: Default::default(),
            initial_height: Height::from(1u32),
        };

        Self {
            params,
            genesis,
            max_anchor_age,
            inbox,
            l1_state,
            l1_header,
            fallback_keys,
            el_chain,
            request,
        }
    }

    /// An L1 finalized at `L1_0` whose Inbox serves the generation key list.
    pub(crate) fn l1(&self) -> MockL1 {
        let l1 = MockL1::new(self.genesis.l1_0);
        l1.insert_header(self.l1_header.clone());
        l1.state().states.insert(self.genesis.l1_0, self.l1_state.clone());
        serve_fallback_keys(&l1, self.params.inbox, &self.fallback_keys);
        l1
    }

    /// An EL whose canonical chain is [`Fixture::el_chain`].
    pub(crate) fn engine(&self) -> MockEngine {
        MockEngine::with_chain(self.el_chain.clone())
    }

    /// `(l1, engine, params, request)`: everything an `InitChain` test needs.
    pub(crate) fn parts(&self) -> (MockL1, MockEngine, ChainParams, InitChain) {
        (self.l1(), self.engine(), self.params.clone(), self.request.clone())
    }

    /// An app over the fixture's L1 and Engine with a store in `dir` and [`test_options`].
    pub(crate) fn app(&self, dir: &Path) -> App<MockL1, MockEngine> {
        App::new(
            self.l1(),
            self.engine(),
            self.params.clone(),
            Store::volatile(dir.to_path_buf()),
            test_options(),
        )
        .expect("the fixture app starts")
    }

    /// Generation 0's genesis document.
    pub(crate) fn doc(&self) -> GenesisDoc {
        let record = GenerationRecord {
            start_height: self.genesis.genesis_height,
            l1_number: self.genesis.l1_0,
            l1_timestamp: self.l1_header.timestamp(),
            fallback_keys_hash: self.fallback_keys.hash(),
            max_anchor_age: self.max_anchor_age,
        };
        GenesisDoc::new(&self.params, 0, &record, self.genesis_hash(), &self.fallback_keys).unwrap()
    }

    /// The start hash, the Etna start block's L2 block hash.
    pub(crate) fn genesis_hash(&self) -> B256 {
        self.genesis.genesis_hash
    }

    /// The timestamp of L1 block `number` in fixture L1s (12-second slots).
    pub(crate) fn l1_timestamp(number: u64) -> u64 {
        1_760_000_000 + number * 12
    }

    /// The genesis Inbox storage with the last checkpoint at `last_checkpoint_height`, hashed as
    /// the start block or a [`committed_block`].
    pub(crate) fn inbox_with(&self, last_checkpoint_height: u64) -> InboxStorage {
        let hash = if last_checkpoint_height == self.genesis.genesis_height {
            self.genesis_hash()
        } else {
            committed_block(last_checkpoint_height).hash_slow()
        };
        self.inbox_at_checkpoint(last_checkpoint_height, hash)
    }

    /// The genesis Inbox storage with the last checkpoint at `(height, hash)`.
    pub(crate) fn inbox_at_checkpoint(&self, height: u64, hash: B256) -> InboxStorage {
        let mut inbox = self.inbox.clone();
        inbox.last_checkpoint_height = height;
        inbox.last_checkpoint_hash = hash;
        inbox
    }

    /// Plants canonical L1 block `number` holding `inbox`, without finalizing it.
    pub(crate) fn plant_l1_block(
        &self,
        l1: &MockL1,
        number: u64,
        inbox: &InboxStorage,
    ) -> RawL1Header {
        let state = l1_state_with(&self.params, inbox);
        l1.insert_block(l1_header(number, Self::l1_timestamp(number)), state)
    }

    /// Plants L1 block `number` and finalizes it, so a proposer anchors there.
    pub(crate) fn advance_l1(&self, l1: &MockL1, number: u64, inbox: &InboxStorage) -> RawL1Header {
        let header = self.plant_l1_block(l1, number, inbox);
        l1.set_finalized(number);
        header
    }

    /// The anchor witness of the L1 block `number` planted in `l1`.
    pub(crate) fn anchor_witness(&self, l1: &MockL1, number: u64) -> AnchorWitness {
        let guard = l1.state();
        let header = guard.headers.get(&number).expect("the L1 block is planted").clone();
        let state = guard.states.get(&number).expect("the L1 block has a state");
        AnchorWitness {
            l1_header: header,
            inbox: state.witness(self.params.inbox, &inbox::anchor_slots()),
        }
    }

    /// The anchor a witness of the L1 block `number` planted in `l1` proves.
    pub(crate) fn anchor_state(&self, l1: &MockL1, number: u64) -> AnchorState {
        let w = self.anchor_witness(l1, number);
        verify_anchor_witness(&w, self.params.inbox).expect("planted anchor")
    }

    /// The `AppState` a correct `InitChain` persists for this genesis.
    pub(crate) fn expected_state(&self) -> AppState {
        let b_star = self.el_chain.last().expect("the EL chain holds the Etna start block");
        let grandparent_timestamp = if self.el_chain.len() > 1 {
            self.el_chain[self.el_chain.len() - 2].timestamp
        } else {
            0
        };
        AppState {
            schema_version: crate::store::STATE_SCHEMA_VERSION,
            recovery: None,
            app_version: crate::app::APP_VERSION,
            chain_id: self.request.chain_id.clone(),
            generation: self.inbox.recovery_generation,
            inbox: self.params.inbox,
            genesis: self.genesis.clone(),
            max_anchor_age: self.max_anchor_age,
            last_height: self.genesis.genesis_height,
            last_comet_hash: B256::ZERO,
            parent: ParentInfo {
                number: b_star.number,
                hash: b_star.hash_slow(),
                timestamp: b_star.timestamp,
                gas_limit: b_star.gas_limit,
                gas_used: b_star.gas_used,
                base_fee: b_star.base_fee_per_gas.expect("the Etna start block has a base fee"),
                difficulty: b_star.difficulty,
                grandparent_timestamp,
            },
            anchor: AnchorState {
                number: self.genesis.l1_0,
                hash: self.l1_header.hash(),
                state_root: self.l1_state.state_root(),
                timestamp: self.l1_header.timestamp(),
                inbox: InboxFacts {
                    rules_schedule: alloy_primitives::U256::ZERO,
                    recovery_generation: self.inbox.recovery_generation,
                    last_checkpoint_height: self.genesis.genesis_height,
                    last_checkpoint_hash: self.genesis.genesis_hash,
                    fallback_keys_hash: self.inbox.generation_keys_hash,
                    min_total_stake: U256::MAX,
                },
            },
            next_validators: self.fallback_keys.validator_set(),
            signers: crate::store::Signers::start(&self.fallback_keys),
            fallback_keys: [(self.fallback_keys.hash(), self.fallback_keys.clone())].into(),
            execution_floor: None,
        }
    }

    /// The state of a store that started at the landed checkpoint `floor` and committed up to
    /// `head`, and its EL chain of [`committed_block`]s above S.
    pub(crate) fn landed_state(&self, floor: u64, head: u64) -> (AppState, Vec<Header>) {
        let mut chain = self.el_chain.clone();
        chain.extend((self.genesis.genesis_height + 1..=head).map(committed_block));
        let block = |number: u64| {
            chain.iter().find(|header| header.number == number).expect("a block of the chain")
        };
        let mut state = self.expected_state();
        state.parent =
            ParentInfo { number: head, hash: block(head).hash_slow(), ..state.parent.clone() };
        state.last_height = head;
        state.last_comet_hash = B256::repeat_byte(0xc0);
        let hash = block(floor).hash_slow();
        state.execution_floor = Some(crate::store::ExecutionFloor { number: floor, hash });
        (state, chain)
    }
}

/// The L1 state at `params`' addresses: the filler accounts and the Inbox holding `inbox`.
pub(crate) fn l1_state_with(params: &ChainParams, inbox: &InboxStorage) -> TestState {
    let mut accounts = filler_accounts();
    accounts.push(inbox_account(params.inbox, inbox));
    TestState::new(accounts)
}

/// The CometBFT validator updates of `validators` (key, power), in the given order.
pub(crate) fn validator_updates(
    validators: &[(ConsensusKey, u64)],
) -> Vec<crate::wire::ValidatorUpdate> {
    validators
        .iter()
        .map(|(key, power)| crate::wire::ValidatorUpdate {
            pub_key: *key,
            power: vote::Power::try_from(*power).expect("power fits i64"),
        })
        .collect()
}

/// The LastCommit for a parent signed by `signers`, `flags[i]` for `signers[i]`.
pub(crate) fn commit_info(signers: &[(ConsensusKey, u64)], flags: &[BlockIdFlag]) -> CommitInfo {
    assert_eq!(signers.len(), flags.len(), "one flag per signer");
    let votes = signers
        .iter()
        .zip(flags)
        .map(|((key, power), &flag)| VoteInfo {
            validator: Validator {
                address: key.address().into_array(),
                power: vote::Power::try_from(*power).expect("power fits i64"),
            },
            sig_info: BlockSignatureInfo::Flag(flag),
        })
        .collect();
    CommitInfo { round: Round::default(), votes }
}

/// `commit` as `PrepareProposal`'s `local_last_commit`, without vote extensions.
pub(crate) fn extended_commit_info(commit: &CommitInfo) -> ExtendedCommitInfo {
    let votes = commit
        .votes
        .iter()
        .map(|vote| ExtendedVoteInfo {
            validator: vote.validator.clone(),
            sig_info: vote.sig_info,
            vote_extension: Default::default(),
            extension_signature: None,
        })
        .collect();
    ExtendedCommitInfo { round: commit.round, votes }
}

/// A stand-in for the committed EL block `number`, for tests that jump the committed state.
pub(crate) fn committed_block(number: u64) -> Header {
    Header { number, extra_data: Bytes::from_static(b"committed"), ..Header::default() }
}

/// The EL chain up to the Etna start `s`: `[s]` at `s = 0`, else `[s − 1, s]`.
pub(crate) fn el_chain(s: u64) -> Vec<Header> {
    let genesis = Header {
        beneficiary: Address::repeat_byte(0xfe),
        state_root: B256::with_last_byte(1),
        number: 0,
        gas_limit: 45_000_000,
        gas_used: 21_000,
        timestamp: 1_760_000_000,
        base_fee_per_gas: Some(10_000_000),
        difficulty: U256::from(243_000),
        ..Header::default()
    };
    if s == 0 {
        return vec![genesis];
    }
    let parent = Header { number: s - 1, ..genesis };
    let start = Header {
        number: s,
        parent_hash: parent.hash_slow(),
        timestamp: parent.timestamp + 2,
        state_root: B256::with_last_byte(2),
        ..parent.clone()
    };
    vec![parent, start]
}

/// The `InitChain` request CometBFT sends for `doc`.
pub(crate) fn init_chain_request(doc: &crate::GenesisDoc) -> InitChain {
    InitChain {
        time: doc.genesis_time.parse().unwrap(),
        chain_id: doc.chain_id.clone(),
        consensus_params: abci_consensus_params(&doc.consensus_params),
        validators: doc
            .validators
            .iter()
            .map(|v| crate::wire::ValidatorUpdate {
                pub_key: v.pub_key.0,
                power: v.power.parse::<u64>().unwrap().try_into().unwrap(),
            })
            .collect(),
        app_state_bytes: Default::default(),
        initial_height: doc.initial_height.parse::<u64>().unwrap().try_into().unwrap(),
    }
}

/// CometBFT consensus parameters as the genesis builder writes them.
pub(crate) fn consensus_params() -> tendermint_proto::v0_38::types::ConsensusParams {
    crate::genesis::GenesisConsensusParams::abci()
}

/// The ABCI consensus parameters CometBFT passes to InitChain for a genesis file's `p`.
pub(crate) fn abci_consensus_params(
    p: &crate::genesis::GenesisConsensusParams,
) -> tendermint_proto::v0_38::types::ConsensusParams {
    use tendermint_proto::{google::protobuf::Duration, v0_38::types};
    let nanos: u64 = p.evidence.max_age_duration.parse().unwrap();
    types::ConsensusParams {
        block: Some(types::BlockParams {
            max_bytes: p.block.max_bytes.parse().unwrap(),
            max_gas: p.block.max_gas.parse().unwrap(),
        }),
        evidence: Some(types::EvidenceParams {
            max_age_num_blocks: p.evidence.max_age_num_blocks.parse().unwrap(),
            max_age_duration: Some(Duration {
                seconds: (nanos / 1_000_000_000) as i64,
                nanos: (nanos % 1_000_000_000) as i32,
            }),
            max_bytes: p.evidence.max_bytes.parse().unwrap(),
        }),
        validator: Some(types::ValidatorParams {
            pub_key_types: p.validator.pub_key_types.clone(),
        }),
        version: Some(types::VersionParams { app: p.version.app.parse().unwrap() }),
        abci: Some(types::AbciParams {
            vote_extensions_enable_height: p.abci.vote_extensions_enable_height.parse().unwrap(),
        }),
    }
}

/// The fallback key list of every [`recovery_fixture`]'s generation record: generation 0's two
/// keys.
pub(crate) fn recovery_fallback_keys() -> crate::fallback::FallbackKeys {
    super::fallback_list(&[1, 2])
}

pub(crate) const RECOVERY_MAX_ANCHOR_AGE: u64 = 5_400;

/// The L1 block R of [`recovery_fixture`].
pub(crate) const R: u64 = 100;

/// What [`recovery_fixture`] planted.
#[derive(Clone, Debug)]
pub(crate) struct Recovery {
    /// The recovery generation.
    pub(crate) generation: u64,
    /// The header of R.
    pub(crate) recovery_header: RawL1Header,
    /// The EL header at c.
    pub(crate) el_header: Header,
    /// The header at c - 1; empty at c = 0.
    pub(crate) parent_headers: Vec<Header>,
    /// The Inbox's words from R on.
    pub(crate) words: Vec<(B256, U256)>,
}

impl Recovery {
    /// The recovery generation's genesis document.
    pub(crate) fn doc(&self, params: &ChainParams) -> GenesisDoc {
        let keys = recovery_fallback_keys();
        let record = GenerationRecord {
            start_height: self.el_header.number,
            l1_number: self.recovery_header.number(),
            l1_timestamp: self.recovery_header.timestamp(),
            fallback_keys_hash: keys.hash(),
            max_anchor_age: RECOVERY_MAX_ANCHOR_AGE,
        };
        GenesisDoc::new(params, self.generation, &record, self.el_header.hash_slow(), &keys)
            .unwrap()
    }
}

/// A recovery to `generation` at height `c` in L1 block [`R`], finalized at 110, with
/// [`recovery_fallback_keys`] and [`RECOVERY_MAX_ANCHOR_AGE`]. The own L1 holds no state below 110.
pub(crate) fn recovery_fixture(generation: u64, c: u64) -> (Fixture, MockL1, MockEngine, Recovery) {
    let fx = Fixture::genesis(2);
    let l1 = fx.l1();
    l1.state().states.clear();
    let keys = recovery_fallback_keys();
    super::serve_fallback_keys(&l1, fx.params.inbox, &keys);
    let parent =
        Header { number: c.saturating_sub(1), timestamp: 1_760_000_060, ..Header::default() };
    let el_header = if c == 0 {
        fx.el_chain[0].clone()
    } else {
        Header {
            number: c,
            parent_hash: parent.hash_slow(),
            state_root: B256::repeat_byte(0x55),
            timestamp: 1_760_000_072,
            base_fee_per_gas: Some(1),
            gas_limit: 30_000_000,
            extra_data: crate::test_utils::extra_data(0, 64),
            parent_beacon_block_root: Some(fx.l1_header.state_root()),
            withdrawals_root: Some(alloy_consensus::constants::EMPTY_ROOT_HASH),
            blob_gas_used: Some(0),
            excess_blob_gas: Some(0),
            ..Header::default()
        }
    };
    let parent_headers = if c == 0 { vec![] } else { vec![parent] };
    let mut chain = parent_headers.clone();
    chain.push(el_header.clone());
    let engine = MockEngine::with_chain(chain);
    engine.state().historical_state.insert(el_header.hash_slow());
    let mut storage = fx.inbox_with(c + 6);
    storage.recovery_generation = generation;
    let mut words = storage.slots();
    words.extend(inbox::generation_slots(generation).into_iter().zip([
        U256::from(c),
        U256::from(R),
        U256::from(Fixture::l1_timestamp(R)),
        keys.hash().into(),
        U256::from(RECOVERY_MAX_ANCHOR_AGE),
    ]));
    words.extend(inbox::landing_record_slots(c).into_iter().zip([
        U256::ZERO,
        el_header.hash_slow().into(),
        if c == 0 { U256::ZERO } else { B256::repeat_byte(0xcc).into() },
    ]));
    let recovery_header = RawL1Header::from(&l1_header(R, Fixture::l1_timestamp(R)));
    l1.insert_header(recovery_header.clone());
    l1.insert_block(
        l1_header(R + 10, Fixture::l1_timestamp(R + 10)),
        inbox_words_state(&fx.params, words.clone()),
    );
    l1.set_finalized(R + 10);
    (fx, l1, engine, Recovery { generation, recovery_header, el_header, parent_headers, words })
}

/// The L1 state whose Inbox holds `words`, later ones over earlier ones.
pub(crate) fn inbox_words_state(params: &ChainParams, words: Vec<(B256, U256)>) -> TestState {
    let mut accounts = filler_accounts();
    accounts.push((params.inbox, 1, U256::ZERO, B256::repeat_byte(1), words));
    TestState::new(accounts)
}

/// [`AppOptions::default`] with no anchor hold and an anchor interval of 1, so the proposer moves
/// its anchor as soon as L1 finalizes.
pub(crate) fn test_options() -> AppOptions {
    AppOptions {
        anchor_hold: std::time::Duration::ZERO,
        anchor_interval: 1,
        ..AppOptions::default()
    }
}
