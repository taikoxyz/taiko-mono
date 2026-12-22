//! Etna envelope validation of certified CometBFT blocks.

use abci::{
    AnchorState, ChainParams, EtnaEnvelope, GenesisRecord, ParentInfo, app::ChainContext, rules,
};
use alloy_primitives::{Address, B256};
use etna_core::comet::{
    native::{Commit, CommitSig},
    validators::Validators,
    verify::BftError,
};

use crate::error::LanderError;

/// An envelope violates the Etna block rules.
#[derive(Debug, thiserror::Error)]
pub enum ValidationError {
    /// Authenticated content selects a ruleset this software cannot interpret yet.
    #[error("ruleset {rules} is unsupported; upgrade the lander to continue")]
    UnsupportedRuleset {
        /// Ruleset selected by the block's own anchor.
        rules: u64,
    },
    /// An Etna envelope violates witness/schedule/header rules.
    #[error("invalid Etna block: {0}")]
    Etna(String),
}

/// Validated execution and witness facts of one certified block.
#[derive(Clone, Debug)]
pub struct BlockFacts {
    /// Decoded envelope, transaction bytes unchanged.
    pub envelope: EtnaEnvelope,
    /// The block's own anchor.
    pub anchor: AnchorState,
    /// Parent facts for validating the next execution header.
    pub parent: ParentInfo,
}

/// Decodes the one transaction of a verified body and checks its EL height and parent link.
pub fn linked_envelope(
    transaction: &[u8],
    height: u64,
    parent_el_hash: B256,
) -> Result<EtnaEnvelope, LanderError> {
    let envelope = EtnaEnvelope::decode(transaction)
        .map_err(|e| LanderError::Safety(format!("invalid Etna block: {e}")))?;
    let header = &envelope.block.header;
    if header.number != height || header.parent_hash != parent_el_hash {
        return Err(LanderError::Safety(
            "invalid Etna block: execution height / parent hash mismatch".into(),
        ));
    }
    Ok(envelope)
}

/// Authenticated context of one certified block for [`select_envelope_rules`].
#[derive(Clone, Copy)]
pub struct EnvelopeContext<'a> {
    /// Whole seconds of the CometBFT block timestamp.
    pub bft_time_secs: u64,
    /// The block's `missBitmap`; 0 at a generation's first block.
    pub miss_bitmap: u128,
    /// Execution facts of the parent.
    pub parent: &'a ParentInfo,
    /// The parent's anchor.
    pub parent_anchor: &'a AnchorState,
    /// Recovery generation.
    pub generation: u64,
    /// Generation start; `None` for generation zero.
    pub recovery: Option<&'a abci::recovery::RecoveryStart>,
    /// The Inbox genesis record.
    pub genesis: &'a GenesisRecord,
    /// Maximum anchor age in seconds from the generation's record.
    pub max_anchor_age: u64,
    /// Chain constants.
    pub params: &'a ChainParams,
}

/// The ABCI app's ruleset-selecting block rules, which read no staking state; returns the
/// block's anchor. Run before reading staking words so an unsupported ruleset is reported first.
/// Ignores `context.miss_bitmap`.
pub fn select_envelope_rules(
    envelope: &EtnaEnvelope,
    context: EnvelopeContext<'_>,
) -> Result<AnchorState, ValidationError> {
    abci::app::select_block_rules(
        &chain_context(&context),
        context.params,
        envelope,
        envelope.block.header.number,
        context.bft_time_secs,
    )
    .map_err(validation_error)
}

/// `context` as the ABCI app's block rules take it.
fn chain_context<'a>(context: &EnvelopeContext<'a>) -> ChainContext<'a> {
    ChainContext {
        recovery: context.recovery,
        genesis: context.genesis,
        max_anchor_age: context.max_anchor_age,
        generation: context.generation,
        parent: context.parent,
        anchor: context.parent_anchor,
    }
}

/// An ABCI rejection as a [`ValidationError`]: an unsupported ruleset keeps its own variant.
fn validation_error(rejection: abci::app::Rejection) -> ValidationError {
    match rejection {
        abci::app::Rejection::Rule(rules::RuleViolation::UnsupportedRuleset { rules }) => {
            ValidationError::UnsupportedRuleset { rules }
        }
        other => ValidationError::Etna(other.to_string()),
    }
}

/// The validators of `parent_signers` whose `last_commit` entry is absent or nil, in CometBFT
/// order. A count mismatch is a [`BftError::Certificate`].
pub fn missing_validators(
    last_commit: &Commit,
    parent_signers: &Validators,
) -> Result<Vec<Address>, BftError> {
    let addresses = parent_signers
        .validators()
        .iter()
        .map(|validator| Address::from_slice(validator.address.as_bytes()))
        .collect::<Vec<_>>();
    let committed = last_commit
        .signatures
        .iter()
        .map(|sig| matches!(sig, CommitSig::BlockIdFlagCommit { .. }))
        .collect::<Vec<_>>();
    abci::miss::missing_addresses(&addresses, &committed).ok_or_else(|| {
        BftError::Certificate(format!(
            "LastCommit lists {} entries for the {} validators that sign the parent",
            committed.len(),
            addresses.len()
        ))
    })
}

