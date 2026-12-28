//! Inspect the actual child of Y, including the bitmap in its EL header.
use super::*;
use crate::{rules, test_utils::test_key};
use etna_core::staking::key_to_seat_slot;
use serde_json::json;
use std::time::{SystemTime, UNIX_EPOCH};
use tendermint::{abci::types::BlockSignatureInfo, block::BlockIdFlag};

// Comet timestamps votes using the system clock. Reserve a past slot
// for each subsequent anchor so even the last one is already available.
// Never adjust the signed timestamps or relax the app's freshness check.
pub(super) fn fresh_pin(remaining: u64) -> u64 {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs();
    let slot = Fixture::l1_timestamp(1) - Fixture::l1_timestamp(0);
    let head = now.saturating_sub(Fixture::l1_timestamp(0)) / slot;
    head.saturating_sub(remaining).max(68)
}

pub(super) fn prepare_seat(app: &Node, fx: &Fixture, y: B256) {
    // The candidate snapshot in Y contains only A in seat zero.
    app.engine().set_storage(
        y,
        fx.params.staking,
        key_to_seat_slot(test_key(1).address()),
        U256::from(1),
    );
}

pub(super) struct NextBlock {
    pin: u64,
    checkpoint: u64,
    started: bool,
    checked: Option<(B256, u128)>,
}

impl NextBlock {
    pub(super) fn new(pin: u64, checkpoint: u64) -> Self {
        Self { pin, checkpoint, started: false, checked: None }
    }

    // Prepare the mock EL's child state without touching its parent.
    // The app still has to validate the bitmap against the parent.
    fn stage(
        &mut self,
        app: &Node,
        roster: Option<&roster_wire::Roster>,
        header: &alloy_consensus::Header,
    ) {
        let state = app.state().unwrap();
        let height = state.last_height + 1;
        assert_eq!((header.number, header.parent_hash), (height, state.parent.hash));
        let extra = rules::decode_extra_data(&header.extra_data).unwrap();
        assert_eq!(extra.generation, 0);
        let miss = extra.miss_bitmap;
        if let Some(roster) = roster {
            if height == 132 {
                // Forge continues a single sibling of 131 per profile.
                let prior = &app.engine().state().chain[&state.last_height].extra_data;
                let prior = rules::decode_extra_data(prior).unwrap();
                assert_eq!(prior.miss_bitmap, [1, 2, 0][roster.profile as usize - 1]);
            }
            roster.install(app, height, miss, header.hash_slow());
        } else {
            assert!(miss <= 1);
        }
        assert!(self.checked.replace((header.hash_slow(), miss)).is_none());
    }

    fn check_seat_read(app: &Node, parent: B256, absent: bool) {
        // A read during preparation can answer the proposer's own
        // process call. Count across both handlers on each node.
        let seat = key_to_seat_slot(test_key(1).address());
        let reads: Vec<_> = app
            .engine()
            .calls()
            .into_iter()
            .filter_map(|call| match call {
                EngineCall::StorageAt { address, hash, slots } if slots.contains(&seat) => {
                    Some((address, hash))
                }
                _ => None,
            })
            .collect();
        assert_eq!(reads, vec![(app.params.staking, parent); usize::from(absent)]);
    }

    pub(super) fn writes_since(app: &Node, start: usize) -> Vec<EngineCall> {
        app.engine()
            .calls()
            .into_iter()
            .skip(start)
            .filter(|call| {
                matches!(call, EngineCall::NewPayload(_) | EngineCall::Forkchoice { .. })
            })
            .collect()
    }

