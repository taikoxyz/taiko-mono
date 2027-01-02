//! Relay a verified precommit immediately or after the successor commits.

use std::fs;

use alloy_primitives::B256;

use super::*;

fn relay_sample(
    eligible: &BTreeSet<usize>,
    queued: &BTreeSet<usize>,
    sent: &BTreeSet<usize>,
    after: &BTreeSet<usize>,
    released: bool,
) -> Result<Option<(u64, u64)>> {
    ensure!(released || sent.is_empty(), "vote forwarded before release");
    ensure!(queued.is_subset(after) && sent.is_subset(after), "inconsistent vote receipts");
    if queued != after || queued.is_disjoint(eligible) || (released && sent != queued) {
        return Ok(None);
    }
    Ok(Some((u64::from(!queued.is_empty()), u64::from(!sent.is_empty()))))
}

#[test]
fn requires_stable_successor_receipt() -> Result<()> {
    let eligible = BTreeSet::from([0, 1, 2, 3]);
    let other = BTreeSet::from([5]);
    let both = BTreeSet::from([2, 5]);
    let none = BTreeSet::new();
    let read =
        |before, sent, after, released| relay_sample(&eligible, before, sent, after, released);
    assert_eq!(read(&other, &other, &other, true)?, None);
    assert_eq!(read(&other, &both, &both, true)?, None);
    assert_eq!(read(&both, &other, &both, true)?, None);
    assert!(read(&both, &other, &both, false).is_err());
    assert!(read(&both, &none, &other, false).is_err());
    assert_eq!(read(&both, &none, &both, false)?, Some((1, 0)));
    assert_eq!(read(&both, &both, &both, true)?, Some((1, 1)));
    Ok(())
}

pub(super) struct Delivery {
    at: u64,
    sender: usize,
    direct: bool,
    pub(super) round: u64,
    pub(super) hash: B256,
}

impl Delivery {
    pub(super) fn release(net: &Devnet, at: u64) -> Result<()> {
        for i in 0..net.keys().len() {
            fs::write(net.comet_home(i).join(format!("formal-vote-{at}.release")), [])?;
        }
        Ok(())
    }

    pub(super) fn arm(net: &Devnet, at: u64, sender: usize, direct: bool) -> Result<()> {
        if direct {
            Self::release(net, at)?;
        }
        for i in 0..net.keys().len() {
            fs::write(
                net.comet_home(i).join(format!("formal-vote-{at}.pub")),
                net.keys()[sender].pubkey().as_bytes(),
            )?;
        }
        Ok(())
    }

    pub(super) async fn observe(
        net: &Devnet,
        at: u64,
        sender: usize,
        direct: bool,
    ) -> Result<Self> {
        let commit = net.cmt(0).call("commit", &[("height", at.to_string())]).await?;
        let round = commit["signed_header"]["commit"]["round"].as_u64().context("commit round")?;
        let hash = comet_hash(net, 0, at).await?;
        Ok(Self { at, sender, direct, round, hash })
    }

    fn receipt(&self, net: &Devnet, kind: &str) -> Result<BTreeSet<usize>> {
        let name = format!("formal-vote-{}-{}.{kind}", self.at, self.round);
        let mut peers = BTreeSet::new();
        for i in 0..net.keys().len() {
            let path = net.comet_home(i).join(&name);
            if path.try_exists()? {
                assert_eq!(fs::read_to_string(path)?.parse::<B256>()?, self.hash);
                if i != self.sender {
                    peers.insert(i);
                }
            }
        }
        Ok(peers)
    }

    pub(super) async fn relay(
        &self,
        net: &Devnet,
        next: &Set,
        released: bool,
    ) -> Result<(u64, u64)> {
        let eligible: BTreeSet<_> = net
            .keys()
            .iter()
            .enumerate()
            .filter(|(_, k)| next.iter().any(|(id, _)| *id == k.pubkey()))
            .map(|(i, _)| i)
            .collect();
        wait_until("precommit at a successor voter", WAIT, POLL, || async {
            check_apps(net)?;
            // Receipts appear independently at each peer. Retry if another
            // peer queued a vote while we were reading the acknowledgements.
            let queued = self.receipt(net, "queued")?;
            let sent = self.receipt(net, "sent")?;
            let after = self.receipt(net, "queued")?;
            let sample = relay_sample(&eligible, &queued, &sent, &after, self.direct || released)
                .map_err(test_harness::Fatal)?;
            Ok(sample)
        })
        .await
    }

