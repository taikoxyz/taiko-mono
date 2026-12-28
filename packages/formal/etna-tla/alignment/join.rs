//! Exercise a fresh full node with the pinned ABCI app and stock CometBFT.

#[path = "../../../crates/lander/tests/support/mod.rs"]
mod contracts_support;
mod support {
    pub mod join_commits;
    pub mod join_landing;
    pub mod process;
    #[allow(dead_code)] // Existing CLI support includes other recovery scenarios.
    pub mod recovery;
    pub mod validator_store;
}

use std::{env, path::Path};

use anyhow::{Result, ensure};
use contracts_support::ContractFixture;
use support::recovery::full_node::join_full;
use test_harness::set_interval_mining;

async fn run(inputs: [u64; 3], held: bool) -> Result<()> {
    ensure!(env::current_dir()? == Path::new(env!("CARGO_MANIFEST_DIR")), "wrong staged client");
    test_harness::init_tracing();
    let f = if held {
        ensure!(
            matches!(
                inputs,
                [1, 0, 1] |
                    [2, 0, 2] |
                    [3, 0, 3] |
                    [10, 9, 10] |
                    [0, 0, 10] |
                    [2, 2, 10] |
                    [8, 7, 10] |
                    [8, 8, 10]
            ),
            "unexpected held inputs"
        );
        ContractFixture::deploy_config(4, inputs[2]).await?
    } else {
        ContractFixture::deploy_config(4, 120).await?
    };
    set_interval_mining(&f.anvil.provider, 1).await?;
    let mut c = f.start_consensus().await?;
    let result = join_full::observe(&f, &mut c, inputs, held).await;
    c.stop().await?;
    println!("ETNA {}", serde_json::to_string(&result?)?);
    Ok(())
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn from_model() -> Result<()> {
    run(serde_json::from_str(&env::var("ETNA_JOIN")?)?, false).await
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "docker"]
async fn held_from_model() -> Result<()> {
    run(serde_json::from_str(&env::var("ETNA_JOIN")?)?, true).await
}

macro_rules! native {
    ($name:ident, $head:literal, $parent:literal, $target:literal) => {
        native!($name, $head, $parent, $target, false);
    };
    ($name:ident, $head:literal, $parent:literal, $target:literal, $held:literal) => {
        #[tokio::test(flavor = "multi_thread")]
        #[ignore = "docker"]
        async fn $name() -> Result<()> {
            run([$head, $parent, $target], $held).await
        }
    };
}

native!(origin, 0, 0, 0);
native!(one, 1, 0, 1);
native!(two, 2, 0, 2);
native!(three, 3, 0, 3);
native!(shallow, 2, 2, 10);
native!(between, 8, 7, 10);
native!(tip, 10, 9, 10);
native!(older, 10, 11, 12);
native!(ahead, 10, 0, 9);
native!(held_one, 1, 0, 1, true);
native!(held_two, 2, 0, 2, true);
native!(held_three, 3, 0, 3, true);
native!(held_tip, 10, 9, 10, true);
native!(held_empty, 0, 0, 10, true);
native!(held_shallow, 2, 2, 10, true);
native!(held_between, 8, 7, 10, true);
native!(held_linked, 8, 8, 10, true);
