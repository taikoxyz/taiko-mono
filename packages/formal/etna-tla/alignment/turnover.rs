//! One real exit and equal-stake replacement across the H256 and H384 full stores.

use alloy::{
    consensus::{SignableTransaction, TxEip1559, TxEnvelope},
    rpc::types::TransactionRequest,
    signers::SignerSync,
    sol_types::SolCall,
};
use alloy_eips::eip2718::Encodable2718;
use test_harness::IEtnaStaking;

use super::*;

alloy::sol! {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

async fn token(net: &Devnet) -> Result<Address> {
    let request = TransactionRequest::default()
        .to(net.params().staking)
        .input(IEtnaStaking::tokenCall {}.abi_encode().into());
    Ok(IEtnaStaking::tokenCall::abi_decode_returns(&net.l2_provider(0).call(request).await?)?)
}

pub(super) async fn balance(net: &Devnet, account: Address) -> Result<U256> {
    let request = TransactionRequest::default()
        .to(token(net).await?)
        .input(balanceOfCall { account }.abi_encode().into());
    Ok(balanceOfCall::abi_decode_returns(&net.l2_provider(0).call(request).await?)?)
}

// Each staker has one unit left after bonding. The exiting stake stays locked.
async fn fund_replacement(net: &Devnet, sets: &Committees) -> Result<()> {
    let sender = staker(0);
    let to = staker(3).address();
    let amount = sets.unit;
    let el = net.l2_provider(0);
    let token = token(net).await?;
    for account in [sender.address(), to] {
        assert_eq!(balance(net, account).await?, amount);
    }
    let tx = TxEip1559 {
        chain_id: el.get_chain_id().await?,
        nonce: el.get_transaction_count(sender.address()).await?,
        gas_limit: 500_000,
        max_fee_per_gas: 10_000_000_000,
        max_priority_fee_per_gas: 1_000_000_000,
        to: token.into(),
        input: transferCall { to, amount }.abi_encode().into(),
        ..Default::default()
    };
    let sig = sender.sign_hash_sync(&tx.signature_hash())?;
    let raw = TxEnvelope::Eip1559(tx.into_signed(sig)).encoded_2718();
    let hash = *el.send_raw_transaction(&raw).await?.tx_hash();
    for i in 1..net.keys().len() {
        // An EL may already have imported the transaction from a proposer.
        let _ = net.l2_provider(i).send_raw_transaction(&raw).await;
    }
    let receipt = wait_until("stake transfer", WAIT, POLL, || async {
        check_apps(net)?;
        Ok(el.get_transaction_receipt(hash).await?)
    })
    .await?;
    assert!(receipt.status());
    assert_eq!(balance(net, sender.address()).await?, U256::ZERO);
    assert_eq!(balance(net, to).await?, amount * U256::from(2));
    Ok(())
}

pub(super) async fn release(
    net: &Devnet,
    h: u64,
    hold: Duration,
    nonce: Option<u64>,
) -> Result<()> {
    release_for(net, h, hold, nonce, staker(3).address()).await
}

pub(super) async fn release_for(
    net: &Devnet,
    h: u64,
    hold: Duration,
    nonce: Option<u64>,
    owner: Address,
) -> Result<()> {
    if let Some(n) = nonce {
        // Pools are local. Wait for every possible proposer before lifting back pressure.
        wait_until("staking transaction on all ELs", Duration::from_secs(45), POLL, || async {
            check_apps(net)?;
            for i in 0..net.keys().len() {
                if net.l2_provider(i).get_transaction_count(owner).pending().await? != n {
                    return Ok(None);
                }
            }
            Ok(Some(()))
        })
        .await?;
    }
    let checkpoint = h - 12;
    let mined = land(net, checkpoint).await?;
    assert_eq!(stop_at_limit(net, checkpoint, mined, hold).await?, h);
    for i in 0..net.keys().len() {
        let el = net.l2_provider(i);
        assert_eq!(el.get_block_number().await?, h);
        assert_eq!(net.cmt(i).latest_height().await?, h);
        assert_eq!(net.app_state(i)?.last_height, h);
        if let Some(n) = nonce {
            assert_eq!(el.get_transaction_count(owner).await?, n);
        }
    }
    Ok(())
}

struct Turnover {
    sets: Committees,
    exit: u64,
    fresh: Bond,
    replaced: Set,
}

impl Turnover {
    async fn drive(net: &Devnet, sets: Committees, exit: u64, hold: Duration) -> Result<Self> {
        for h in 252..exit {
            release(net, h, hold, None).await?;
        }
        let owner = staker(3);
        let old = sets.bonds[3];
        let nonce = net.l2_provider(0).get_transaction_count(owner.address()).await?;
        let (block, ()) = tokio::try_join!(
            sets.staking.request_exit(&owner, old.id),
            release(net, exit, hold, Some(nonce + 1)),
        )?;
        assert_eq!(block, exit);
        let key = &net.keys()[1];
        // register waits for its approval receipt before submitting the second call.
        let (fresh, ()) = tokio::try_join!(
            sets.staking.register(&owner, key, sets.unit * U256::from(2)),
            async {
                release(net, exit + 1, hold, Some(nonce + 2)).await?;
                release(net, exit + 2, hold, Some(nonce + 3)).await
            },
        )?;
        assert_eq!((fresh.block, fresh.seat), (exit + 2, old.seat));
        // The four registrations may land in any order. Reuse the seat,
        // never the bond id, even when the original bond had id zero.
        let ids: BTreeSet<_> = sets.bonds.iter().map(|b| b.id).collect();
        assert_eq!(ids, (0..4u64).map(U256::from).collect());
        assert_eq!(fresh.id, U256::from(4));
        assert_eq!(balance(net, owner.address()).await?, U256::ZERO);
        for h in exit + 3..=260 {
            release(net, h, hold, None).await?;
        }
        let mut replaced = sets.candidate.clone();
        let old_key = net.keys()[5].pubkey();
        replaced.iter_mut().find(|(id, _)| *id == old_key).unwrap().0 = key.pubkey();
        replaced.sort();
        Ok(Self { sets, exit, fresh, replaced })
    }

    async fn advance(&self, net: &mut Devnet, hold: Duration, stop: u64) -> Result<()> {
        // A new checkpoint prunes older files. Capture every decision as it commits,
        // then compare it with canonical EL and Comet history at the next stop.
        let store = Store::new(net.app_data_dir(0));
        let mut history = vec![net.app_state(0)?];
        net.lander_resume().await;
        tokio::try_join!(
            async {
                bridge_checkpoints(net, 364).await?;
                release(net, 380, hold, None).await
            },
            async {
                for h in 261..380 {
                    let state =
                        wait_until("intervening commit", Duration::from_secs(30), POLL, || async {
                            Ok(store.load_at(h)?)
                        })
                        .await
                        .with_context(|| format!("state {h}"))?;
                    history.push(state);
                }
                Ok(())
            },
        )?;
        history.push(net.app_state(0)?);
        let el = net.l2_provider(0);
        let cmt = net.cmt(0);
        // The new bond occupies the old seat. The live bitmap stays full
        // even when the H256 snapshot contains a vacancy.
        let occupied = self.sets.bonds.iter().fold(0u128, |mask, b| mask | (1u128 << b.seat));
        for pair in history.windows(2) {
            let (prev, state) = (&pair[0], &pair[1]);
            let h = prev.last_height + 1;
            assert_eq!((state.last_height, state.parent.number, state.generation), (h, h, 0));
            assert_eq!(state.next_validators, prev.next_validators);
            assert_eq!(state.signers.next, Some(prev.signers.after));
            let mut expected = prev.signers.after;
            expected.snapshot_height = expected.snapshot_height.map(|_| h);
            assert_eq!(state.signers.after, expected);
            let block =
                el.get_block_by_number(BlockNumberOrTag::Number(h)).await?.context("EL history")?;
            assert_eq!(block.header.parent_hash, prev.parent.hash);
            assert_eq!(block.header.hash, state.parent.hash);
            // Fallback omits snapshot_height. Check the raw EL state even
            // when a stale snapshot would lead to the same signing set.
            let at = BlockId::hash_canonical(state.parent.hash);
            let (words, full, live) = self.sets.raw_snapshot(net, 0, at).await?;
            assert_eq!((full, live), (256, occupied), "staking metadata at {h}");
            self.stored(net, h, &words);
            assert!(cmt.validator_updates(h).await?.is_empty(), "unexpected update at {h}");
            assert_eq!(cmt.header_app_hash(h).await?, prev.parent.hash);
            assert_eq!(comet_hash(net, 0, h).await?, state.last_comet_hash);
            assert_eq!(cmt.signing_set(h + 1).await?, prev.next_validators);
        }
        for h in 381..=stop {
            release(net, h, hold, None).await?;
        }
        Ok(())
    }

    fn tag(&self, set: &Set) -> u64 {
        if set == &self.sets.candidate {
            1
        } else if set == &self.replaced {
            2
        } else {
            assert_eq!(set, &self.sets.fallback);
            3
        }
    }

    async fn live(
        &self,
        net: &Devnet,
        node: usize,
        at: BlockId,
        h: u64,
        occupied: u128,
    ) -> Result<[u64; 3]> {
        let sets = &self.sets;
        // The harness staking driver normally reads EL 0. After replay, bind
        // the historical bond and key-to-seat reads to the restored EL too.
        let staking = Staking::new(vec![net.l2_provider(node)], net.params().staking).await?;
        let mut bitmap = 0u128;
        let mut total = U256::ZERO;
        let mut live = 0;
        let mut exit = 0;
        for (i, bond) in (2..6).zip(&sets.bonds).chain([(1, &self.fresh)]) {
            let key = net.keys()[i].pubkey();
            let word = staking.key_seat_word(key.address(), at).await?;
            let actual = staking.bond(bond.id, at).await?;
            if h < bond.block {
                assert_eq!(i, 1);
                assert!(actual.owner.is_zero() && !actual.holdsSeat && word.is_zero());
                assert_eq!(actual.seat, 0);
                continue;
            }
            assert_eq!(actual.owner, staker(if i == 1 { 3 } else { i - 2 }).address());
            assert_eq!(actual.ckPrefix, key.as_bytes()[0]);
            assert_eq!(actual.ckX.as_slice(), &key.as_bytes()[1..]);
            assert_eq!(actual.effStake, sets.unit * U256::from(2));
            let end = actual.exitHeight.to::<u64>();
            // Zero is reserved for the trace. Every issued bond without
            // an exit must still carry the contract's NO_EXIT sentinel.
            if i == 5 && h >= self.exit {
                assert_eq!(end, self.exit);
                exit = end;
            } else {
                assert_eq!(end, abci::UINT48_MAX);
            }
            assert_eq!(actual.holdsSeat, end == abci::UINT48_MAX);
            if !actual.holdsSeat {
                assert!(word.is_zero());
                assert_eq!(actual.seat, 0);
                continue;
            }
            assert_eq!(actual.seat, bond.seat);
            assert_eq!(abci::staking::decode_seat(word), Some(bond.seat));
            let mask = 1u128 << bond.seat;
            assert_eq!(bitmap & mask, 0);
            bitmap |= mask;
            total += actual.effStake;
            if i == 5 || i == 1 {
                live = if i == 5 { 1 } else { 2 };
            }
        }
        assert_eq!(bitmap, occupied);
        assert_eq!(exit, if h < self.exit { 0 } else { self.exit });
        let seat = self.fresh.seat;
        let request = TransactionRequest::default()
            .to(net.params().staking)
            .input(IEtnaStaking::bondInSeatCall { _seat: seat }.abi_encode().into());
        let output = net.l2_provider(node).call(request).block(at).await?;
        let holder = IEtnaStaking::bondInSeatCall::abi_decode_returns(&output)?;
        let id = match live {
            1 => sets.bonds[3].id,
            2 => self.fresh.id,
            _ => U256::ZERO,
        };
        assert_eq!((holder.occupied_, holder.bondId_), (live != 0, id));
        if live == 0 || h == self.fresh.block {
            assert_eq!(staking.miss_count(seat, at).await?, 0);
        }
        Ok([exit, live, u64::try_from(total / sets.unit)?])
    }

    fn expected_seat(&self, h: u64) -> u64 {
        // The full store precedes user transactions in the same block.
        let full = h / 128 * 128;
        if full <= self.exit {
            1
        } else if full <= self.fresh.block {
            0
        } else {
            2
        }
    }

    fn stored(&self, net: &Devnet, h: u64, words: &StakingWords) -> u64 {
        let sets = &self.sets;
        let record = |i: usize| sets.seat_record(net.keys()[i].pubkey());
        let seat = usize::from(self.fresh.seat);
        let observed = words.records[seat];
        let stored = if observed == record(5) {
            1
        } else if observed == record(1) {
            2
        } else {
            assert_eq!(observed, [U256::ZERO; 2]);
            0
        };
        assert_eq!(stored, self.expected_seat(h));
        let total = sets.unit * U256::from(if stored == 0 { 6 } else { 8 });
        let mut expected = StakingWords::header_only(U256::from(h), total);
        for (i, b) in (2..5).zip(&sets.bonds) {
            expected.records[usize::from(b.seat)] = record(i);
        }
        expected.records[seat] = observed;
        assert_eq!(words, &expected);
        stored
    }

    async fn sample(&self, net: &Devnet, node: usize, h: u64, stopped: bool) -> Result<[u64; 13]> {
        let store = Store::new(net.app_data_dir(node));
        let state = store.load_at(h)?.context("retained turnover state")?;
        assert_eq!((state.last_height, state.generation, state.start_height()), (h, 0, 0));
        let checkpoint = state.anchor.inbox.last_checkpoint_height;
        assert_eq!(checkpoint, h - 12);
        let minimum = self.sets.unit * U256::from(7);
        let at = BlockId::hash_canonical(state.parent.hash);
        let (words, full, occupied) = self.sets.raw_snapshot(net, node, at).await?;
        assert_eq!(full, h / 128 * 128);
        let [exit, live, live_total] = self.live(net, node, at, h, occupied).await?;
        let stored = self.stored(net, h, &words);

        let signing = net.cmt(node).signing_set(h).await?;
        let next = net.cmt(node).signing_set(h + 1).await?;
        for (decision, set) in [(h - 2, &signing), (h - 1, &next)] {
            let previous = store.load_at(decision)?.context("signing decision")?;
            assert_eq!(&previous.next_validators, set);
            if decision == h - 1 {
                assert_eq!(state.signers.next, Some(previous.signers.after));
            }
        }
        let signer = self.tag(&signing);
        let following = self.tag(&next);
        let queued = self.tag(&state.next_validators);
        let fallback = words.total_stake < minimum;
        assert_eq!(queued, if fallback { 3 } else { stored });
        // The initial decisions predate our first window. Subsequent sets are
        // cross-checked against the measured decisions at H-2 and H-1 above.
        if h <= 253 {
            assert_eq!(signer, 1);
        }
        check_selection(net, &state, minimum, words.total_stake, following == 3, queued == 3)
            .await?;
        let updates = check_peers(net, node, &state, &signing, &next, stopped).await?;
        Ok([
            state.last_height,
            exit,
            live,
            live_total,
            u64::try_from(words.snapshot_height)?,
            full,
            stored,
            u64::try_from(words.total_stake / self.sets.unit)?,
            signer,
            following,
            queued,
            updates.len() as u64,
            checkpoint,
        ])
    }
}

async fn check_turnover(exit: u64, replay: bool) -> Result<()> {
    assert!(matches!(exit, 253 | 254 | 256));
    let spec = DevnetSpec {
        validators: 6,
        fallback_keys: 4,
        timeout_commit_ms: 350,
        ..Default::default()
    };
    let hold = spec.stall_hold();
    let mut net = Devnet::start(spec).await?;
    let sets = Committees::register(&net).await?;
    fund_replacement(&net, &sets).await?;
    bridge_checkpoints(&mut net, 236).await?;
    let run = Turnover::drive(&net, sets, exit, hold).await?;
    let mut rows = Vec::new();
    for full in [256, 384] {
        let first = full - 4;
        let end = full + 4;
        // Freeze H384 with the new decision queued, before it signs H386.
        let stop = if replay && full == 384 { full } else { end };
        if full == 384 {
            run.advance(&mut net, hold, stop).await?;
        }
        let start = rows.len();
        if replay {
            for h in first..=stop {
                rows.push(run.sample(&net, 0, h, h == stop).await?);
            }
            replay_at_limit(&mut net, 1, stop, hold).await?;
        }
        let node = if replay { 1 } else { 0 };
        let restored = rows.len();
        for h in first..=end {
            let row = run.sample(&net, node, h, h == stop || h == end).await?;
            rows.push(row);
            if replay && h == stop {
                assert_eq!(&rows[start..restored], &rows[restored..]);
                // Finish the window before reading the commits after the restart.
                for next in stop + 1..=end {
                    release(&net, next, hold, None).await?;
                }
            }
        }
    }
    assert_eq!(rows.len(), if replay { 32 } else { 18 });
    // Read canonical commits from a peer that stayed online. Key 1 is also
    // a fallback signer. Count its votes only in the replacement committee.
    let signing = |tag: u64, start: u64, end: u64| {
        rows.iter()
            .filter(|r| r[8] == tag && (start..=end).contains(&r[0]))
            .map(|r| r[0])
            .collect::<BTreeSet<_>>()
    };
    confirm_precommit(&net, 5, signing(1, exit + 1, 260)).await?;
    if exit == 253 {
        confirm_precommit(&net, 1, signing(2, 258, 260)).await?;
    }
    confirm_precommit(&net, 1, signing(2, 386, 388)).await?;
    net.stop().await?;
    println!("ETNA {}", serde_json::to_string(&rows)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn driven() -> Result<()> {
    check_turnover(env::var("ETNA_EXIT_HEIGHT")?.parse()?, false).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn early() -> Result<()> {
    check_turnover(253, true).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn at_store() -> Result<()> {
    check_turnover(254, true).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn late() -> Result<()> {
    check_turnover(256, true).await
}
