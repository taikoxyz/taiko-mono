//! Release A to the original landing height on the surviving L1 branch.
use super::*;
use crate::support::contracts::MAX_ANCHOR_AGE;
use abci::{
    GenerationRecord, L1Source, RpcL1Source,
    l1::{header_at, layout::inbox, verify_account_witness},
};

// The batch and the recovery receipt give independent expected values
// for the endpoint that can move and the generation that must not.
struct Records {
    landing: inbox::LandingRecord,
    generation: GenerationRecord,
}

impl Records {
    fn check(&self, c: u64, words: [U256; 3], fixed: [U256; 5]) -> Result<()> {
        ensure!(inbox::decode_generation_record(fixed) == Some(self.generation), "G1 record");
        match c {
            5 => ensure!(words == [U256::ZERO; 3], "unexpected landing at 6"),
            6 => ensure!(inbox::LandingRecord::decode(words) == Some(self.landing), "landing at 6"),
            _ => anyhow::bail!("unexpected checkpoint {c}"),
        }
        Ok(())
    }

    async fn at(&self, f: &ContractFixture, pin: Pin, c: u64) -> Result<()> {
        let l1 = RpcL1Source::new(f.anvil.provider.clone());
        let header = header_at(&l1, pin.0).await?;
        ensure!(header.hash() == pin.1, "wrong block at offset {}", pin.0);
        let landing = inbox::landing_record_slots(6);
        let fixed = inbox::generation_slots(1);
        let slots = [landing.as_slice(), fixed.as_slice()].concat();
        let proof = l1.account_witness(f.inbox, &slots, pin.0).await?;
        let storage = verify_account_witness(header.state_root(), &proof, &slots)?;
        self.check(
            c,
            landing.map(|s| storage.get(s).expect("verified landing slots")),
            fixed.map(|s| storage.get(s).expect("verified generation slots")),
        )
    }
}

#[test]
fn records_by_pin() -> Result<()> {
    let expected = Records {
        landing: inbox::LandingRecord {
            parent_height: 5,
            generation: 1,
            el_hash: B256::repeat_byte(3),
            comet_hash: B256::repeat_byte(4),
        },
        generation: GenerationRecord {
            start_height: 1,
            l1_number: 11,
            l1_timestamp: 55,
            fallback_keys_hash: B256::repeat_byte(7),
            max_anchor_age: MAX_ANCHOR_AGE,
        },
    };
    let at_six = [
        U256::from((1u64 << 48) + 5),
        expected.landing.el_hash.into(),
        expected.landing.comet_hash.into(),
    ];
    let empty = [U256::ZERO; 3];
    let generation = [
        U256::from(1),
        U256::from(11),
        U256::from(55),
        expected.generation.fallback_keys_hash.into(),
        U256::from(MAX_ANCHOR_AGE),
    ];
    expected.check(5, empty, generation)?;
    expected.check(6, at_six, generation)?;
    assert!(expected.check(5, at_six, generation).is_err());
    assert!(expected.check(6, empty, generation).is_err());
    for i in 0..3 {
        let mut changed = at_six;
        changed[i] ^= U256::from(1);
        assert!(expected.check(6, changed, generation).is_err());
    }
    for i in 0..5 {
        let mut changed = generation;
        changed[i] ^= U256::from(1);
        assert!(expected.check(6, at_six, changed).is_err());
    }
    Ok(())
}

