//! The first anchor that reads a threshold change chooses the second successor's signers.
#[path = "formal_threshold_l1.rs"]
mod l1;

use super::*;
use crate::weight_setup::Set;
use abci::committee::SignerSource;

// B stops after 10. Bound a window in which A still trusts 6, C and D trust 7,
// and all three are trying to decide 11 under the new equal-power set.
async fn window(n: &ContractConsensus, a: usize) -> Result<[[u64; 3]; 2]> {
    let read = async || -> Result<[u64; 3]> {
        n.check_apps()?;
        let mut out = [0; 3];
        for (slot, i) in [a, 0, 3].into_iter().enumerate() {
            let info = n.peers[i].call("consensus_state", &[]).await?;
            let hrs = info["round_state"]["height/round/step"].as_str().context("H/R/S")?;
            let mut parts = hrs.split('/');
            ensure!(parts.next() == Some("11"), "expected consensus at 11 on {i}, got {hrs}");
            out[slot] = parts.next().context("round")?.parse()?;
        }
        Ok(out)
    };
    let first = read().await?;
    let lo = first.into_iter().max().context("first round")?;
    wait_until("A delayed at 11", LIMIT, POLL, || async {
        let last = read().await?;
        Ok(last.iter().all(|r| *r > lo + 4).then_some([first, last]))
    })
    .await
}

struct Trial {
    a: usize,
    replace: u64,
    members: Set,
    votes: votes::Ballots,
    update: l1::Update,
    rows: Vec<[u64; 19]>,
}

impl Trial {
    // Read the voting power for H and H+1 from Comet, and H+2 from the
    // current app. Compare each set with the store that selected it.
    async fn sample(
        &mut self,
        f: &ContractFixture,
        n: &ContractConsensus,
        view: &View,
        pin: Pin,
        online: bool,
    ) -> Result<()> {
        let [head, settled, first, pending, final_value] = self.update.sample(f).await?;
        let latest = finalized(f).await?;
        let inbox = IEtnaInbox::new(f.inbox, &f.anvil.provider);
        let last = inbox.lastCheckpoint().block(BlockId::hash_canonical(latest.1)).call().await?;
        let c = last.height.to::<u64>();
        let fallback = f.fallback_keys.validator_set();
        // Pins 4 and 5 precede candidate activation at 6. From 6 through 8
        // the checkpoint was signed before the L1 threshold could take effect.
        let signers = if c < 6 { &fallback } else { &self.members };
        ensure!(checkpoint_as(f, n, latest, signers).await? == c, "finalized landing");
        let tip = n.cmt.latest_height().await?;
        let [at, app, store] = weight::local(f, n, self.a, view, pin, tip, signers).await?;
        let source = |set: &Set| -> Result<u64> {
            if *set == self.members {
                return Ok(0);
            }
            ensure!(*set == fallback, "unrecognized signing powers");
            Ok(1)
        };
        let disk = Store::new(app_dir(n, 0));
        let state = disk.load()?.context("app at C")?;
        let signing = n.cmt.signing_set(tip).await?;
        let active = n.cmt.signing_set(tip + 1).await?;
        for (h, actual) in [(tip - 2, &signing), (tip - 1, &active)] {
            ensure!(
                &disk.load_at(h)?.context("earlier selection")?.next_validators == actual,
                "signers selected at {h}"
            );
        }
        let [anchor, reason] = self.update.selection(&state)?;
        let queued = source(&state.next_validators)?;
        ensure!(
            state.last_height == tip &&
                state.generation == 1 &&
                state.signers.next ==
                    Some(disk.load_at(tip - 1)?.context("prior status")?.signers.after) &&
                state.anchor.inbox.last_checkpoint_height + 4 == tip &&
                (state.signers.after.source == SignerSource::Fallback) == (queued == 1),
            "inconsistent selection at {tip}"
        );
        for i in [0, 3] {
            target(n, i, latest, c).await?;
            ensure!(
                stored(n, i).await? == tip &&
                    Store::new(app_dir(n, i)).load()? == Some(state.clone()),
                "ready peer {i} disagrees at {tip}"
            );
        }
        self.votes.record(f, n, self.a, tip).await?;
        self.rows.push([
            self.update.mode,
            self.replace,
            self.rows.len() as u64,
            head,
            settled,
            first,
            pending,
            final_value,
            c,
            at,
            online as u64,
            tip,
            app,
            store,
            anchor,
            source(&signing)?,
            source(&active)?,
            queued,
            reason,
        ]);
        Ok(())
    }

