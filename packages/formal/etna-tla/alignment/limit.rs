//! Probe the next unsigned proposal on two independently finalized L1 views.
use super::*;
use crate::{EtnaEnvelope, rules};
use serde_json::json;
use successor::NextBlock;

pub(super) struct Probe {
    fx: Fixture,
    pin: u64,
    miss: u128,
}

impl Probe {
    pub(super) fn new(fx: &Fixture, pin: u64) -> Self {
        Self { fx: fx.clone(), pin, miss: 3 }
    }

    async fn echo(&self, app: &mut Node, command: &str) -> Result<Response, AbciError> {
        let next = self.pin + 1;
        match command {
            "limit/include" => {
                let target =
                    InboxStorage { min_total_stake: U256::from(1), ..landed(app, &self.fx, 129) };
                insert(app.l1(), &self.fx, next, &target, 128, None);
            }
            "limit/final" => app.l1().set_finalized(next),
            "limit/poll" => read_record(app, false, 129, next).await?,
            "limit/read" => {}
            _ => panic!("unexpected limit command {command}"),
        }
        let (tip, finalized) = {
            let l1 = app.l1().state();
            (*l1.headers.last_key_value().unwrap().0, l1.finalized)
        };
        let cut = |number| self.fx.anchor_state(app.l1(), number).inbox.last_checkpoint_height;
        let state = app.state().unwrap();
        let target = app.trust.target.as_ref().unwrap();
        assert!(app.trust.is_ready());
        let matched = app.store.load_at(target.height).unwrap().unwrap();
        assert_eq!(target.l1_hash, app.l1().state().headers[&target.l1_number].hash());
        assert_eq!(target.hash, matched.parent.hash);
        assert_eq!(target.comet_hash, Some(matched.last_comet_hash));
        let message = json!({
            "height": state.last_height,
            "checkpoint": state.anchor.inbox.last_checkpoint_height,
            "included": cut(tip), "finalized": cut(finalized),
            "matched": target.height, "miss": self.miss,
        })
        .to_string();
        Ok(Response::Echo(response::Echo { message }))
    }

    pub(super) async fn handle(
        &mut self,
        app: &mut Node,
        req: Request,
    ) -> Result<Response, AbciError> {
        let parent = app.state().unwrap().clone();
        assert_eq!((parent.last_height, parent.anchor.number), (132, self.pin));
        let start = app.engine().state().calls.len();
        let l1_start = app.l1().state().calls.len();
        let polling = matches!(&req, Request::Echo(e) if e.message == "limit/poll");
        let finalized = app.l1().state().finalized;
        let mut expected = Vec::new();
        let result = match &req {
            Request::Flush => app.handle(req).await?,
            Request::Echo(e) => self.echo(app, &e.message).await?,
            Request::PrepareProposal(p) => {
                assert_eq!(p.height.value(), 133);
                // Restore the normal off-interval policy after the setup blocks.
                app.opts.anchor_interval = AppOptions::default().anchor_interval;
                app.opts.anchor_hold = AppOptions::default().anchor_hold;
                assert_ne!(133 % app.opts.anchor_interval, 0);
                // Isolate the height limit from the other reason to move
                // off interval. Even the inherited anchor is fresh.
                let ts = rules::block_timestamp(
                    parent.parent.timestamp,
                    crate::app::unix_secs(p.time),
                    parent.anchor.timestamp,
                );
                rules::check_anchor_freshness(ts, parent.anchor.timestamp, parent.max_anchor_age)
                    .unwrap();
                let reply = app.handle(req).await?;
                let Response::PrepareProposal(ref block) = reply else { unreachable!() };
                let builds = app
                    .engine()
                    .calls()
                    .into_iter()
                    .skip(start)
                    .filter(|c| matches!(c, EngineCall::BuildBlock { .. }))
                    .count();
                if finalized == self.pin {
                    assert!(block.txs.is_empty());
                    assert_eq!(app.halt.as_deref(), Some("back_pressure"));
                    assert_eq!(builds, 0);
                } else {
                    assert_eq!(builds, 1);
                    assert!(app.halt.is_none());
                    assert_eq!(block.txs.len(), 1);
                    let env = EtnaEnvelope::decode(&block.txs[0]).unwrap();
                    assert_eq!(env.anchor, Some(self.fx.anchor_witness(app.l1(), self.pin + 1)));
                    assert_eq!(env.block.header.parent_hash, parent.parent.hash);
                }
                reply
            }
            Request::ProcessProposal(p) => {
                assert_eq!(p.height.value(), 133);
                let id = p.hash;
                let placeholder = p.txs.is_empty();
                let prior = app.halt.clone();
                let reply = app.handle(req).await?;
                let Response::ProcessProposal(ref verdict) = reply else { unreachable!() };
                // A new execution alone cannot show that a repeated request
                // also checked this node's current finality and ancestry.
                let reads: Vec<_> = app
                    .l1()
                    .calls()
                    .into_iter()
                    .skip(l1_start)
                    .filter(|call| matches!(call, L1Call::Finalized | L1Call::CanonicalHash(_)))
                    .collect();
                let ancestry: Vec<_> = app
                    .engine()
                    .calls()
                    .into_iter()
                    .skip(start)
                    .filter_map(|call| match call {
                        EngineCall::HeaderByNumber(h) => Some(h),
                        _ => None,
                    })
                    .collect();
                if placeholder || finalized == self.pin {
                    assert_eq!(*verdict, response::ProcessProposal::Reject);
                    assert!(ancestry.is_empty());
                    let reason = if placeholder {
                        assert!(reads.is_empty());
                        prior.as_deref().unwrap_or("placeholder_proposal")
                    } else {
                        assert_eq!(reads, [L1Call::Finalized]);
                        "anchor_not_final"
                    };
                    assert_eq!(app.halt.as_deref(), Some(reason));
                    assert!(app.verdicts.get(&id).is_none());
                    self.miss = 3;
                } else {
                    assert_eq!(*verdict, response::ProcessProposal::Accept);
                    assert_eq!(reads, [L1Call::Finalized, L1Call::CanonicalHash(self.pin + 1)]);
                    assert_eq!(ancestry, [129]);
                    assert!(app.halt.is_none());
                    let cached = app.verdicts.get(&id).unwrap();
                    assert_eq!(cached.anchor, self.fx.anchor_state(app.l1(), self.pin + 1));
                    let header = &cached.block.header;
                    assert_eq!((header.number, header.parent_hash), (133, parent.parent.hash));
                    self.miss = rules::decode_extra_data(&header.extra_data).unwrap().miss_bitmap;
                    expected.push(EngineCall::NewPayload(header.hash_slow()));
                }
                reply
            }
            _ => panic!("unexpected limit request {req:?}"),
        };
        if !polling {
            let record = inbox::landing_record_slots(129);
            for call in &app.l1().calls()[l1_start..] {
                if let L1Call::AccountWitness { slots, .. } = call {
                    assert!(!record.iter().any(|slot| slots.contains(slot)));
                }
            }
        }
        assert_eq!(NextBlock::writes_since(app, start), expected);
        assert_eq!(app.state(), Some(&parent));
        assert_eq!(app.engine().state().chain[&132].hash_slow(), parent.parent.hash);
        assert_eq!(app.store.load().unwrap().as_ref(), Some(&parent));
        assert!(app.pending.is_none());
        Ok(result)
    }
}
