use alethia_reth_consensus::validation::ANCHOR_V3_V4_GAS_LIMIT;
use alloy_primitives::Address;
use protocol::shasta::{
    constants::{
        BLOCK_GAS_LIMIT_MAX_CHANGE, GAS_LIMIT_DENOMINATOR, MAX_BLOCK_GAS_LIMIT,
        MIN_BLOCK_GAS_LIMIT, max_anchor_offset_for_chain, timestamp_max_offset_for_chain,
    },
    manifest::DerivationSourceManifest,
};
use thiserror::Error;

/// Input data required to validate metadata for a single derivation source.
#[derive(Debug, Clone, Copy)]
pub struct ValidationContext {
    /// Timestamp of the parent L2 block.
    pub parent_timestamp: u64,
    /// Gas limit of the parent L2 block (includes the anchor transaction gas when non-genesis).
    pub parent_gas_limit: u64,
    /// Number of the parent L2 block.
    pub parent_block_number: u64,
    /// Anchor block number used by the parent L2 block.
    pub parent_anchor_block_number: u64,
    /// Timestamp provided by the L1 proposal event.
    pub proposal_timestamp: u64,
    /// L1 block number in which the proposal was accepted.
    pub origin_block_number: u64,
    /// Indicates whether the proposal is a forced inclusion.
    pub is_forced_inclusion: bool,
    /// Activation timestamp of the Shasta fork.
    pub fork_timestamp: u64,
    /// L2 chain ID used for chain-aware validation bounds.
    pub chain_id: u64,
}

/// Parameters required to populate inherited metadata for forced/default manifests.
#[derive(Debug, Clone, Copy)]
pub struct InheritedMetadataInput {
    /// Timestamp of the parent block.
    pub parent_timestamp: u64,
    /// Proposal timestamp from the L1 proposal event.
    pub proposal_timestamp: u64,
    /// Shasta fork activation timestamp for the chain.
    pub fork_timestamp: u64,
    /// Proposer coinbase inherited by blocks in forced/default manifests.
    pub proposer: Address,
    /// Anchor block number inherited by blocks in forced/default manifests.
    pub anchor_block_number: u64,
    /// Number of the parent L2 block.
    pub parent_block_number: u64,
    /// Gas limit of the parent L2 block.
    pub parent_gas_limit: u64,
    /// L2 chain ID used for chain-aware inherited timestamp bounds.
    pub chain_id: u64,
}

/// Errors that can occur during manifest validation.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum ValidationError {
    /// Manifest contained no blocks.
    #[error("derivation source manifest contains no blocks")]
    EmptyManifest,
    /// Manifest failed validation and should be defaulted.
    #[error("derivation source manifest failed validation and should be defaulted")]
    DefaultManifest,
}

/// Validate a derivation source manifest according to the Shasta metadata rules.
pub fn validate_source_manifest(
    manifest: &DerivationSourceManifest,
    ctx: &ValidationContext,
) -> Result<(), ValidationError> {
    if manifest.blocks.is_empty() {
        return Err(ValidationError::EmptyManifest);
    }

    if !validate_timestamps(
        manifest,
        ctx.parent_timestamp,
        ctx.proposal_timestamp,
        ctx.fork_timestamp,
        ctx.chain_id,
    ) || !validate_anchor_numbers(
        manifest,
        ctx.origin_block_number,
        ctx.parent_anchor_block_number,
        ctx.is_forced_inclusion,
        ctx.chain_id,
    ) || !validate_gas_limit(manifest, ctx.parent_block_number, ctx.parent_gas_limit)
    {
        return Err(ValidationError::DefaultManifest);
    }

    Ok(())
}

/// Ensure every block timestamp falls within the allowed window derived from the parent block,
/// proposal timestamp, and fork activation point.
fn validate_timestamps(
    manifest: &DerivationSourceManifest,
    parent_timestamp: u64,
    proposal_timestamp: u64,
    fork_timestamp: u64,
    chain_id: u64,
) -> bool {
    let mut parent_ts = parent_timestamp;

    for block in &manifest.blocks {
        let lower_bound =
            compute_timestamp_lower_bound(parent_ts, proposal_timestamp, fork_timestamp, chain_id);
        if lower_bound > proposal_timestamp {
            return false;
        }

        if block.timestamp < lower_bound || block.timestamp > proposal_timestamp {
            return false;
        }

        parent_ts = block.timestamp;
    }

    true
}

/// Compute the minimum valid timestamp for the next block in the sequence.
fn compute_timestamp_lower_bound(
    parent_timestamp: u64,
    proposal_timestamp: u64,
    fork_timestamp: u64,
    chain_id: u64,
) -> u64 {
    let timestamp_max_offset = timestamp_max_offset_for_chain(chain_id);
    let lower_bound = parent_timestamp.saturating_add(1);

    // Only tighten the bound when the proposal exceeds the offset.
    let lower_bound = if proposal_timestamp > timestamp_max_offset {
        lower_bound.max(proposal_timestamp - timestamp_max_offset)
    } else {
        lower_bound
    };

    lower_bound.max(fork_timestamp)
}

