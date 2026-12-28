//! Normal Unzen switch with an own EL above or below S. Echo schedules
//! app-worker actions between the stock handshaker and executor calls.
use super::{
    generation::{START, boot, supply_start},
    startup::published_genesis,
    *,
};
use crate::{
    app::start::{Blocked, GENESIS_FILE, TRUST_ROOT_FILE},
    config::SwitchConfig,
    engine::EngineError,
    server::{AbciHandler, serve_with},
    switch::{IMPLEMENTATION_SLOT, l2_signal_service_address},
    test_utils::{EngineCall, test_options},
};
use alloy_primitives::Address;
use serde_json::json;
use std::time::Duration;
use tokio::{process::Command, time::timeout};

struct Switch {
    app: Node,
    fx: Fixture,
    advance: bool,
    dropped: Option<B256>,
}

impl Switch {
    async fn poll(&mut self, command: &str) -> usize {
        let app = &mut self.app;
        if command == "missing" {
            app.engine().state().storage_script.push_back(Err(EngineError::Transport(
                "start state temporarily unavailable".into(),
            )));
        } else if command == "retry" && self.advance {
            self.fx.advance_l1(app.l1(), 65, &self.fx.inbox);
        }
        let l1_before = app.l1().calls().len();
        let el_before = app.engine().calls().len();
        app.refresh_trust().await.unwrap();
        let target = app.trust.target.as_ref().unwrap();
        assert_eq!((target.height, target.hash), (START, self.fx.genesis_hash()));
        assert_eq!(target.comet_hash, Some(B256::ZERO));
        assert_eq!(target.l1_hash, app.l1().state().headers[&target.l1_number].hash());
        let reads = &app.l1().calls()[l1_before..];
        assert!(reads.contains(&L1Call::FinalizedUnzenHash {
            inbox: app.params.switch.as_ref().unwrap().unzen_inbox,
            hash: target.l1_hash,
        }));
        let checkpoint = reads.iter().any(|read| {
            matches!(read, L1Call::CallAt {address, hash, ..}
                if *address == Address::with_last_byte(0x57) && *hash == target.l1_hash)
        });
        assert_eq!(checkpoint, command != "missing");
        let proxies = [l2_signal_service_address(app.params.l2_chain_id), app.params.staking];
        let calls = app.engine().calls();
        let slots: Vec<_> = calls[el_before..]
            .iter()
            .filter_map(|read| match read {
                EngineCall::StorageAt { address, slots, hash } => {
                    assert_eq!(slots.as_slice(), &[IMPLEMENTATION_SLOT]);
                    assert_eq!(*hash, target.hash);
                    Some(*address)
                }
                _ => None,
            })
            .collect();
        assert_eq!(slots, proxies[..if command == "missing" { 1 } else { 2 }]);
        slots.len()
    }

    async fn sample(&mut self, command: &str) -> String {
        let slots = match command {
            "sample" => 0,
            "missing" | "retry" | "refresh" => self.poll(command).await,
            "reopen" => {
                let node = &self.app;
                let l1 = MockL1::default();
                *l1.state() = std::mem::take(&mut *node.l1().state());
                let fresh =
                    boot(l1, node.engine().reopen(), node.params.clone(), node.store.clone()).await;
                assert_eq!(fresh.state(), node.state());
                self.app = fresh;
                0
            }
            _ => panic!("unknown switch step {command}"),
        };
        let app = &self.app;
        let disk = app.store.load().unwrap().unwrap();
        assert_eq!(Some(&disk), app.state());
        assert!(app.store.fatal_evidence().unwrap().is_none());
        assert!(!app.store.start_dir().join(TRUST_ROOT_FILE).try_exists().unwrap());
        let initial = published_genesis(&self.fx, &app.store);
        let pin = app.trust.target.as_ref().map_or(0, |t| t.l1_number);
        let chain = &app.engine().state().chain;
        assert_eq!(disk.parent.hash, chain[&disk.last_height].hash_slow());
        let stale = self.dropped.is_some_and(|hash| chain[&(START + 1)].hash_slow() == hash);
        json!([
            chain.last_key_value().unwrap().0,
            u64::from(stale),
            disk.last_height,
            disk.anchor.number,
            pin,
            slots,
            u64::from(app.trust.is_ready()),
            initial,
        ])
        .to_string()
    }
}

