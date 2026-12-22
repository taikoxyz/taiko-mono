//! Property test of whole-block selection ([`BatchBuilder::select`]).

use std::sync::Arc;

use alloy_primitives::Bytes;
use proptest::{collection::vec, prelude::*};

use super::{BatchBuilder, Budgets};
use crate::{
    LanderError, codec,
    test_utils::{
        chain::{Chain, noise},
        payload::published,
    },
};

/// Transaction bytes that deflate cannot shrink, or shrinks to almost nothing.
fn transaction() -> impl Strategy<Value = Bytes> {
    prop_oneof![
        (0usize..=60_000, any::<u64>()).prop_map(|(len, seed)| noise(len, seed).into()),
        (0usize..=60_000, any::<u8>()).prop_map(|(len, byte)| vec![byte; len].into()),
    ]
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 32, ..ProptestConfig::default() })]

    /// Selection returns a nonempty prefix of the decided blocks whose payload fits, and refuses
    /// only a first block that does not fit alone.
    #[test]
    fn selects_a_prefix_within_every_budget(
        transactions in vec(transaction(), 1..=12),
        room in 0.5..=4.0f64,
        max_blocks in 1usize..=12,
        deflate in 0usize..=2 << 20,
    ) {
        let decided = transactions.len();
        let chain = Arc::new(Chain::new(0, decided as u64));
        let mut executions = vec![];
        {
            let mut state = chain.state();
            let mut parent = state.snapshot.checkpoint_hash;
            for (height, transaction) in (1..).zip(transactions) {
                let execution = &mut state.blocks.get_mut(&height).unwrap().execution;
                execution.header.parent_hash = parent;
                execution.transactions = vec![transaction];
                parent = execution.header.hash_slow();
                executions.push(execution.clone());
            }
        }
        let first = codec::compress(&alloy_rlp::encode(&executions[0])).len();
        let payload = (first as f64 * room) as usize;
        let mut builder = BatchBuilder::new(chain.clone(), chain.clone(), max_blocks);
        builder.budgets = Budgets { payload, deflate, ..Budgets::default() };
        let runtime = tokio::runtime::Builder::new_current_thread().build()?;
        let end = max_blocks.min(decided);
        match runtime.block_on(builder.select(&chain.inbox(), end as u64)) {
            Ok(selection) => {
                let selected = selection.blocks.len();
                prop_assert!((1..=end).contains(&selected));
                prop_assert!(selection.payload.len() <= payload);
                prop_assert_eq!(published(&selection.payload), &executions[..selected]);
            }
            Err(LanderError::Capacity(reason)) => {
                prop_assert!(first > payload, "{} fits {}, yet: {}", first, payload, reason);
            }
            Err(error) => return Err(TestCaseError::fail(format!("unexpected error: {error}"))),
        }
    }
}
