//! Carry four real G0 bonds across recovery at H3. G1's first block
//! refreshes the staking snapshot before the next periodic full store.
use crate::{
    bootstrap::{self, Generations},
    support::ContractFixture,
};
use abci::{
    Engine, Store,
    committee::SignerSource,
    key::ConsensusKey,
    staking::{StakingWords, snapshot_slots},
};
use alloy_primitives::U256;
use anyhow::{Context, Result, ensure};
use test_harness::{Registration, Staking, staker};

pub(crate) type Set = Vec<(ConsensusKey, u64)>;

pub(crate) async fn recover(f: &ContractFixture, heavy: u64) -> Result<(Generations, Set)> {
    ensure!(f.keys.len() == 4 && f.params.unsettled_limit == 4, "expected four validators and U=4");
    ensure!(matches!(heavy, 2 | 3), "unexpected stake multiple");
    // The test harness waits for H1 before returning. Its slower G0 commit
    // interval leaves H2 for approvals and H3 for the registrations.
    let old = f.start_consensus().await?;
    let staking = Staking::new(old.execution_providers(&f.l2), f.params.staking).await?;
    let params = staking.params().await?;
    let unit = params.min_stake;
    let power = params.power(unit)?;
    ensure!(
        power > 0 &&
            params.power(unit * U256::from(2))? == 2 * power &&
            params.power(unit * U256::from(3))? == 3 * power,
        "expected proportional voting power"
    );
    let multiples = [2, 1, 1, heavy];
    let registrations: Vec<_> = multiples
        .iter()
        .enumerate()
        .map(|(i, n)| Registration {
            owner: staker(i),
            key: &f.keys[i],
            amount: unit * U256::from(*n),
        })
        .collect();
    let bonds = staking.register_all(&registrations).await?;
    ensure!(
        bonds.len() == 4 && bonds.iter().all(|b| b.block <= 3),
        "registrations outside the retained prefix: {bonds:?}"
    );

    // Derive all expected records from the registered keys and receipt
    // seats. The stakers need not land in the order we submitted them.
    let total = unit * U256::from(multiples.iter().sum::<u64>());
    let mut expected = StakingWords::header_only(U256::from(4), total);
    let mut members = Set::new();
    for ((r, b), n) in registrations.iter().zip(&bonds).zip(multiples) {
        let key = r.key.pubkey();
        let bytes = key.as_bytes();
        let seat = expected.records.get_mut(usize::from(b.seat)).context("invalid seat")?;
        ensure!(*seat == [U256::ZERO; 2], "duplicate registration seat");
        *seat = [
            U256::from_be_slice(&bytes[1..]),
            (U256::from(n * power) << 8usize) | U256::from(bytes[0]),
        ];
        members.push((key, n * power));
    }
    members.sort();
    for end in 1..=3 {
        bootstrap::advance(f, &old, end).await?;
    }
    f.set_min_total_stake(total).await?;
    let generations = bootstrap::recover_at(f, old, 3).await?;
    let current = &generations.current;
    for i in 0..4 {
        let store = Store::new(current.comet_home(i).with_file_name(format!("app-{i}")));
        let state = store.load_at(4)?.context("first G1 state")?;
        let engine = current.formal_el(&f.l2, i).engine()?;
        let values =
            engine.storage_at(f.params.staking, &snapshot_slots(), state.parent.hash).await?;
        let words =
            StakingWords::from_snapshot_values(&values).context("incomplete H4 snapshot")?;
        ensure!(words == expected, "unexpected H4 staking snapshot at peer {i}");
        ensure!(
            state.anchor.inbox.min_total_stake == total &&
                state.signers.after.source == SignerSource::Candidate &&
                state.signers.after.snapshot_height == Some(4) &&
                state.next_validators == members,
            "unexpected H4 decision at peer {i}"
        );
        bootstrap::confirmed(f, current, i, 4).await?;
        bootstrap::confirmed(f, current, i, 5).await?;
        bootstrap::confirmed_as(f, current, i, 6, &members).await?;
        ensure!(current.peers[i].signing_set(7).await? == members, "unexpected H7 set at peer {i}");
    }
    Ok((generations, members))
}