/// Ensure anchor numbers progress monotonically and remain within the protocol bounds.
fn validate_anchor_numbers(
    manifest: &DerivationSourceManifest,
    origin_block_number: u64,
    parent_anchor_block_number: u64,
    is_forced_inclusion: bool,
    chain_id: u64,
) -> bool {
    let mut parent_anchor = parent_anchor_block_number;
    let mut highest_anchor = parent_anchor_block_number;
    let max_anchor_offset = max_anchor_offset_for_chain(chain_id);

    for block in &manifest.blocks {
        let anchor = block.anchor_block_number;

        if anchor < parent_anchor {
            return false;
        }

        if anchor > origin_block_number {
            return false;
        }

        if origin_block_number > max_anchor_offset {
            let min_allowed = origin_block_number - max_anchor_offset;
            if anchor < min_allowed {
                return false;
            }
        }

        if anchor > highest_anchor {
            highest_anchor = anchor;
        }

        parent_anchor = anchor;
    }

    if !is_forced_inclusion && highest_anchor <= parent_anchor_block_number {
        return false;
    }

    true
}

/// Ensure each block's gas limit respects both the per-block delta and absolute bounds.
fn validate_gas_limit(
    manifest: &DerivationSourceManifest,
    parent_block_number: u64,
    parent_gas_limit: u64,
) -> bool {
    let mut effective_parent_gas_limit =
        effective_parent_gas_limit(parent_block_number, parent_gas_limit);

    for block in &manifest.blocks {
        let (lower_bound, upper_bound) = gas_limit_bounds(effective_parent_gas_limit);
        if block.gas_limit < lower_bound || block.gas_limit > upper_bound {
            return false;
        }

        effective_parent_gas_limit = block.gas_limit;
    }

    true
}

/// Compute the valid gas-limit bounds from the effective parent gas limit.
fn gas_limit_bounds(parent_gas_limit: u64) -> (u64, u64) {
    let parent = u128::from(parent_gas_limit);
    let denominator = u128::from(GAS_LIMIT_DENOMINATOR);
    let change = u128::from(BLOCK_GAS_LIMIT_MAX_CHANGE);
    let upper = parent.saturating_mul(denominator.saturating_add(change)) / denominator;
    let upper = upper.min(u128::from(MAX_BLOCK_GAS_LIMIT)) as u64;
    let lower = parent.saturating_mul(denominator.saturating_sub(change)) / denominator;
    let lower = lower.max(u128::from(MIN_BLOCK_GAS_LIMIT)).min(u128::from(upper)) as u64;

    (lower, upper)
}

/// Compute the parent gas limit after discounting anchor gas for non-genesis parents.
fn effective_parent_gas_limit(parent_block_number: u64, parent_gas_limit: u64) -> u64 {
    if parent_block_number == 0 {
        parent_gas_limit
    } else {
        parent_gas_limit.saturating_sub(ANCHOR_V3_V4_GAS_LIMIT)
    }
}

/// Populate each block with inherited metadata (timestamp, anchor, gas limit, coinbase)
/// using the parent block’s values so forced-inclusion segments and default manifests have
/// consistent metadata prior to validation.
pub fn apply_inherited_metadata(
    manifest: &mut DerivationSourceManifest,
    input: InheritedMetadataInput,
) {
    let mut parent_ts = input.parent_timestamp;
    let parent_gas_limit =
        effective_parent_gas_limit(input.parent_block_number, input.parent_gas_limit);

    for block in &mut manifest.blocks {
        let lower_bound = compute_timestamp_lower_bound(
            parent_ts,
            input.proposal_timestamp,
            input.fork_timestamp,
            input.chain_id,
        );
        block.timestamp = lower_bound;
        block.coinbase = input.proposer;
        block.anchor_block_number = input.anchor_block_number;
        block.gas_limit = parent_gas_limit;
        parent_ts = lower_bound;
    }
}

#[cfg(test)]
mod tests {
    use alloy_primitives::Address;
    use protocol::shasta::constants::TAIKO_HOODI_CHAIN_ID;

    use super::*;

    #[test]
    fn apply_inherited_metadata_respects_fork_lower_bound() {
        let mut manifest = DerivationSourceManifest::default();
        apply_inherited_metadata(
            &mut manifest,
            InheritedMetadataInput {
                parent_timestamp: 1_000,
                proposal_timestamp: 1_100,
                fork_timestamp: 1_200,
                proposer: Address::repeat_byte(0xAA),
                anchor_block_number: 50,
                parent_block_number: 10,
                parent_gas_limit: 30_000_000,
                chain_id: TAIKO_HOODI_CHAIN_ID,
            },
        );

        assert_eq!(manifest.blocks[0].timestamp, 1_200);
        assert_eq!(manifest.blocks[0].coinbase, Address::repeat_byte(0xAA));
    }

    /// Only this check stops an empty forced inclusion source from deriving no block.
    #[test]
    fn an_empty_forced_inclusion_manifest_is_refused() {
        let ctx = ValidationContext {
            parent_timestamp: 1_000,
            parent_gas_limit: 30_000_000,
            parent_block_number: 1,
            parent_anchor_block_number: 90,
            proposal_timestamp: 1_010,
            origin_block_number: 100,
            is_forced_inclusion: true,
            fork_timestamp: 0,
            chain_id: TAIKO_HOODI_CHAIN_ID,
        };
        let manifest = DerivationSourceManifest { blocks: vec![] };
        assert_eq!(validate_source_manifest(&manifest, &ctx), Err(ValidationError::EmptyManifest));
    }
}
