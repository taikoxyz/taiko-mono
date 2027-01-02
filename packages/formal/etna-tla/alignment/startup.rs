//! New network at S = 0, from the first finalized Inbox to the first commit.
use super::*;
use crate::{
    GenesisDoc,
    app::{
        start::{Blocked, GENESIS_FILE, StartError, TRUST_ROOT_FILE},
        tests::start::finalize_without_inbox,
    },
    fallback::getFallbackKeysCall,
    test_utils::{fallback_list, test_options},
};
use alloy_sol_types::SolCall;
use tokio::time::{Duration, timeout};

// Only slot 255 changes at 65. Slot 258 still identifies the list at 64.
fn finalize_next(fx: &Fixture, l1: &MockL1, replace: bool) {
    if l1.state().finalized == 65 {
        return;
    }
    let mut inbox = fx.inbox.clone();
    let keys = fallback_list(&[5, 6, 7]);
    if replace {
        inbox.fallback_keys_hash = keys.hash();
    }
    let h = fx.advance_l1(l1, 65, &inbox);
    if replace {
        l1.state().call_answers_at.insert(h.hash(), keys.abi_encode().into());
    }
}

// Each attempt creates a fresh app. A single try_start classifies a wait
// without having to infer the reason from a timeout of the retry loop.
async fn open(
    fx: &Fixture,
    store: &Store,
    node: &mut Option<Node>,
    action: u64,
    replace: bool,
) -> (u64, u64, bool) {
    let l1 = fx.l1();
    assert_eq!(node.is_some(), action == 6);
    if action <= 2 {
        let app =
            Node::new(l1, fx.engine(), fx.params.clone(), store.clone(), test_options()).unwrap();
        if action == 1 {
            finalize_without_inbox(fx, &app, 62);
        } else {
            let mut empty = fx.inbox_at_checkpoint(0, B256::ZERO);
            empty.genesis = None;
            fx.advance_l1(app.l1(), 63, &empty);
        }
        assert!(app.l1().state().headers.contains_key(&64));
        let blocked = app.try_start().await.unwrap_err();
        assert!(
            matches!(blocked, Blocked::Wait(ref reason) if reason.contains("start is not written")),
            "{blocked:?}"
        );
        let finalized = app.l1().state().finalized;
        return (finalized, 1, false);
    }
    if action >= 5 {
        finalize_next(fx, &l1, replace);
    }
    let finalized = l1.state().finalized;
    let engine = match action {
        3 => {
            let mut chain = fx.el_chain.clone();
            chain[0].gas_limit += 1;
            MockEngine::with_chain(chain)
        }
        4 | 5 => fx.engine(),
        6 => {
            let engine = node.take().unwrap().engine().reopen();
            engine.state().delay_script.push_back(Duration::from_millis(50));
            assert!(store.start_dir().join(GENESIS_FILE).is_file());
            engine
        }
        _ => unreachable!(),
    };
    let mut opening =
        std::pin::pin!(Node::open(l1, engine, fx.params.clone(), store.clone(), test_options()));
    let mut withdrawn = false;
    if action == 6 {
        // Observe the directory during the first EL call in virtual time.
        // Continue the same open so only the app can republish the file.
        assert!(timeout(Duration::from_millis(1), opening.as_mut()).await.is_err());
        assert!(
            store.load().unwrap().is_some() && store.load_original_genesis().unwrap().is_some()
        );
        withdrawn = !store.start_dir().try_exists().unwrap();
        assert!(withdrawn);
    }
    let outcome = match timeout(Duration::from_secs(5), opening).await.unwrap() {
        Err(StartError::Refused(reason)) => {
            assert!(reason.contains("not generation 0's start"), "{reason}");
            2
        }
        Err(error) => panic!("unexpected start error: {error}"),
        Ok(mut app) => {
            app.align_startup().await.unwrap();
            *node = Some(app);
            3
        }
    };
    (finalized, outcome, withdrawn)
}

pub(super) fn published_genesis(fx: &Fixture, store: &Store) -> u64 {
    let start = store.start_dir();
    let bytes = std::fs::read(start.join(GENESIS_FILE)).unwrap();
    let doc: GenesisDoc = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(doc, fx.doc);
    assert_eq!(
        doc.genesis_time.parse::<tendermint::Time>().unwrap(),
        tendermint::Time::from_unix_timestamp(Fixture::l1_timestamp(64) as i64, 0).unwrap()
    );
    assert_eq!(doc.app_hash, alloy_primitives::hex::encode_upper(fx.genesis_hash()));
    assert_eq!(doc.chain_id, crate::rules::chain_id_for(&fx.params, 0).unwrap());
    assert_eq!(doc.validators.len(), fx.fallback_keys.keys().len());
    for (validator, key) in doc.validators.iter().zip(fx.fallback_keys.keys()) {
        assert_eq!(validator.power, "1");
        assert_eq!(validator.pub_key.0, *key);
    }
    assert_eq!(bytes, format!("{}\n", fx.doc.to_json_pretty()).as_bytes());
    assert_eq!(store.load_original_genesis().unwrap().as_ref(), Some(&doc));
    doc.initial_height.parse().unwrap()
}

// Observe the exact header used to recover the generation's fixed list.
fn key_lookup(app: &Node) -> u64 {
    let mut lookup = 0;
    for read in app.l1().calls() {
        if let L1Call::CallAt { address, input, hash } = read &&
            address == app.params.inbox &&
            input.as_ref() == (getFallbackKeysCall {}).abi_encode()
        {
            assert_eq!(lookup, 0);
            lookup = app
                .l1()
                .state()
                .headers
                .iter()
                .find(|(_, h)| h.hash() == hash)
                .map(|(n, _)| *n)
                .unwrap();
        }
    }
    lookup
}