    pub(super) async fn handle(
        &mut self,
        app: &mut Node,
        req: Request,
        roster: Option<&roster_wire::Roster>,
    ) -> Result<Response, AbciError> {
        if !self.started {
            app.l1().set_finalized(self.pin);
            app.engine().state().calls.clear();
            self.started = true;
        }
        match &req {
            Request::Flush | Request::PrepareProposal(_) => app.handle(req).await,
            Request::ProcessProposal(p) => {
                let hash = p.hash;
                let parent = app.state().unwrap().clone();
                let height = p.height.value();
                assert_eq!(height, parent.last_height + 1);
                let votes = &p.proposed_last_commit.as_ref().unwrap().votes;
                let a = test_key(1).address().into_array();
                let vote = votes.iter().find(|v| v.validator.address == a).unwrap();
                let absent = vote.sig_info != BlockSignatureInfo::Flag(BlockIdFlag::Commit);
                // BuildBlock already knows the proposer's header. A later
                // successful fork choice alone cannot prove this call ran.
                let start = app.engine().state().calls.len();
                let reply = app.handle(req).await?;
                assert!(matches!(
                    reply,
                    Response::ProcessProposal(response::ProcessProposal::Accept)
                ));
                let header = &app.verdicts.get(&hash).unwrap().block.header;
                assert_eq!(
                    Self::writes_since(app, start),
                    [EngineCall::NewPayload(header.hash_slow())],
                    "unexpected ProcessProposal engine writes"
                );
                self.stage(app, roster, header);
                Self::check_seat_read(app, parent.parent.hash, absent);
                assert_eq!(app.store.load().unwrap().as_ref(), Some(&parent));
                Ok(reply)
            }
            Request::Echo(e) => {
                assert_eq!(e.message, "header");
                let (hash, miss) = self.checked.unwrap_or_else(|| {
                    // After Commit retrieve the canonical header, including
                    // on a cold delivery with no ProcessProposal response.
                    let state = app.state().unwrap();
                    let header = app.engine().state().chain[&state.last_height].clone();
                    assert_eq!(state.parent.hash, header.hash_slow());
                    let extra = rules::decode_extra_data(&header.extra_data).unwrap();
                    (state.parent.hash, extra.miss_bitmap)
                });
                let message = json!({ "hash": hash.as_slice(), "miss": miss }).to_string();
                Ok(Response::Echo(response::Echo { message }))
            }
            Request::FinalizeBlock(p) => {
                let id = p.hash;
                let parent = app.state().unwrap().clone();
                assert_eq!(p.height.value(), parent.last_height + 1);
                let cold = self.checked.is_none();
                assert_eq!(app.verdicts.get(&id).is_none(), cold);
                if cold {
                    assert!(roster.is_some());
                    assert_eq!(p.txs.len(), 1);
                    let env = crate::EtnaEnvelope::decode(&p.txs[0]).unwrap();
                    self.stage(app, roster, &env.block.header);
                }
                let (el, _) = self.checked.unwrap();
                app.engine().state().calls.clear();
                let reply = app.handle(req).await?;
                let Response::FinalizeBlock(ref block) = reply else { unreachable!() };
                assert_eq!(block.app_hash.as_bytes(), el.as_slice());
                let pending = app.pending.as_ref().unwrap();
                if let Some(roster) = roster {
                    assert!(block.validator_updates.is_empty());
                    roster.check(pending, parent.last_height + 1);
                }
                assert_eq!(pending.last_comet_hash.as_slice(), id.as_bytes());
                assert_eq!(pending.parent.hash, el);
                assert_eq!(pending.anchor.number, self.pin);
                assert_eq!(pending.anchor.inbox.last_checkpoint_height, self.checkpoint);
                // Only a cold decision rechecks the seat and executes the
                // payload here. Both paths must adopt the very same head.
                Self::check_seat_read(app, parent.parent.hash, cold);
                let mut expected = Vec::new();
                if cold {
                    expected.push(EngineCall::NewPayload(el));
                }
                expected.push(EngineCall::Forkchoice {
                    head: el,
                    safe: el,
                    finalized: pending.anchor.inbox.last_checkpoint_hash,
                });
                assert_eq!(Self::writes_since(app, 0), expected);
                assert_eq!(app.store.load().unwrap().as_ref(), Some(&parent));
                Ok(reply)
            }
            Request::Commit => {
                let pending = app.pending.clone().unwrap();
                let reply = app.handle(req).await?;
                let (el, miss) = self.checked.take().unwrap();
                self.started = false;
                let header = app.engine().state().chain[&pending.last_height].clone();
                assert_eq!(header.hash_slow(), el);
                assert_eq!(rules::decode_extra_data(&header.extra_data).unwrap().miss_bitmap, miss);
                assert_eq!(app.state(), Some(&pending));
                assert_eq!(
                    app.store.load_at(pending.last_height).unwrap().as_ref(),
                    Some(&pending)
                );
                assert!(app.pending.is_none() && app.verdicts.0.is_empty());
                Ok(reply)
            }
            _ => panic!("unexpected successor request {req:?}"),
        }
    }
}

#[tokio::test]
#[ignore = "requires the stock CometBFT TestEtnaLateWire binary"]
async fn replay() {
    let fx = late_wire::fixture(38);
    let mut inputs = vec![vec![2, 2, 0]];
    for route in 2..=4 {
        for delivery in 0..=2 {
            inputs.push(vec![3, route, delivery]);
        }
    }
    for input in schedules(inputs) {
        let [power, route, delivery]: [u64; 3] = input.try_into().unwrap();
        let dir = tempfile::tempdir().unwrap();
        late_wire::compare(
            &fx,
            dir.path(),
            power,
            route,
            late_wire::Tail::Together(delivery),
            None,
        )
        .await;
    }
}
