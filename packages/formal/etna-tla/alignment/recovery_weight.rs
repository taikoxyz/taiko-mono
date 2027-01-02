//! Two delayed readers at an exact two-thirds boundary and just above it.
use super::*;
use crate::weight_setup::{self, Set};

struct Trial {
    a: usize,
    heavy: u64,
    replace: u64,
    members: Set,
    votes: votes::Ballots,
    rows: Vec<[u64; 19]>,
}

// Read the app file and the matching canonical EL state. When Comet
// already stored a decision the app can still be waiting at its limit.
pub(super) async fn local(
    f: &ContractFixture,
    n: &ContractConsensus,
    i: usize,
    view: &View,
    pin: Pin,
    tip: u64,
    checkpoint_signers: &Set,
) -> Result<[u64; 3]> {
    let c = checkpoint_as(f, n, pin, checkpoint_signers).await?;
    wait_until("local Comet block", LIMIT, POLL, || async {
        n.check_apps()?;
        Ok((stored(n, i).await? == tip).then_some(()))
    })
    .await?;
    if tip > c + 4 {
        let (tags, headers) = view.counts(pin).await?;
        wait_until("repeat delayed L1 read", LIMIT, POLL, || async {
            n.check_apps()?;
            let now = view.counts(pin).await?;
            Ok((now.0 >= tags + 2 && now.1 >= headers + 2).then_some(()))
        })
        .await?;
    } else {
        target(n, i, pin, c).await?;
    }
    ensure!(view.counts(pin).await?.0 > 0, "unused weighted view");
    let disk = Store::new(app_dir(n, i)).load()?.context("stored application")?;
    let el = &n.formal_el(&f.l2, i).provider;
    let head = el
        .get_block_by_number(alloy_eips::BlockNumberOrTag::Latest)
        .await?
        .context("execution head")?
        .header;
    ensure!(
        disk.generation == 1 &&
            disk.chain_id == n.chain_id &&
            disk.last_height == head.number &&
            disk.parent.hash == head.hash &&
            head.hash == n.cmt.envelope(head.number).await?.block.header.hash_slow(),
        "inconsistent app and EL at peer {i}"
    );
    Ok([c, disk.last_height, stored(n, i).await?])
}

impl Trial {
    async fn sample(
        &mut self,
        f: &ContractFixture,
        n: &ContractConsensus,
        slot: &returned::Slot,
        readers: [(&View, Pin); 2],
    ) -> Result<()> {
        let [h, final_h, first, receipt, pending, c] = slot.fields;
        let a = self.a;
        let b = 3 - a;
        let tip = n.cmt.latest_height().await?;
        let roster = n.cmt.signing_set(9).await?;
        ensure!(roster == self.members, "different signing set at 9");
        let weight = |i: usize| {
            roster
                .iter()
                .find(|(k, _)| *k == f.keys[i].pubkey())
                .map(|(_, p)| *p)
                .context("missing candidate")
        };
        let unit = weight(a)?;
        ensure!(unit == weight(b)? && unit > 0, "two light readers");
        let [(va, pa), (vb, pb)] = readers;
        let fallback = f.fallback_keys.validator_set();
        let signers = if tip == 10 { &roster } else { &fallback };
        let (la, lb) = tokio::try_join!(
            local(f, n, a, va, pa, tip, signers),
            local(f, n, b, vb, pb, tip, signers)
        )?;
        for i in [0, 3] {
            target(n, i, slot.pin, c).await?;
            let disk = Store::new(app_dir(n, i)).load()?.context("ready application")?;
            ensure!(
                disk.last_height == tip &&
                    stored(n, i).await? == tip &&
                    n.formal_el(&f.l2, i).provider.get_block_number().await? == tip,
                "ready peer {i} moved during observation"
            );
        }
        if tip == 8 {
            rounds(n).await?;
        }
        self.votes.record(f, n, a, tip).await?;
        self.rows.push([
            self.heavy,
            self.replace,
            self.rows.len() as u64,
            h,
            final_h,
            first,
            receipt,
            pending,
            c,
            la[0],
            lb[0],
            tip,
            la[1],
            lb[1],
            la[2],
            lb[2],
            weight(0)? / unit,
            weight(3)? / unit,
            roster.iter().map(|k| k.1).sum::<u64>() / unit,
        ]);
        Ok(())
    }

