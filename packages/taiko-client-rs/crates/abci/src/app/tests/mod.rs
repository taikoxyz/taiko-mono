//! App handler tests over [`MockL1`], [`MockEngine`] and a tempdir [`Store`], driven by
//! [`Fixture`] genesis setups.

use crate::wire::{Request, Response, request, request::InitChain, response};
use std::{path::Path, sync::Arc};

use super::{AbciError, App, AppOptions};
use crate::{
    config::ChainParams,
    store::Store,
    test_utils::{EngineCall, Fixture, MockEngine, MockL1},
};

mod el_loss;
mod finalize;
mod handle;
mod info;
mod init;
mod landed;
mod metrics;
mod miss_bitmap;
mod prepare;
mod process;
mod proposal;
mod recovery_init;
mod recovery_trust;
mod rules_schedule;
mod signers;
mod start;
mod startup_alignment;

/// A fresh app over the given parts, with a store in `dir`.
fn app_with(
    l1: MockL1,
    engine: MockEngine,
    params: ChainParams,
    dir: &Path,
    opts: AppOptions,
) -> App<MockL1, MockEngine> {
    App::new(l1, engine, params, Store::volatile(dir.to_path_buf()), opts).expect("app starts")
}

/// Sends `InitChain` through [`App::handle`].
async fn init_chain(
    app: &mut App<MockL1, MockEngine>,
    req: InitChain,
) -> Result<response::InitChain, AbciError> {
    app.start_and_init(req).await
}

/// Sends `Info` through [`App::handle`].
async fn info(app: &mut App<MockL1, MockEngine>) -> Result<response::Info, AbciError> {
    let req = request::Info {
        version: "0.39.0".into(),
        block_version: 11,
        p2p_version: 9,
        abci_version: "2.2.0".into(),
    };
    match app.handle(Request::Info(req)).await? {
        Response::Info(r) => Ok(r),
        other => panic!("Info answered {other:?}"),
    }
}

/// Aligns the app with its EL as the server does before it listens, then sends `Info`.
async fn start_and_info(app: &mut App<MockL1, MockEngine>) -> Result<response::Info, AbciError> {
    app.align_startup().await?;
    info(app).await
}

/// Sends `Query(path)` through [`App::handle`].
async fn query(app: &mut App<MockL1, MockEngine>, path: &str) -> response::Query {
    let req = request::Query {
        data: Default::default(),
        path: path.into(),
        height: Default::default(),
        prove: false,
    };
    match app.handle(Request::Query(req)).await.expect("Query never fails") {
        Response::Query(r) => r,
        other => panic!("Query answered {other:?}"),
    }
}

async fn initialized(fx: &Fixture, dir: &Path) -> App<MockL1, MockEngine> {
    let mut app = fx.app(dir);
    init_chain(&mut app, fx.request.clone()).await.expect("InitChain succeeds");
    app.l1().state().calls.clear();
    app
}

/// Asserts that `app` holds no state and nothing was persisted in `dir`.
fn assert_not_initialized(app: &App<MockL1, MockEngine>, dir: &Path) {
    assert!(app.state().is_none(), "no state after a rejected InitChain");
    assert_eq!(Store::volatile(dir.to_path_buf()).load().expect("store loads"), None);
}

mod trust;