impl AbciHandler for Switch {
    async fn handle_request(&mut self, req: Request) -> Result<Response, AbciError> {
        if let Request::Echo(e) = &req {
            let message = self.sample(&e.message).await;
            return Ok(Response::Echo(response::Echo { message }));
        }
        self.app.handle(req).await
    }
}

async fn history(lag: u64, advance: u64) -> Vec<Vec<u64>> {
    let mut rows = vec![];
    let mut fx = Fixture::build(GenesisSpec { genesis_height: START, ..GenesisSpec::new(2) });
    let fork_timestamp = fx.el_chain.last().unwrap().timestamp + 2;
    fx.params.switch = Some(SwitchConfig {
        unzen_inbox: Address::with_last_byte(0x54),
        fork_timestamp,
        signal_service_implementation: Address::with_last_byte(0x55),
        staking_implementation: Address::with_last_byte(0x56),
    });
    let root = tempfile::tempdir().unwrap();
    let store = Store::new(root.path().join("app"));
    let l1 = fx.l1();
    l1.state().etna_fork_time = Some((fx.params.inbox, fork_timestamp));
    let (engine, dropped) = if lag == 1 {
        let engine = MockEngine::with_chain([fx.el_chain[0].clone()]);
        engine.state().backfill.insert(START, fx.el_chain[1].clone());
        let app =
            Node::new(fx.l1(), engine, fx.params.clone(), store.clone(), test_options()).unwrap();
        let outcome = app.try_start().await;
        assert!(
            matches!(outcome, Err(Blocked::Wait(ref why)) if why.contains("syncs to block 120")),
            "{outcome:?}"
        );
        assert!(app.engine().calls().contains(&EngineCall::Forkchoice {
            head: fx.genesis_hash(),
            safe: B256::ZERO,
            finalized: B256::ZERO,
        }));
        assert!(store.load().unwrap().is_none() && !store.start_dir().try_exists().unwrap());
        let el = *app.engine().state().chain.last_key_value().unwrap().0;
        rows.push(vec![lag, advance, 1, el, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        (app.engine().reopen(), None)
    } else {
        let mut chain = fx.el_chain.clone();
        let mut stale = chain.last().unwrap().clone();
        stale.number += 1;
        stale.parent_hash = fx.genesis_hash();
        stale.timestamp += 1;
        // Unzen extraData carries the base-fee share and a uint48 proposal ID.
        stale.extra_data = vec![75, 0, 0, 0, 0, 0, 9].into();
        let hash = stale.hash_slow();
        chain.push(stale);
        (MockEngine::with_chain(chain), Some(hash))
    };
    supply_start(&fx, &l1, &engine);
    let app = boot(l1, engine, fx.params.clone(), store.clone()).await;
    let handler = Switch { app, fx, advance: advance == 1, dropped };
    let socket = root.path().join("app.sock");
    let address = format!("unix://{}", socket.display());
    let input = root.path().join("case.json");
    std::fs::write(
        &input,
        json!({
            "socket": address, "genesis": store.start_dir().join(GENESIS_FILE),
        })
        .to_string(),
    )
    .unwrap();
    let command = async {
        while !socket.exists() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        Command::new("./etna-restart.test")
            .args(["-test.run=^TestEtnaUnzenStart$", "-test.v", "-test.timeout=25s"])
            .env("ETNA_UNZEN_INPUT", input)
            .kill_on_drop(true)
            .output()
            .await
            .unwrap()
    };
    let output = tokio::select! {
        stop=serve_with(handler,&address,|msg:&str| panic!("{msg}"))=>panic!("ABCI stopped: {stop:?}"),
        result=timeout(Duration::from_secs(30),command)=>result.expect("switch timeout"),
    };
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        output.status.success() && stdout.contains("--- PASS: TestEtnaUnzenStart "),
        "lag {lag} advance {advance}: {stdout} {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let lines: Vec<_> = stdout.lines().filter_map(|line| line.strip_prefix("COMET ")).collect();
    assert_eq!(lines.len(), 1);
    let samples: Vec<[u64; 14]> = serde_json::from_str(lines[0]).unwrap();
    rows.extend(samples.into_iter().map(|fields| {
        let mut row = vec![lag, advance];
        row.extend(fields);
        row
    }));
    rows
}

#[tokio::test]
#[ignore = "requires the stock launcher staged by unzen_start.py"]
async fn run() {
    for input in schedules(vec![vec![0, 1], vec![1, 0]]) {
        let [lag, advance] = input[..] else { panic!("invalid switch input") };
        println!("ETNA {}", serde_json::to_string(&history(lag, advance).await).unwrap());
    }
}