    async fn sample(&self, net: &Devnet, sets: &Committees, step: u64) -> Result<[u64; 16]> {
        let Self { at, sender, direct, .. } = *self;
        let tip = net.app_state(0)?.last_height;
        let checkpoint = net.app_state(0)?.anchor.inbox.last_checkpoint_height;
        let minimum = sets.unit * U256::from(8);
        let [_, _, _, _, signing, following, ..] =
            sets.sample(net, 0, at, minimum, tip == at).await?;
        let key = net.keys()[sender].pubkey();
        let members = net.cmt(0).signing_set(at).await?;
        let next = net.cmt(0).signing_set(at + 1).await?;
        let weight = members.iter().find(|(id, _)| *id == key).context("departing voter")?.1;
        let total: u128 = members.iter().map(|(_, w)| u128::from(*w)).sum();
        assert!(3 * u128::from(weight) < total);
        assert!(next.iter().all(|(id, _)| *id != key));
        // sample() checked both complete rosters. Each candidate has two
        // normalized stake units, each fallback member has one.
        assert!(members.iter().all(|(_, power)| *power == weight));
        let (observed, relayed) = self.relay(net, &next, step >= 3).await?;
        for i in 0..net.keys().len() {
            assert_eq!(net.app_state(i)?.last_height, tip);
            assert_eq!(net.cmt(i).latest_height().await?, tip);
        }
        let commit = net.cmt(0).call("commit", &[("height", at.to_string())]).await?;
        let canonical = commit["canonical"].as_bool().context("commit type")?;
        assert_eq!(canonical, tip > at);
        assert_eq!(commit["signed_header"]["commit"]["round"], self.round);
        assert_eq!(comet_hash(net, 0, at).await?, self.hash);
        let (counted, ballot, charged, live) = if canonical {
            let counted = handover_delay::confirmed(net, sender, at, &members).await?;
            let votes = weighted_commit(net, 0, at, &members).await?;
            assert!(direct || !counted);
            let mut ballot = 0u64;
            for (i, k) in net.keys().iter().enumerate() {
                if votes.contains(&k.pubkey().address()) {
                    ballot |= 1 << i;
                }
            }
            let mask = extra_data_of(&net.l2_provider(0), at + 1).await?.miss_bitmap;
            // Validate the actual seat bits before normalizing them by key.
            // Shared keys still hold seats when signing in fallback.
            let store = Store::new(net.app_data_dir(0));
            let block = |h| -> Result<_> {
                Ok(BlockId::hash_canonical(
                    store.load_at(h)?.context("retained state")?.parent.hash,
                ))
            };
            let (mut expected, mut charged, mut live) = (0u128, 0u64, 0u64);
            for (i, bond) in sets.bonds.iter().enumerate() {
                let voter = i + 2;
                let pk = net.keys()[voter].pubkey();
                let before = sets.staking.miss_count(bond.seat, block(at)?).await?;
                let after = sets.staking.miss_count(bond.seat, block(at + 1)?).await?;
                if members.iter().any(|(id, _)| *id == pk) && !votes.contains(&pk.address()) {
                    expected |= 1u128 << bond.seat;
                    assert_eq!(after, before + 1);
                } else {
                    assert_eq!(after, 0);
                }
                if mask & (1u128 << bond.seat) != 0 {
                    charged |= 1u64 << voter;
                }
                if voter == sender {
                    // The departing candidate cannot miss H+1. Its counter
                    // clears at H+2 even if the late signature was ignored.
                    let current = sets.staking.miss_count(bond.seat, block(tip)?).await?;
                    assert_eq!(current, if tip == at + 1 { after } else { 0 });
                    live = u64::from(current != 0);
                }
            }
            assert_eq!(mask, expected);
            (u64::from(counted), ballot, charged, live)
        } else {
            (0, 0, 0, 0)
        };
        Ok([
            at,
            sender as u64,
            u64::from(direct),
            step,
            tip,
            checkpoint,
            signing,
            following,
            signing,
            observed,
            relayed,
            u64::from(canonical),
            counted,
            ballot,
            charged,
            live,
        ])
    }
}

async fn check(at: u64, sender: usize, direct: u64) -> Result<()> {
    assert!(direct <= 1);
    let direct = direct == 1;
    assert!(matches!((at, sender), (138, 4 | 5) | (139, 0 | 1)));
    let spec = DevnetSpec {
        validators: 6,
        fallback_keys: 4,
        timeout_commit_ms: 400,
        ..Default::default()
    };
    let hold = spec.stall_hold();
    let mut net = Devnet::start(spec).await?;
    assert_eq!(net.params().unsettled_limit, 12);
    let sets = Committees::register(&net).await?;
    bridge_checkpoints(&mut net, 120).await?;
    Delivery::arm(&net, at, sender, direct)?;
    let mut rows = Vec::new();
    let mut delivery = None;
    for h in 136..=at + 2 {
        let threshold = match h {
            137 => Some(U256::MAX),
            138 => Some(sets.unit * U256::from(8)),
            _ => None,
        };
        let pin = land_with_minimum(&net, h - 12, threshold).await?;
        assert_eq!(stop_at_limit(&net, h - 12, pin, hold).await?, h);
        if h == at {
            let vote = Delivery::observe(&net, at, sender, direct).await?;
            rows.push(vote.sample(&net, &sets, 1).await?);
            delivery = Some(vote);
        } else if h == at + 1 {
            let vote = delivery.as_ref().context("missing observed precommit")?;
            rows.push(vote.sample(&net, &sets, 2).await?);
            if !direct {
                Delivery::release(&net, at)?;
            }
            rows.push(vote.sample(&net, &sets, 3).await?);
        } else if h == at + 2 {
            rows.push(delivery.as_ref().unwrap().sample(&net, &sets, 4).await?);
        }
    }
    net.stop().await?;
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn driven() -> Result<()> {
    let (at, sender, direct) = serde_json::from_str(&env::var("ETNA_DELIVERY")?)?;
    check(at, sender, direct).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn candidate() -> Result<()> {
    check(138, 5, 0).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn fallback() -> Result<()> {
    check(139, 1, 0).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn candidate_direct() -> Result<()> {
    check(138, 5, 1).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn fallback_direct() -> Result<()> {
    check(139, 1, 1).await
}
