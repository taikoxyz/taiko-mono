//! The node's own L1 source, noting when each `finalized` answer was first seen for the
//! proposer's anchor hold.

use std::{
    collections::BTreeMap,
    ops::Deref,
    sync::{Mutex, PoisonError},
};

use alloy_primitives::{Address, B256, Bytes, U256};
use async_trait::async_trait;
use tokio::time::{Duration, Instant};

use crate::{
    l1::{L1Error, L1Source, RawL1Header},
    types::AccountWitness,
};

/// How many distinct `finalized` numbers above the committed anchor [`OwnL1`] remembers.
/// About eleven accrue between anchor moves, so the bound only matters while the chain stalls.
const MAX_SIGHTINGS: usize = 64;

/// The node's own L1 source `L`, remembering when its `finalized` answer first showed each
/// number. It derefs to `L`.
///
/// All own-L1 reads go through it (the trust worker polls about once a second), so the anchor
/// hold counts from the first sighting whether or not this node proposed since.
#[derive(Debug)]
pub struct OwnL1<L> {
    /// The source every read is passed to.
    inner: L,
    /// The first instant each `finalized` number was read, at most [`MAX_SIGHTINGS`] of them.
    sightings: Mutex<BTreeMap<u64, Instant>>,
}

impl<L> OwnL1<L> {
    /// Wraps `inner` with no sighting yet.
    pub(super) fn new(inner: L) -> Self {
        Self { inner, sightings: Mutex::default() }
    }

    /// Notes that the own L1 reported `number` as finalized now, unless it did before.
    fn note_finalized(&self, number: u64) {
        let mut seen = self.sightings.lock().unwrap_or_else(PoisonError::into_inner);
        seen.entry(number).or_insert_with(Instant::now);
        while seen.len() > MAX_SIGHTINGS {
            seen.pop_first();
        }
    }

    /// The newest finalized number in `(floor, finalized]` first seen at least `hold` ago, where
    /// `floor` is the committed anchor and `finalized` the current answer: a lagging L1 view must
    /// not pick a block its own ProcessProposal rejects as not final. Prunes sightings at or
    /// below `floor`: anchors never go lower.
    pub(super) fn settled_finalized_above(
        &self,
        floor: u64,
        finalized: u64,
        hold: Duration,
    ) -> Option<u64> {
        let mut seen = self.sightings.lock().unwrap_or_else(PoisonError::into_inner);
        match floor.checked_add(1) {
            Some(above) => *seen = seen.split_off(&above),
            None => seen.clear(),
        }
        seen.range(..=finalized)
            .rev()
            .find(|(_, first)| first.elapsed() >= hold)
            .map(|(number, _)| *number)
    }
}

impl<L> Deref for OwnL1<L> {
    type Target = L;

    /// The wrapped source.
    fn deref(&self) -> &L {
        &self.inner
    }
}

#[async_trait]
impl<L: L1Source> L1Source for OwnL1<L> {
    /// The wrapped source's answer, noted with the instant it was first seen.
    async fn finalized_number(&self) -> Result<u64, L1Error> {
        let number = self.inner.finalized_number().await?;
        self.note_finalized(number);
        Ok(number)
    }

    /// Passed through.
    async fn canonical_hash(&self, number: u64) -> Result<B256, L1Error> {
        self.inner.canonical_hash(number).await
    }

    /// Passed through.
    async fn header(&self, number: u64) -> Result<RawL1Header, L1Error> {
        self.inner.header(number).await
    }

    /// Passed through.
    async fn account_witness(
        &self,
        address: Address,
        slots: &[B256],
        block: u64,
    ) -> Result<AccountWitness, L1Error> {
        self.inner.account_witness(address, slots, block).await
    }

    /// Passed through.
    async fn finalized_unzen_hash(
        &self,
        inbox: Address,
        hash: B256,
    ) -> Result<Option<B256>, L1Error> {
        self.inner.finalized_unzen_hash(inbox, hash).await
    }

    /// Passed through.
    async fn call_at(&self, address: Address, input: Bytes, hash: B256) -> Result<Bytes, L1Error> {
        self.inner.call_at(address, input, hash).await
    }

    /// Passed through.
    async fn inbox_logs(
        &self,
        inbox: Address,
        topic0: B256,
        topic1: B256,
        from: u64,
        to: u64,
    ) -> Result<Vec<Bytes>, L1Error> {
        self.inner.inbox_logs(inbox, topic0, topic1, from, to).await
    }

    /// Passed through.
    async fn storage_at(&self, address: Address, slot: B256, block: u64) -> Result<U256, L1Error> {
        self.inner.storage_at(address, slot, block).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::MockL1;

    #[tokio::test(start_paused = true)]
    async fn finalized_sightings_keep_the_first_instant_above_the_anchor() {
        let hold = Duration::from_secs(12);
        let l1 = OwnL1::new(MockL1::new(64));
        assert_eq!(l1.settled_finalized_above(63, 96, Duration::ZERO), None);
        assert_eq!(l1.finalized_number().await, Ok(64));
        tokio::time::advance(Duration::from_secs(5)).await;
        assert_eq!(l1.finalized_number().await, Ok(64), "a repeated answer keeps its instant");
        l1.set_finalized(96);
        assert_eq!(l1.finalized_number().await, Ok(96));
        assert_eq!(
            l1.settled_finalized_above(63, 96, Duration::ZERO),
            Some(96),
            "no hold: the newest"
        );
        assert_eq!(l1.settled_finalized_above(63, 96, Duration::from_secs(5)), Some(64));
        assert_eq!(l1.settled_finalized_above(63, 96, hold), None, "64 was first seen 5 s ago");
        tokio::time::advance(Duration::from_secs(7)).await;
        assert_eq!(l1.settled_finalized_above(63, 96, hold), Some(64), "first seen 12 s ago");
        assert_eq!(l1.settled_finalized_above(64, 96, hold), None, "64 pruned; 96 seen 7 s ago");
        assert_eq!(l1.settled_finalized_above(63, 96, Duration::ZERO), Some(96), "64 stays pruned");
        tokio::time::advance(Duration::from_secs(5)).await;
        assert_eq!(l1.settled_finalized_above(63, 96, hold), Some(96));
        assert_eq!(
            l1.settled_finalized_above(63, 95, hold),
            None,
            "96 is above the current answer"
        );
        assert_eq!(l1.settled_finalized_above(96, 96, Duration::ZERO), None);
        assert_eq!(l1.settled_finalized_above(u64::MAX, u64::MAX, Duration::ZERO), None);

        for number in 100..100 + MAX_SIGHTINGS as u64 + 10 {
            l1.set_finalized(number);
            l1.finalized_number().await.unwrap();
        }
        let seen = l1.sightings.lock().unwrap();
        assert_eq!(seen.len(), MAX_SIGHTINGS);
        assert_eq!(seen.first_key_value().map(|(n, _)| *n), Some(110));
    }
}