fn signers(fx: &Fixture, disk: &crate::store::AppState) -> (u64, u64) {
    let other = fallback_list(&[5, 6, 7]);
    let tag_list = |value: Option<B256>| {
        if value == Some(fx.fallback_keys.hash()) {
            1
        } else {
            assert_eq!(value, Some(other.hash()));
            2
        }
    };
    let following = tag_list(disk.signers.next.unwrap().fallback_keys_hash);
    let after = tag_list(disk.signers.after.fallback_keys_hash);
    assert_eq!(
        disk.next_validators,
        if after == 1 { fx.fallback_keys.validator_set() } else { other.validator_set() }
    );
    (following, after)
}

async fn run(case: &[u64]) -> Vec<[u64; 18]> {
    let (&mode, actions) = case.split_first().unwrap();
    let replace = matches!(mode, 8 | 9);
    let fx = Fixture::genesis(3);
    let dir = tempfile::tempdir().unwrap();
    let store = Store::new(dir.path().to_owned());
    let mut node: Option<Node> = None;
    let mut rows = Vec::new();
    for &action in actions {
        let mut init_hash = 0;
        let mut updates = 0;
        let mut bft = 0;
        let (finalized, outcome, withdrawn) = match action {
            1..=6 => open(&fx, &store, &mut node, action, replace).await,
            7 | 8 => {
                let app = node.as_mut().unwrap();
                let mut req = fx.request.clone();
                if action == 7 {
                    req.initial_height = 2u32.into();
                }
                let outcome = match app.handle(Request::InitChain(req)).await {
                    Ok(Response::InitChain(reply)) => {
                        assert_eq!(reply.app_hash.as_bytes(), fx.genesis_hash().as_slice());
                        assert!(reply.validators.is_empty() && reply.consensus_params.is_none());
                        init_hash = 1;
                        4
                    }
                    Err(AbciError::GenesisMismatch) => 5,
                    Err(AbciError::AlreadyInitialized) => 7,
                    other => panic!("unexpected InitChain result: {other:?}"),
                };
                (app.l1().state().finalized, outcome, false)
            }
            9 => {
                let app = node.as_mut().unwrap();
                finalize_next(&fx, app.l1(), replace);
                let proposal = first_request(app).await;
                bft = u64::try_from(proposal.time.unix_timestamp()).unwrap();
                assert_eq!(bft, fx.l1_header.timestamp());
                let reply = decide(app, &proposal).await;
                assert_eq!(reply.app_hash.as_bytes(), app.state().unwrap().parent.hash.as_slice());
                let actual = crate::app::tests::finalize::updates_of(&reply);
                let mut expected = vec![];
                if replace {
                    expected.extend(fx.fallback_keys.keys().iter().map(|&key| (key, 0)));
                    expected.extend(fallback_list(&[5, 6, 7]).keys().iter().map(|&key| (key, 1)));
                    expected.sort();
                }
                assert_eq!(actual, expected);
                updates = actual.len() as u64;
                (app.l1().state().finalized, 6, false)
            }
            _ => panic!("unknown startup action {action}"),
        };

        let state = store.load().unwrap();
        let start = store.start_dir();
        let published = start.join(GENESIS_FILE).try_exists().unwrap();
        assert!(!start.join(TRUST_ROOT_FILE).try_exists().unwrap());
        assert!(store.fatal_evidence().unwrap().is_none());
        let mut lookup = 0;
        let mut following = 0;
        let mut after = 0;
        let (initial, head, anchor, info_height, info_hash) = if let Some(app) = node.as_mut() {
            let disk = state.as_ref().unwrap();
            assert_eq!(app.state(), Some(disk));
            assert!(app.pending.is_none());
            assert_eq!(store.load_at(0).unwrap(), Some(fx.expected_state()));
            assert_eq!(disk.parent.hash, app.engine().state().chain[&disk.last_height].hash_slow());
            let initial = published_genesis(&fx, &store);
            if action <= 6 {
                lookup = key_lookup(app);
            }
            (following, after) = signers(&fx, disk);
            let reply = info(app).await.unwrap();
            let hash = reply.last_block_app_hash.as_bytes();
            let tag = if hash.is_empty() {
                0
            } else if hash == fx.genesis_hash().as_slice() {
                1
            } else {
                assert_eq!(hash, disk.parent.hash.as_slice());
                2
            };
            (initial, disk.last_height, disk.anchor.number, reply.last_block_height.value(), tag)
        } else {
            assert!(state.is_none() && !start.try_exists().unwrap());
            assert!(store.load_original_genesis().unwrap().is_none());
            (0, 0, 0, 0, 0)
        };
        rows.push([
            mode,
            action,
            finalized,
            outcome,
            state.is_some().into(),
            published.into(),
            initial,
            head,
            anchor,
            info_height,
            info_hash,
            init_hash,
            withdrawn.into(),
            lookup,
            following,
            after,
            updates,
            bft,
        ]);
    }
    rows
}

#[tokio::test(start_paused = true)]
async fn start() {
    for case in schedules(vec![
        vec![1, 4, 8, 9, 6, 8],
        vec![2, 1, 2, 4, 6, 8, 9],
        vec![3, 2, 5, 8, 6, 8, 9, 6, 8],
        vec![4, 4, 7, 6, 8, 9],
        vec![5, 1, 2, 3],
        vec![6, 5, 7],
        vec![7, 5, 8, 9, 6, 8],
        vec![8, 5, 8, 9, 6, 8],
        vec![9, 4, 8, 6, 8, 9],
    ]) {
        println!("ETNA {}", serde_json::to_string(&run(&case).await).unwrap());
    }
}