pub(super) async fn six(
    trial: &mut Run,
    f: &ContractFixture,
    g: &Generations,
    base: Pin,
    second: Option<&View>,
) -> Result<(Pin, Pin)> {
    let nodes = &g.current;
    let batch = if second.is_some() {
        // Both laggers still see 4. Block 6 already has a successor
        // although the group cannot decide block 9 yet.
        bootstrap::depth_except(f, nodes, 8, None).await?;
        bootstrap::prepare_at(f, nodes, 6, 8).await?
    } else {
        bootstrap::prepare(f, nodes, 6, Some(trial.a)).await?
    };
    let recovery =
        f.anvil.provider.get_block_by_number(g.start_l1.into()).await?.context("G1 start")?;
    let records = Records {
        landing: inbox::LandingRecord {
            parent_height: 5,
            generation: 1,
            el_hash: batch.input.lastBlockHash,
            comet_hash: batch.input.lastCometHash,
        },
        generation: GenerationRecord {
            start_height: 1,
            l1_number: g.start_l1,
            l1_timestamp: recovery.header.timestamp,
            fallback_keys_hash: f.fallback_keys.hash(),
            max_anchor_age: MAX_ANCHOR_AGE,
        },
    };
    let replace = trial.staged == 1;
    let mut branch = returned::Branch::new(replace);
    branch.begin(f).await?;
    let mut rows = Vec::new();
    let mut first = None;
    let mut last = None;
    // The retry adds two observations: the empty sibling and the
    // extra block needed to finalize the resubmission.
    for step in 0..if replace { 6 } else { 4 } {
        if step > 0 {
            branch.advance(f, &batch).await?;
        }
        let slot = branch.read(f, nodes).await?;
        let [latest, finalized, sibling, _, pending, c] = slot.fields;
        records.at(f, slot.head, pending).await?;
        records.at(f, slot.pin, c).await?;
        let measured = if second.is_some() && c == 5 {
            for peer in [0, 3] {
                target(nodes, peer, slot.pin, 5).await?;
            }
            if latest == 3 && sibling == 1 + trial.staged {
                // Bracket the signed split on the surviving branch.
                trial.ballots.wait = Some(blocked(nodes, slot.pin).await?);
            }
            bootstrap::depth_except(f, nodes, 8, None).await?;
            trial.measure(f, g, base, Stage::EarlierB(base)).await?
        } else {
            if let Some(view) = second {
                view.advance(slot.pin).await?;
            }
            for i in [0, 3 - trial.a, 3] {
                target(nodes, i, slot.pin, c).await?;
            }
            bootstrap::depth_except(f, nodes, c + 4, Some(trial.a)).await?;
            trial.measure(f, g, base, Stage::Live).await?
        };
        let mut row = slot.fields.to_vec();
        // Include the source step and inputs so the reader checks where
        // these samples occurred relative to the ordinary peer observations.
        row.extend_from_slice(&measured);
        rows.push(row);
        if let Some(view) = second &&
            latest == 4 + trial.staged
        {
            ensure!(c == 5 && trial.ballots.wait.is_some(), "expected split before release");
            view.advance(slot.pin).await?;
            trial.nine(f, g, base, slot.pin).await?;
        }
        if finalized == 3 {
            ensure!(first.replace(slot.pin).is_none(), "repeated first landing slot");
        }
        if c == 6 {
            ensure!(last.replace(slot.pin).is_none(), "repeated final landing");
        }
    }
    let first = first.context("first slot not finalized")?;
    let last = last.context("checkpoint 6 not finalized")?;
    ensure!(
        first.0 + trial.staged == last.0 &&
            checkpoint(f, nodes, first).await? == 6 - trial.staged &&
            finalized(f).await? == last,
        "wrong finalized pin for A"
    );
    println!("ETNA-SLOTS {}", serde_json::to_string(&rows)?);
    Ok((first, last))
}

macro_rules! schedule {
    ($name:ident, $count:literal, $replace:literal, $interrupt:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "requires a disposable four-validator network"]
        async fn $name() -> Result<()> {
            run($count, $replace, $interrupt, $count, Landing::AtFirstSlot).await
        }
    };
}

schedule!(keep, 1, 0, 0);
schedule!(restart_keep, 1, 0, 1);
schedule!(replace, 1, 1, 0);
schedule!(restart_replace, 1, 1, 1);
schedule!(split_keep, 2, 0, 0);
schedule!(split_restart_keep, 2, 0, 1);
schedule!(split_replace, 2, 1, 0);
schedule!(split_restart_replace, 2, 1, 1);

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires ETNA_JOINT_INPUTS and a disposable four-validator network"]
async fn driven() -> Result<()> {
    let [count, replace, restart]: [u64; 3] =
        serde_json::from_str(&std::env::var("ETNA_JOINT_INPUTS")?)?;
    let actor = if count == 1 { 2 } else { 1 };
    run(count, replace, restart, actor, Landing::AtFirstSlot).await
}