    async fn follow(
        &mut self,
        f: &ContractFixture,
        n: &mut ContractConsensus,
        base: Pin,
    ) -> Result<Value> {
        let a = self.a;
        let b = 3 - a;
        let (view, start) = attach(f, n, a, base).await?;
        self.sample(f, n, &view, base, true).await?;
        self.update.change(f).await?;
        self.sample(f, n, &view, base, true).await?;
        if self.replace == 1 {
            self.update.replace(f).await?;
            self.sample(f, n, &view, base, true).await?;
        }
        let five = advance(f, n, 5, None).await?;
        view.advance(five).await?;
        ready(f, n, 9).await?;
        self.sample(f, n, &view, five, true).await?;
        let six = advance_as(f, n, 6, None, &self.members).await?;
        view.advance(six).await?;
        ready(f, n, 10).await?;
        self.sample(f, n, &view, six, true).await?;
        self.votes.confirm(f, n, a, 9).await?;

        // The actual set for 11 determines how to observe the wait.
        // The Python checker and TLC independently predict it from the input.
        let fallback = n.cmt.signing_set(11).await? == f.fallback_keys.validator_set();
        self.votes.fallback_from = fallback.then_some(11);
        n.stop_node(b).await;
        let frozen = fs::read(n.signing_state_path(b))?;
        let seven = advance_as(f, n, 7, Some(b), &self.members).await?;
        for i in [0, 3] {
            target(n, i, seven, 7).await?;
        }
        let split = if fallback {
            Some(window(n, a).await?)
        } else {
            n.wait_for_height(11).await?;
            None
        };
        self.sample(f, n, &view, six, false).await?;
        view.advance(seven).await?;
        bootstrap::depth_except(f, n, 11, Some(b)).await?;
        trust_at(n, 11, Some(b)).await?;
        self.sample(f, n, &view, seven, false).await?;
        self.votes.confirm(f, n, a, 10).await?;

        let eight = advance_as(f, n, 8, Some(b), &self.members).await?;
        view.advance(eight).await?;
        bootstrap::depth_except(f, n, 12, Some(b)).await?;
        trust_at(n, 12, Some(b)).await?;
        self.sample(f, n, &view, eight, false).await?;
        self.votes.confirm(f, n, a, 11).await?;
        ensure!(fs::read(n.signing_state_path(b))? == frozen, "B signed after stopping");
        returned::check_span(f, base).await?;
        start.verify()?;
        let mut report = self.votes.report(f, n, b).await?;
        report["wait"] = json!(split);
        Ok(report)
    }
}

async fn exercise(mode: u64, replace: u64, a: usize) -> Result<()> {
    ensure!((1..=3).contains(&mode) && replace <= 1 && matches!(a, 1 | 2), "owner change inputs");
    let (rows, evidence) = weight::run_candidate(3, async |f, n, members| {
        bootstrap::advance(f, n, 4).await?;
        ready(f, n, 8).await?;
        returned::controlled_mining(f).await?;
        let base = finalized(f).await?;
        let mut trial = Trial {
            a,
            replace,
            votes: votes::Ballots::new(Some(members.clone())),
            members,
            update: l1::Update::begin(f, base, mode).await?,
            rows: Vec::new(),
        };
        let evidence = trial.follow(f, n, base).await?;
        Ok((trial.rows, evidence))
    })
    .await?;
    println!("ETNA-ROLES {a} {}", 3 - a);
    println!("ETNA-BALLOTS {evidence}");
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

macro_rules! schedule {
    ($name:ident, $mode:literal, $replace:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "requires a disposable four-validator network"]
        async fn $name() -> Result<()> {
            exercise($mode, $replace, 1).await
        }
    };
}
schedule!(lower_keep, 1, 0);
schedule!(lower_replace, 1, 1);
schedule!(raise_keep, 2, 0);
schedule!(raise_replace, 2, 1);
schedule!(force_keep, 3, 0);
schedule!(force_replace, 3, 1);

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [mode, replace]: [u64; 2] = serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    exercise(mode, replace, 2).await
}
