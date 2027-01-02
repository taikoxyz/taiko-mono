//! Compare the lander and the node at each cut of a single geth history.
use super::*;
use crate::support::contracts::MAX_ANCHOR_AGE;
use abci::{
    AnchorWitness,
    l1::{
        L1Source, OwnFinality, RpcL1Source, header_at, layout::inbox, own_finality,
        verify_account_witness, verify_anchor_witness,
    },
};

type Schedule = [u64; 6];

// No governance writes occur here. Generation zero and its original
// fallback keys belong to the shared prefix, even if a landing moves.
fn check_start(
    first: &mut Option<[U256; 5]>,
    words: [U256; 5],
    height: u64,
    keys: B256,
) -> Result<()> {
    let start = inbox::decode_generation_record(words).context("invalid generation words")?;
    ensure!(
        start.start_height == 0 &&
            (1..=height).contains(&start.l1_number) &&
            start.fallback_keys_hash == keys &&
            start.max_anchor_age == MAX_ANCHOR_AGE,
        "wrong generation zero"
    );
    ensure!(*first.get_or_insert(words) == words, "generation zero changed");
    Ok(())
}

#[test]
fn checks_generation_zero() -> Result<()> {
    let keys = B256::repeat_byte(1);
    let mut words =
        [U256::ZERO, U256::from(5), U256::from(60), keys.into(), U256::from(MAX_ANCHOR_AGE)];
    let mut first = None;
    check_start(&mut first, words, 5, keys)?;
    check_start(&mut first, words, 6, keys)?;
    assert!(check_start(&mut None, words, 4, keys).is_err());
    assert!(check_start(&mut None, words, 5, B256::ZERO).is_err());
    words[2] += U256::from(1);
    assert!(check_start(&mut first, words, 6, keys).is_err());
    words[1] = U256::ZERO;
    assert!(check_start(&mut None, words, 6, keys).is_err());
    Ok(())
}

async fn check_final(
    l1: &RpcL1Source,
    address: Address,
    pin: &Pin,
    first: &mut Option<[U256; 5]>,
) -> Result<(u64, u64, u64)> {
    let n = l1.finalized_number().await?;
    let w = AnchorWitness {
        l1_header: header_at(l1, n).await?,
        inbox: l1.account_witness(address, &inbox::anchor_slots(), n).await?,
    };
    let anchor = verify_anchor_witness(&w, address)?;
    ensure!(
        n == pin.height &&
            anchor.hash == pin.hash &&
            anchor.inbox.last_checkpoint_height == pin.tip &&
            anchor.inbox.last_checkpoint_hash == pin.el &&
            anchor.inbox.recovery_generation == 0,
        "wrong finalized anchor"
    );
    let slots = inbox::landing_record_slots(anchor.inbox.last_checkpoint_height);
    let generation = inbox::generation_slots(0);
    let extra = [slots.as_slice(), generation.as_slice()].concat();
    let proof = l1.account_witness(address, &extra, n).await?;
    let storage = verify_account_witness(anchor.state_root, &proof, &extra)?;
    check_start(
        first,
        generation.map(|slot| storage.get(slot).expect("verified slots")),
        n,
        anchor.inbox.fallback_keys_hash,
    )?;
    let record =
        inbox::LandingRecord::decode(slots.map(|slot| storage.get(slot).expect("verified slots")))
            .context("bad landing record")?;
    ensure!(
        record.el_hash == pin.el &&
            record.comet_hash == pin.comet &&
            record.generation == 0 &&
            record.valid_at(pin.tip, 0),
        "wrong finalized landing"
    );
    Ok((n, anchor.inbox.last_checkpoint_height, record.parent_height))
}

async fn verdict(l1: &RpcL1Source, number: u64, hash: B256, final_pin: &Pin) -> Result<u64> {
    Ok(match own_finality(l1, number, hash).await? {
        OwnFinality::NotFinal { finalized } => {
            ensure!(finalized == final_pin.height && finalized < number, "bad deferral");
            1
        }
        OwnFinality::Canonical => {
            ensure!(
                number <= final_pin.height && header_at(l1, number).await?.hash() == hash,
                "wrong canonical"
            );
            2
        }
        OwnFinality::OffChain { own } => {
            ensure!(
                number <= final_pin.height &&
                    own != hash &&
                    header_at(l1, number).await?.hash() == own,
                "wrong competing hash"
            );
            3
        }
    })
}

#[tokio::test]
#[ignore = "requires captured inputs and pinned geth"]
async fn native() -> Result<()> {
    let mut cases = Vec::new();
    for p in [0, 2] {
        for a in [1, 3] {
            for (land, b, late) in [(0, 1, 0), (1, 1, 0), (0, 3, 0), (1, 3, 0), (1, 3, 1)] {
                if (p / 2 + a / 2 + land + b / 2 + late) % 2 == 1 {
                    cases.push([p, 2, a, land, b, late]);
                }
            }
        }
    }
    replay_views(cases).await
}

#[tokio::test]
#[ignore = "requires ETNA_FINAL_REORG_INPUTS and pinned geth"]
async fn driven() -> Result<()> {
    replay_views(serde_json::from_str(&std::env::var("ETNA_FINAL_REORG_INPUTS")?)?).await
}

async fn replay_views(cases: Vec<Schedule>) -> Result<()> {
    println!("\nETNA-WORKSPACE {}", env!("CARGO_MANIFEST_DIR"));
    let bridge = Arc::new(Mutex::new(Geth::start()?));
    for case in cases {
        let fork = bridge.lock().unwrap().open(case)?;
        let params = parameters(&fork)?;
        let rpc = provider(&bridge);
        let abc = RpcL1Source::new(rpc.clone());
        let source = RpcLandingSource::new(rpc, params.clone());
        let first = fork.parent.height + 1;
        let old = abc.canonical_hash(first).await?;
        ensure!(
            old != fork.b_first.hash &&
                header_at(&abc, first).await?.hash() == old &&
                abc.canonical_hash(fork.a.height).await? == fork.a.hash,
            "wrong initial A branch"
        );
        let mut steps = vec![(None, &fork.parent), (Some("select"), &fork.parent)];
        if case[4] == 3 {
            steps.push((Some("finalizeFirst"), &fork.b_first));
        }
        steps.push((Some("finalize"), &fork.b));
        let mut rows = Vec::new();
        let mut start = None;
        for (k, (action, fin)) in steps.into_iter().enumerate() {
            {
                let mut link = bridge.lock().unwrap();
                if let Some(cmd) = action {
                    ensure!(link.exchange(&json!(cmd))? == true, "failed to {cmd}");
                }
                link.calls.clear();
            }
            let latest = source.snapshot().await;
            let [_, _, head, _, ok, tip] =
                inspect(&fork, &params, &bridge.lock().unwrap().calls, latest)?;
            ensure!(ok == 1, "failed latest snapshot");
            let (height, checkpoint, parent) =
                check_final(&abc, fork.inbox, fin, &mut start).await?;
            let mut row = [0; 15];
            row[..6].copy_from_slice(&case);
            row[6..].copy_from_slice(&[
                (k + 1) as u64,
                head,
                tip,
                height - fork.parent.height,
                checkpoint,
                parent,
                verdict(&abc, first, old, fin).await?,
                verdict(&abc, fork.a.height, fork.a.hash, fin).await?,
                verdict(&abc, fork.b.height, fork.b.hash, fin).await?,
            ]);
            rows.push(row);
        }
        println!("ETNA {}", serde_json::to_string(&rows)?);
    }
    bridge.lock().unwrap().finish()?;
    Ok(())
}