    async fn follow(&mut self, f: &ContractFixture, n: &mut ContractConsensus) -> Result<Value> {
        let a = self.a;
        let b = 3 - a;
        bootstrap::advance(f, n, 4).await?;
        ready(f, n, 8).await?;
        returned::controlled_mining(f).await?;
        let base = finalized(f).await?;
        let (va, start_a) = attach(f, n, a, base).await?;
        let (vb, start_b) = attach(f, n, b, base).await?;
        let five = advance(f, n, 5, None).await?;
        for peer in [0, 3] {
            target(n, peer, five, 5).await?;
        }
        // At 5/7 let C and D finish before preparing the same batch.
        // At 4/6 both must still be in consensus for height 9.
        if self.heavy == 3 {
            n.wait_for_height(9).await?;
        } else {
            rounds(n).await?;
        }
        let batch = bootstrap::prepare_at(f, n, 6, n.cmt.latest_height().await?).await?;
        let mut path = returned::Branch::new(self.replace == 1);
        path.begin(f).await?;
        for k in 0..4 + 2 * self.replace {
            if k > 0 {
                path.advance(f, &batch).await?;
            }
            let slot = path
                .read_as(f, n, |h| {
                    if h < 6 { f.fallback_keys.validator_set() } else { self.members.clone() }
                })
                .await?;
            let [h, _, first, _, _, c] = slot.fields;
            if c == 6 {
                va.advance(slot.pin).await?;
                vb.advance(slot.pin).await?;
                ready(f, n, 10).await?;
                self.sample(f, n, &slot, [(&va, slot.pin), (&vb, slot.pin)]).await?;
                self.votes.confirm(f, n, a, 9).await?;
            } else {
                if h == 3 && first == 1 + self.replace && self.heavy == 2 {
                    self.votes.wait = Some(blocked(n, slot.pin).await?);
                }
                self.sample(f, n, &slot, [(&va, base), (&vb, base)]).await?;
                if h == 4 + self.replace {
                    vb.advance(slot.pin).await?;
                    bootstrap::depth_except(f, n, 9, Some(a)).await?;
                    self.sample(f, n, &slot, [(&va, base), (&vb, slot.pin)]).await?;
                }
            }
        }
        // Stop B. Check both forms of the commit for 10 and 11 even
        // when C and D can decide without either delayed reader.
        n.stop_node(b).await;
        start_b.verify()?;
        let frozen = fs::read(n.signing_state_path(b))?;
        for h in 7..=8 {
            let pin = advance_as(f, n, h, Some(b), &self.members).await?;
            va.advance(pin).await?;
            bootstrap::depth_except(f, n, h + 4, Some(b)).await?;
            trust_at(n, h + 4, Some(b)).await?;
            target(n, a, pin, h).await?;
            self.votes.record(f, n, a, h + 4).await?;
            self.votes.confirm(f, n, a, h + 3).await?;
        }
        returned::check_span(f, base).await?;
        start_a.verify()?;
        ensure!(fs::read(n.signing_state_path(b))? == frozen, "B signed after stopping");
        self.votes.report(f, n, b).await
    }
}

pub(super) async fn run_candidate<T>(
    heavy: u64,
    test: impl AsyncFnOnce(&ContractFixture, &mut ContractConsensus, Set) -> Result<T>,
) -> Result<T> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let f = ContractFixture::deploy_config(4, 4).await?;
    let result: Result<_> = async {
        set_interval_mining(&f.anvil.provider, 1).await?;
        let (mut g, members) = weight_setup::recover(&f, heavy).await?;
        let report = test(&f, &mut g.current, members).await;
        let current = g.current.stop().await;
        let old = g.old.stop().await;
        let report = report?;
        current?;
        old?;
        Ok(report)
    }
    .await;
    let el = f.l2.stop().await;
    let l1 = f.anvil.stop().await;
    let result = result?;
    el?;
    l1?;
    Ok(result)
}

async fn exercise(heavy: u64, replace: u64, a: usize) -> Result<()> {
    ensure!(replace <= 1 && matches!(a, 1 | 2), "weighted inputs");
    let (rows, evidence) = run_candidate(heavy, async |f, n, members| {
        let mut trial = Trial {
            a,
            heavy,
            replace,
            votes: votes::Ballots::new(Some(members.clone())),
            members,
            rows: Vec::new(),
        };
        let evidence = trial.follow(f, n).await?;
        Ok((trial.rows, evidence))
    })
    .await?;
    println!("ETNA-ROLES {a} {}", 3 - a);
    println!("ETNA-BALLOTS {evidence}");
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

macro_rules! schedule {
    ($name:ident, $heavy:literal, $replace:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "requires a disposable four-validator network"]
        async fn $name() -> Result<()> {
            exercise($heavy, $replace, 1).await
        }
    };
}
schedule!(equal_keep, 2, 0);
schedule!(equal_replace, 2, 1);
schedule!(over_keep, 3, 0);
schedule!(over_replace, 3, 1);

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [heavy, replace]: [u64; 2] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    exercise(heavy, replace, 2).await
}
