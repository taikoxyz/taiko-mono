//! Immutable contexts. Contract-independent facts remain separate from ABI types.

use crate::native::{Block, Commit, RawBlock};
use abci::{AccountWitness, GenesisRecord, RawL1Header};
use alloy_consensus::Header;
use alloy_primitives::{Address, B256, Bytes, U256};
use prost::Message;

use crate::{
    blob::PreparedBlobs,
    contracts::IEtnaInbox::LandInput,
    error::{LanderError, Result},
};

/// EIP-1967 implementation slot.
pub(crate) const IMPLEMENTATION_SLOT: B256 =
    alloy_primitives::b256!("360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc");

/// Checks that, under S's state root, the L2 SignalService and `EtnaStaking` proxies hold their
/// built-in implementations. Only a batch from S on a switching network carries these witnesses.
pub(crate) fn verify_start_witness(
    snapshot: &LandingSnapshot,
    parent_header: &Header,
    params: &abci::ChainParams,
    signal_service: Option<&AccountWitness>,
    staking: Option<&AccountWitness>,
) -> Result<()> {
    let Some(config) = params
        .switch
        .as_ref()
        .filter(|_| snapshot.checkpoint_height == snapshot.genesis.genesis_height)
    else {
        if signal_service.is_some() || staking.is_some() {
            return Err(LanderError::Safety("unexpected start proxy witness".into()));
        }
        return Ok(());
    };
    let (Some(signal_service), Some(staking)) = (signal_service, staking) else {
        return Err(LanderError::Unavailable(
            "first landing requires the L2 SignalService and EtnaStaking implementation proofs \
             at S"
                .into(),
        ));
    };
    if parent_header.number != snapshot.genesis.genesis_height ||
        parent_header.hash_slow() != snapshot.genesis.genesis_hash ||
        parent_header.timestamp >= config.fork_timestamp
    {
        return Err(LanderError::Safety("start proxy witness contradicts the S header".into()));
    }
    // Ties the staking proxy checked below to the one the configuration hash commits.
    if snapshot.config_hash != params.config_hash() {
        return Err(LanderError::Configuration(
            "Inbox configuration hash does not commit the configured staking proxy".into(),
        ));
    }
    for (contract, witness, proxy, built_in) in [
        (
            "SignalService",
            signal_service,
            abci::l2_signal_service_address(params.l2_chain_id),
            config.signal_service_implementation,
        ),
        ("EtnaStaking", staking, params.staking, config.staking_implementation),
    ] {
        if witness.address != proxy {
            return Err(LanderError::Safety(format!(
                "start {contract} witness proves another account than its proxy"
            )));
        }
        let storage = abci::l1::mpt::verify_account_witness(
            parent_header.state_root,
            witness,
            &[IMPLEMENTATION_SLOT],
        )
        .map_err(|error| {
            LanderError::Safety(format!("start {contract} implementation proof: {error}"))
        })?;
        let value = storage.get(IMPLEMENTATION_SLOT).expect("verified implementation slot");
        if value >> 160 != U256::ZERO || Address::from_word(B256::from(value)) != built_in {
            return Err(LanderError::Safety(format!(
                "start L2 {contract} implementation differs from switch configuration"
            )));
        }
    }
    Ok(())
}

/// Decode a protocol uint48 carried in an ABI uint256 without truncation.
pub fn protocol_u48(value: U256) -> Result<u64> {
    if value >= U256::from(1u64 << 48) {
        return Err(LanderError::Safety("protocol integer exceeds uint48".into()));
    }
    Ok(value.to::<u64>())
}

/// Blob sidecar format of the target L1 fork.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SidecarMode {
    /// EIP-4844 blob proofs.
    Eip4844,
    /// EIP-7594 cell proofs.
    Eip7594,
}