/// The rest of the ABCI app's block rules after [`select_envelope_rules`] returned `anchor` under
/// the same `context`; the anchor witness is not verified again.
pub fn verify_selected_envelope(
    envelope: EtnaEnvelope,
    context: EnvelopeContext<'_>,
    anchor: AnchorState,
) -> Result<BlockFacts, ValidationError> {
    abci::app::validate_selected_block(
        &chain_context(&context),
        context.params,
        &envelope,
        context.bft_time_secs,
        context.miss_bitmap,
        &anchor,
    )
    .map_err(validation_error)?;
    let header = &envelope.block.header;
    let next_parent = ParentInfo {
        number: header.number,
        hash: header.hash_slow(),
        timestamp: header.timestamp,
        gas_limit: header.gas_limit,
        gas_used: header.gas_used,
        base_fee: header
            .base_fee_per_gas
            .ok_or_else(|| ValidationError::Etna("missing base fee".into()))?,
        difficulty: header.difficulty,
        grandparent_timestamp: context.parent.timestamp,
    };
    Ok(BlockFacts { envelope, anchor, parent: next_parent })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::consensus::{committee, nil_vote, pair};

    /// Both halves of the block rules under one context.
    fn verify_envelope(
        envelope: EtnaEnvelope,
        context: EnvelopeContext<'_>,
    ) -> Result<BlockFacts, ValidationError> {
        let anchor = select_envelope_rules(&envelope, context)?;
        verify_selected_envelope(envelope, context, anchor)
    }

    #[test]
    fn missing_validators_are_the_absent_and_nil_entries_in_set_order() {
        let (_, committee, keys) = committee(&[5, 4, 3, 2]);
        let mut block = pair(1, B256::ZERO, &committee, &keys, None);
        let address = |index: usize| {
            Address::from_slice(committee.validators.validators()[index].address.as_bytes())
        };
        assert!(missing_validators(&block.commit, &committee.validators).unwrap().is_empty());
        block.commit.signatures[3] = CommitSig::BlockIdFlagAbsent;
        block.commit.signatures[1] = nil_vote(&block, &committee, &keys, 1);
        assert_eq!(
            missing_validators(&block.commit, &committee.validators).unwrap(),
            [address(1), address(3)]
        );
        block.commit.signatures.pop();
        assert!(matches!(
            missing_validators(&block.commit, &committee.validators),
            Err(BftError::Certificate(message)) if message.contains("3 entries for the 4")
        ));
    }

    /// Block 1 is at 101 s and its anchor at 10 s: age 91 s, limit inclusive.
    #[test]
    fn stale_anchor_block_is_rejected() {
        let fixture = crate::test_utils::consensus_mpt::Fixture::new(0, 1);
        let genesis = &fixture.headers[&0];
        let parent = ParentInfo {
            number: 0,
            hash: genesis.hash_slow(),
            timestamp: genesis.timestamp,
            gas_limit: genesis.gas_limit,
            gas_used: genesis.gas_used,
            base_fee: genesis.base_fee_per_gas.unwrap(),
            difficulty: genesis.difficulty,
            grandparent_timestamp: 0,
        };
        let envelope = EtnaEnvelope::decode(&fixture.blocks[&1].block.data[0]).unwrap();
        let (fresh, stale) = (91, 90);
        let context = |max_anchor_age| EnvelopeContext {
            recovery: None,
            bft_time_secs: 101,
            miss_bitmap: 0,
            parent: &parent,
            parent_anchor: &fixture.anchors[&0],
            generation: 0,
            genesis: &fixture.snapshot.genesis,
            max_anchor_age,
            params: &fixture.params,
        };

        let facts = verify_envelope(envelope.clone(), context(fresh)).unwrap();
        assert_eq!(facts.envelope.block.header.timestamp - facts.anchor.timestamp, 91);
        let error = verify_envelope(envelope, context(stale)).unwrap_err();
        let violation = rules::RuleViolation::AnchorTooOld { age: 91, max: 90 };
        assert!(
            matches!(&error, ValidationError::Etna(m) if *m == violation.to_string()),
            "{error}"
        );
    }

    #[test]
    fn any_beneficiary_is_accepted() {
        let fixture = crate::test_utils::consensus_mpt::Fixture::new(0, 1);
        let genesis = &fixture.headers[&0];
        let parent = ParentInfo {
            number: 0,
            hash: genesis.hash_slow(),
            timestamp: genesis.timestamp,
            gas_limit: genesis.gas_limit,
            gas_used: genesis.gas_used,
            base_fee: genesis.base_fee_per_gas.unwrap(),
            difficulty: genesis.difficulty,
            grandparent_timestamp: 0,
        };
        let envelope = EtnaEnvelope::decode(&fixture.blocks[&1].block.data[0]).unwrap();
        let context = EnvelopeContext {
            recovery: None,
            bft_time_secs: 101,
            miss_bitmap: 0,
            parent: &parent,
            parent_anchor: &fixture.anchors[&0],
            generation: 0,
            genesis: &fixture.snapshot.genesis,
            max_anchor_age: 7200,
            params: &fixture.params,
        };
        verify_envelope(envelope.clone(), context).unwrap();
        let mut changed = envelope;
        changed.block.header.beneficiary = alloy_primitives::Address::repeat_byte(0x88);
        verify_envelope(changed, context).unwrap();
    }
    #[test]
    fn linked_envelope_checks_the_el_height_and_parent() {
        let (_, committee, keys) = committee(&[1]);
        let parent = B256::repeat_byte(3);
        let block = pair(1, parent, &committee, &keys, None);
        let transaction = &block.block.data[0];
        assert_eq!(
            linked_envelope(transaction, 1, parent).unwrap(),
            EtnaEnvelope::decode(transaction).unwrap()
        );
        for (transaction, height, parent) in [
            (&transaction[..], 2, parent),
            (&transaction[..], 1, B256::repeat_byte(4)),
            (&transaction[1..], 1, parent),
        ] {
            let result = linked_envelope(transaction, height, parent);
            assert!(matches!(result, Err(LanderError::Safety(_))), "{result:?}");
        }
    }
}
