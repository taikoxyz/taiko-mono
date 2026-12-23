//! `Info`, `Query` and `CheckTx`.

use tendermint::{
    AppHash,
    abci::{Code, request, response},
    block::Height,
};

use super::{
    APP_NAME, APP_VERSION, AbciError, App, ErrorClass, app_hash, at_generation_start,
    check_stored_state, classify, cometbft_height, contradiction_halt, finalize::Backoff, within,
};
use crate::{engine::Engine, l1::L1Source, store::AppState};

/// Response code of a rejected `CheckTx` and of a failed `Query`.
pub const CODE_REJECTED: u32 = 1;

/// The `CheckTx` rejection log: user transactions travel over EL devp2p (Comet mempool `nop`).
pub const CHECK_TX_LOG: &str = "transactions go to the execution layer";

impl<L: L1Source, E: Engine> App<L, E> {
    /// Handles `Info`: the last committed height and its `app_hash`.
    ///
    /// Reports height 0 while no block of this generation is committed, so CometBFT re-sends
    /// `InitChain`.
    ///
    /// The EL held the reported block when the app opened its socket. One that lost it since stops
    /// the process ([`AbciError::ExecutionLost`]).
    pub(super) async fn info(&mut self, _req: request::Info) -> Result<response::Info, AbciError> {
        if let Some(state) = &self.state {
            self.check_committed_head(state).await?;
            // Logged for an operator diagnosing a CometBFT AppHash mismatch.
            tracing::info!(
                height = state.last_height,
                app_hash = %state.parent.hash,
                "Info answers the committed app hash"
            );
        }
        let (last_block_height, last_block_app_hash) = match &self.state {
            Some(state) if !at_generation_start(state) => {
                (cometbft_height(state.last_height), app_hash(state))
            }
            _ => (Height::from(0u32), AppHash::default()),
        };
        Ok(response::Info {
            data: APP_NAME.to_string(),
            version: env!("CARGO_PKG_VERSION").to_string(),
            app_version: APP_VERSION,
            last_block_height,
            last_block_app_hash,
        })
    }

    /// Resumes at the highest committed state whose block the EL holds, before the server accepts
    /// any ABCI connection, so CometBFT's handshake replays the blocks the EL lost. An EL that
    /// holds none of them syncs to the committed head from its peers. A contradiction is a recorded
    /// safety halt. A no-op before the start is installed.
    pub async fn align_startup(&mut self) -> Result<(), AbciError> {
        let result = self.resume_where_the_el_is().await;
        if let Err(error) = &result {
            self.record_fatal_failure(error);
        }
        result
    }

    /// [`App::align_startup`], retrying missing data.
    async fn resume_where_the_el_is(&mut self) -> Result<(), AbciError> {
        let Some(newest) = self.state.as_ref().map(|state| (state.last_height, state.parent.hash))
        else {
            return Ok(());
        };
        let mut backoff = Backoff::startup("startup alignment", newest.0);
        let state = loop {
            let attempt = match self.newest_held_state().await {
                Ok(Some(state)) => break state,
                Ok(None) => {
                    self.sync_el_to("EL sync to the committed head", newest.0, newest.1).await
                }
                Err(error) => Err(error),
            };
            let error = attempt.err().unwrap_or(AbciError::ElBlockMissing(newest.0));
            self.await_startup_input(&mut backoff, "EL alignment", error).await?;
        };
        tracing::info!(
            height = state.last_height,
            committed = newest.0,
            el_hash = %state.parent.hash,
            "the EL holds this committed block; opening the ABCI socket"
        );
        self.state = Some(state);
        self.publish_state_metrics();
        Ok(())
    }

    /// The highest retained state whose block the EL holds with its state.
    async fn newest_held_state(&self) -> Result<Option<AppState>, AbciError> {
        let read = self.engine.latest_header();
        let head = within("EL head read", self.opts.engine_timeout, read).await?;
        let head = head.map_or(0, |header| header.number);
        for height in self.store.state_heights()?.into_iter().rev().filter(|h| *h <= head) {
            let Some(state) = self.store.load_at(height)? else { continue };
            check_stored_state(&state, &self.params)?;
            let read = self.engine.historical_state_available(state.parent.hash);
            if self.el_holds(&state).await? &&
                within("EL state read", self.opts.engine_timeout, read).await?
            {
                return Ok(Some(state));
            }
        }
        Ok(None)
    }

    /// Whether the EL's canonical chain holds the head of `state`; another block there is a safety
    /// halt.
    async fn el_holds(&self, state: &AppState) -> Result<bool, AbciError> {
        let (number, hash) = (state.last_height, state.parent.hash);
        let read = self.engine.header_by_number(number);
        match within("EL header read", self.opts.engine_timeout, read).await? {
            Some(header) if header.hash_slow() == hash => Ok(true),
            Some(header) => Err(AbciError::SafetyHalt(format!(
                "execution engine serves {} at committed height {number}, the app state has {hash}",
                header.hash_slow()
            ))),
            None => Ok(false),
        }
    }

    /// Fails with [`AbciError::ExecutionLost`] once the EL answers that it lacks the committed
    /// head. An EL that cannot answer now keeps the caller's own retry.
    pub(super) async fn check_committed_head(&self, state: &AppState) -> Result<(), AbciError> {
        match self.el_holds(state).await {
            Ok(true) => Ok(()),
            Ok(false) => Err(AbciError::ExecutionLost(state.last_height)),
            Err(error) => match classify(&error) {
                ErrorClass::MissingData => Ok(()),
                ErrorClass::Contradiction => Err(contradiction_halt(error)),
                ErrorClass::Other => Err(error),
            },
        }
    }

    /// Handles `Query`: `/status` and `/signers` (JSON). Callers authenticate the
    /// answers themselves.
    pub(super) fn query(&self, req: crate::wire::request::Query) -> response::Query {
        let height =
            self.state.as_ref().map_or(Height::from(0u32), |s| cometbft_height(s.last_height));
        match self.query_value(&req.path) {
            Ok(value) => response::Query { value: value.into(), height, ..Default::default() },
            Err(log) => response::Query {
                code: Code::from(CODE_REJECTED),
                log,
                height,
                ..Default::default()
            },
        }
    }

    /// The answer to the query `path`, or the reason it has none.
    fn query_value(&self, path: &str) -> Result<Vec<u8>, String> {
        let Some(state) = &self.state else {
            return Err("the app is not initialized".into());
        };
        if path == "/status" {
            let status = self.status().ok_or("the app is not initialized")?;
            return serde_json::to_vec(&status).map_err(|e| e.to_string());
        }
        if path == "/signers" {
            return serde_json::to_vec(&state.signers).map_err(|e| e.to_string());
        }
        Err(format!("unknown query path {path:?}"))
    }

    /// Handles `CheckTx`: rejects every transaction.
    pub(super) fn check_tx(&self, _req: request::CheckTx) -> response::CheckTx {
        response::CheckTx {
            code: Code::from(CODE_REJECTED),
            log: CHECK_TX_LOG.to_string(),
            ..Default::default()
        }
    }
}