/// Operator capacity budgets, additionally clamped by fixed V6 protocol ceilings.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Limits {
    /// Maximum complete blocks in one batch, bounded by the deployed Inbox.
    pub max_blocks: usize,
    /// Maximum blobs in one transaction, bounded by the target L1 fork.
    pub max_blobs: usize,
    /// Maximum encoded V6 payload bytes (version byte plus compressed list).
    pub max_payload_bytes: usize,
    /// Maximum bytes of one protobuf block, commit, published header or execution block.
    pub max_message_bytes: usize,
    /// Maximum bytes of the V6 payload's RLP list after decompression.
    pub max_decompressed_bytes: usize,
}

impl Limits {
    /// Rejects zero limits.
    pub fn validate(&self) -> Result<()> {
        if self.max_blocks == 0 ||
            self.max_blobs == 0 ||
            self.max_payload_bytes == 0 ||
            self.max_message_bytes == 0 ||
            self.max_decompressed_bytes == 0
        {
            return Err(LanderError::Configuration(
                "all batch and codec limits must be nonzero".into(),
            ));
        }
        Ok(())
    }
}

/// Inbox facts pinned to `l1_block_hash`.
///
/// `checkpoint_*` hold the latest checkpoint c when read; inside a [`PreparedBatch`] they are
/// the batch's fixed parent p, while c may advance on L1.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LandingSnapshot {
    /// L1 block hash to which all Inbox reads are pinned.
    pub l1_block_hash: B256,
    /// Number of that L1 block.
    pub l1_block_number: u64,
    /// L1 chain id, a full uint256 in the statement.
    pub l1_chain_id: U256,
    /// L2 chain id.
    pub l2_chain_id: u64,
    /// Inbox proxy address.
    pub inbox: Address,
    /// Recovery generation.
    pub generation: u64,
    /// Verified recovery start; absent for generation zero.
    pub recovery: Option<abci::recovery::RecoveryStart>,
    /// Canonical RLP recovery evidence.
    pub recovery_witness: Option<Bytes>,
    /// Checkpoint height (c when read, p in a batch).
    pub checkpoint_height: u64,
    /// Checkpoint L2 block hash.
    pub checkpoint_hash: B256,
    /// Checkpoint Comet hash from its landing record.
    pub checkpoint_comet_hash: B256,
    /// Authenticated genesis record.
    pub genesis: GenesisRecord,
    /// Configuration hash (slot 252).
    pub config_hash: B256,
    /// Raw L1 header authenticating every snapshot storage field.
    pub l1_header: RawL1Header,
    /// Inbox account and storage proof for the snapshot slots.
    pub inbox_witness: AccountWitness,
}

impl LandingSnapshot {
    /// Height preceding the first block of this generation.
    pub fn start_height(&self) -> u64 {
        self.recovery.as_ref().map_or(self.genesis.genesis_height, |r| r.height)
    }

    /// The parent height in the checkpoint's own slot 257 record, which the snapshot proves.
    pub(crate) fn checkpoint_parent(&self) -> u64 {
        let slot = abci::l1::layout::inbox::landing_record_slots(self.checkpoint_height)[0];
        let proof = self.inbox_witness.storage.iter().find(|p| p.slot == slot);
        abci::l1::layout::word_u48(proof.expect("proved checkpoint landing").value, 0)
    }
}

/// A complete CometBFT block paired with the decision certificate for that same height.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CertifiedBlock {
    /// Validated domain projection.
    pub block: Block,
    /// Original canonical block protobuf. Signed roots hash these exact bytes (evidence included),
    /// which a domain round trip could alter.
    pub raw_block: Bytes,
    /// Commit for `block`.
    pub commit: Commit,
}

impl CertifiedBlock {
    /// Builds a pair from the original protobuf, keeping its exact bytes.
    pub fn from_raw(raw: RawBlock, commit: Commit) -> Result<Self> {
        let raw_block = Bytes::from(raw.encode_to_vec());
        let block = domain_block(raw)
            .map_err(|e| LanderError::Encoding(format!("invalid CometBFT block protobuf: {e}")))?;
        Ok(Self { block, raw_block, commit })
    }

    /// Decodes the canonical witness and rejects any disagreement with its domain projection.
    pub fn block_proto(&self) -> Result<RawBlock> {
        let raw = RawBlock::decode(self.raw_block.as_ref()).map_err(|e| {
            LanderError::Encoding(format!("invalid original CometBFT block protobuf: {e}"))
        })?;
        if raw.encode_to_vec().as_slice() != self.raw_block.as_ref() {
            return Err(LanderError::Encoding("noncanonical original block protobuf".into()));
        }
        let projection = domain_block(raw.clone())
            .map_err(|e| LanderError::Encoding(format!("invalid original CometBFT block: {e}")))?;
        if projection != self.block {
            return Err(LanderError::Safety("original block differs from domain projection".into()));
        }
        Ok(raw)
    }
}

/// The domain projection of `raw`.
///
/// Nothing reads the projection's evidence; body verification hashes the original evidence
/// bytes, which may hold forms CometBFT commits but the domain conversion would reject.
fn domain_block(raw: RawBlock) -> std::result::Result<Block, String> {
    raw.try_into()
}

/// Immutable public inputs and authenticated host context of a prepared landing job.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PreparedBatch {
    /// Inbox state the batch extends; its `checkpoint_*` fields are the parent p.
    pub snapshot: LandingSnapshot,
    /// p is the Etna start of a switching network; [`verify_start_witness`] passed for it.
    pub from_switch_start: bool,
    /// Block/commit pairs in increasing height order; only execution blocks are published.
    pub blocks: Vec<CertifiedBlock>,
    /// Hash of the L1 reference header.
    pub reference_hash: B256,
    /// The V1 ABI landing input.
    pub input: LandInput,
    /// Cut leaves of each height strictly inside (p, h); empty for a single-block landing.
    pub leaves: Vec<B256>,
    /// Sidecar and versioned blob hashes of the V6 payload.
    pub blobs: PreparedBlobs,
    /// Job identity: the V1 statement hash.
    pub statement_hash: B256,
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The Etna start S, and the fork time.
    const S: u64 = 7;
    const FORK: u64 = 1_000;
    const SIGNAL_SERVICE_IMPLEMENTATION: Address = Address::repeat_byte(0x42);
    const STAKING_IMPLEMENTATION: Address = Address::repeat_byte(0x56);
    /// An account that is neither proxy.
    const OTHER_ACCOUNT: Address = Address::repeat_byte(0x43);

    fn implementation_word(address: Address) -> U256 {
        U256::from_be_bytes(address.into_word().0)
    }

    /// Switching chain parameters and a snapshot whose configuration hash commits them.
    fn switching() -> (abci::ChainParams, LandingSnapshot) {
        let fixture = crate::test_utils::consensus_mpt::Fixture::new(0, 2);
        let mut params = fixture.params.clone();
        params.switch = Some(abci::SwitchConfig {
            unzen_inbox: Address::repeat_byte(0x41),
            fork_timestamp: FORK,
            signal_service_implementation: SIGNAL_SERVICE_IMPLEMENTATION,
            staking_implementation: STAKING_IMPLEMENTATION,
        });
        assert_eq!(fixture.snapshot.config_hash, params.config_hash());
        (params, fixture.snapshot.clone())
    }

    /// An L2 state whose accounts `words` each hold the paired word in the EIP-1967 slot.
    fn proxy_state(words: &[(Address, U256)]) -> crate::test_utils::consensus_mpt::State {
        crate::test_utils::consensus_mpt::State::new(
            words
                .iter()
                .map(|(account, word)| (*account, vec![(IMPLEMENTATION_SLOT, *word)]))
                .collect(),
        )
    }

    /// The header of S over the L2 state root `root`, one second before the fork.
    fn start_header(root: B256) -> Header {
        Header {
            number: S,
            parent_hash: B256::repeat_byte(6),
            state_root: root,
            timestamp: FORK - 1,
            ..Default::default()
        }
    }

    /// `snapshot` at the checkpoint S whose start record names `header`.
    fn at_s(snapshot: &LandingSnapshot, header: &Header) -> LandingSnapshot {
        let mut snapshot = snapshot.clone();
        snapshot.genesis.genesis_height = S;
        snapshot.genesis.genesis_hash = header.hash_slow();
        snapshot.checkpoint_height = S;
        snapshot.checkpoint_hash = header.hash_slow();
        snapshot
    }

    fn assert_safety(result: Result<()>, expected: &str) {
        assert!(
            matches!(&result, Err(LanderError::Safety(reason)) if reason.contains(expected)),
            "{expected}: {result:?}"
        );
    }

    #[test]
    fn start_signal_service_witness_proves_the_built_in_implementation_at_s() {
        let (params, snapshot) = switching();
        let proxy = abci::l2_signal_service_address(params.l2_chain_id);
        let state = |value: U256| {
            proxy_state(&[
                (proxy, value),
                (OTHER_ACCOUNT, value),
                (params.staking, implementation_word(STAKING_IMPLEMENTATION)),
            ])
        };
        let check = |snapshot: &LandingSnapshot,
                     header: &Header,
                     signal_service: Option<&AccountWitness>,
                     staking: Option<&AccountWitness>| {
            verify_start_witness(snapshot, header, &params, signal_service, staking)
        };

        let l2 = state(implementation_word(SIGNAL_SERVICE_IMPLEMENTATION));
        let header = start_header(l2.root);
        let snapshot = at_s(&snapshot, &header);
        let witness = l2.witness(proxy, &[IMPLEMENTATION_SLOT]);
        let staking = l2.witness(params.staking, &[IMPLEMENTATION_SLOT]);
        check(&snapshot, &header, Some(&witness), Some(&staking)).unwrap();
        for (signal_service, staking) in
            [(None, Some(&staking)), (Some(&witness), None), (None, None)]
        {
            assert!(matches!(
                check(&snapshot, &header, signal_service, staking),
                Err(LanderError::Unavailable(_))
            ));
        }

        // Another implementation, or the built-in one with dirty address padding.
        for value in [
            implementation_word(Address::repeat_byte(0x44)),
            implementation_word(SIGNAL_SERVICE_IMPLEMENTATION) | (U256::from(1) << 160),
        ] {
            let other = state(value);
            let header = start_header(other.root);
            let witness = other.witness(proxy, &[IMPLEMENTATION_SLOT]);
            let staking = other.witness(params.staking, &[IMPLEMENTATION_SLOT]);
            assert_safety(
                check(&at_s(&snapshot, &header), &header, Some(&witness), Some(&staking)),
                "SignalService implementation differs from switch",
            );
        }

        for changed in [
            Header { number: S + 1, ..header.clone() },
            Header { parent_hash: B256::repeat_byte(9), ..header.clone() },
            Header { state_root: state(U256::from(1)).root, ..header.clone() },
        ] {
            assert_safety(
                check(&snapshot, &changed, Some(&witness), Some(&staking)),
                "contradicts the S header",
            );
        }
        let at_fork = Header { timestamp: FORK, ..header.clone() };
        assert_safety(
            check(&at_s(&snapshot, &at_fork), &at_fork, Some(&witness), Some(&staking)),
            "contradicts the S header",
        );
        // An S supplied below the Unzen tip: the start record holds the tip's hash, above S.
        let tip = Header { number: S + 1, parent_hash: header.hash_slow(), ..header.clone() };
        assert_safety(
            check(&at_s(&snapshot, &tip), &tip, Some(&witness), Some(&staking)),
            "contradicts the S header",
        );
        let foreign = l2.witness(OTHER_ACCOUNT, &[IMPLEMENTATION_SLOT]);
        assert_safety(
            check(&snapshot, &header, Some(&foreign), Some(&staking)),
            "SignalService witness proves another account",
        );

        let mut tampered = witness.clone();
        let mut node = tampered.account_proof[0].to_vec();
        node[3] ^= 1;
        tampered.account_proof[0] = node.into();
        let mut forged = witness.clone();
        forged.storage[0].value = implementation_word(Address::repeat_byte(0x44));
        let mut missing = witness.clone();
        missing.storage.clear();
        for malformed in [tampered, forged, missing] {
            assert_safety(
                check(&snapshot, &header, Some(&malformed), Some(&staking)),
                "SignalService implementation proof",
            );
        }

        let later = LandingSnapshot { checkpoint_height: S + 1, ..snapshot.clone() };
        let fresh = abci::ChainParams { switch: None, ..params.clone() };
        for (snapshot, params) in [(&later, &params), (&snapshot, &fresh)] {
            verify_start_witness(snapshot, &header, params, None, None).unwrap();
            for (signal_service, staking) in
                [(Some(&witness), None), (None, Some(&staking)), (Some(&witness), Some(&staking))]
            {
                assert_safety(
                    verify_start_witness(snapshot, &header, params, signal_service, staking),
                    "unexpected",
                );
            }
        }
    }

    #[test]
    fn start_wrong_staking_implementation_fails() {
        let (params, snapshot) = switching();
        let proxy = abci::l2_signal_service_address(params.l2_chain_id);
        let signal_service = (proxy, implementation_word(SIGNAL_SERVICE_IMPLEMENTATION));
        let check = |words: &[(Address, U256)], forge: Option<U256>| {
            let l2 = proxy_state(words);
            let header = start_header(l2.root);
            let mut staking = l2.witness(params.staking, &[IMPLEMENTATION_SLOT]);
            if let Some(value) = forge {
                staking.storage[0].value = value;
            }
            verify_start_witness(
                &at_s(&snapshot, &header),
                &header,
                &params,
                Some(&l2.witness(proxy, &[IMPLEMENTATION_SLOT])),
                Some(&staking),
            )
        };
        let built_in = implementation_word(STAKING_IMPLEMENTATION);
        check(&[signal_service, (params.staking, built_in)], None).unwrap();

        for value in [
            implementation_word(Address::repeat_byte(0x44)),
            implementation_word(SIGNAL_SERVICE_IMPLEMENTATION),
            built_in | (U256::from(1) << 160),
            U256::ZERO,
        ] {
            assert_safety(
                check(&[signal_service, (params.staking, value)], None),
                "EtnaStaking implementation differs from switch",
            );
        }
        assert_safety(check(&[signal_service], None), "EtnaStaking implementation proof");
        assert_safety(
            check(
                &[
                    signal_service,
                    (params.staking, implementation_word(Address::repeat_byte(0x44))),
                ],
                Some(built_in),
            ),
            "EtnaStaking implementation proof",
        );
    }

    #[test]
    fn start_staking_checked_at_the_config_hash_address() {
        let (params, snapshot) = switching();
        let proxy = abci::l2_signal_service_address(params.l2_chain_id);
        let built_in = implementation_word(STAKING_IMPLEMENTATION);
        let l2 = proxy_state(&[
            (proxy, implementation_word(SIGNAL_SERVICE_IMPLEMENTATION)),
            (params.staking, built_in),
            (OTHER_ACCOUNT, built_in),
        ]);
        let header = start_header(l2.root);
        let snapshot = at_s(&snapshot, &header);
        let signal_service = l2.witness(proxy, &[IMPLEMENTATION_SLOT]);
        let staking = l2.witness(params.staking, &[IMPLEMENTATION_SLOT]);
        let other = l2.witness(OTHER_ACCOUNT, &[IMPLEMENTATION_SLOT]);
        let check = |snapshot: &LandingSnapshot,
                     params: &abci::ChainParams,
                     staking: &AccountWitness| {
            verify_start_witness(snapshot, &header, params, Some(&signal_service), Some(staking))
        };
        check(&snapshot, &params, &staking).unwrap();
        for foreign in [&other, &signal_service] {
            assert_safety(
                check(&snapshot, &params, foreign),
                "EtnaStaking witness proves another account",
            );
        }

        let moved = abci::ChainParams { staking: OTHER_ACCOUNT, ..params.clone() };
        let error = check(&snapshot, &moved, &other).unwrap_err();
        let LanderError::Configuration(reason) = &error else { panic!("{error}") };
        assert!(reason.contains("configuration hash"), "{error}");
        let committed = LandingSnapshot { config_hash: moved.config_hash(), ..snapshot.clone() };
        check(&committed, &moved, &other).unwrap();
        assert_safety(
            check(&committed, &moved, &staking),
            "EtnaStaking witness proves another account",
        );
    }
}
