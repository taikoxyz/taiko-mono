//! `Info`, `Query` and `CheckTx`.

use tendermint::{
    AppHash,
    abci::{Code, request, response},
    block::Height,
};

use super::{
    APP_NAME, APP_VERSION, AbciError, App, ErrorClass, app_hash, at_generation_origin, classify,
    cometbft_height, execution_recovery::SuffixRestore, within,
};
use crate::{
    engine::Engine,
    l1::L1Source,
    store::{AppState, ExecutionFloor, Record},
};

/// Response code of a rejected `CheckTx` and of a failed `Query`.
pub const CODE_REJECTED: u32 = 1;

/// The `CheckTx` rejection log: user transactions travel over EL devp2p (Comet mempool `nop`).
pub const CHECK_TX_LOG: &str = "transactions go to the execution layer";

impl<L: L1Source, E: Engine> App<L, E> {
    /// Handles `Info`: the last committed height and its `app_hash` (CONS-3.1-8).
    ///
    /// Reports height 0 while no block of this generation is committed, so CometBFT re-sends
    /// `InitChain`.
    ///
    /// The first `Info` on a new connection set reconciles the EL again, so `Info` never reports
    /// a height the EL lacks (CONS-3.1-9). Later calls (e.g. RPC `/abci_info`, on the consensus
    /// worker) answer from the committed state, so an EL hiccup cannot delay consensus.
    pub(super) async fn info(&mut self, _req: request::Info) -> Result<response::Info, AbciError> {
        let handshake = !self.el_reconciled();
        self.reconcile_el_once("startup Info").await?;
        if handshake && let Some(state) = &self.state {
            // Logged for an operator diagnosing a CometBFT AppHash mismatch (SYNC-9-5c).
            let report = super::AppHashReport::of(state);
            tracing::info!(%report, "handshake Info answers the committed app hash");
        }
        let (last_block_height, last_block_app_hash) = match &self.state {
            Some(state) if !at_generation_origin(state) => {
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

    /// Makes the EL serve the committed head before the server accepts any ABCI connection, so
    /// CometBFT's handshake never meets a misaligned app (CONS-3.1-9). A contradiction is a
    /// recorded safety halt. A no-op before `InitChain`.
    pub async fn align_startup(&mut self) -> Result<(), AbciError> {
        let result = self.reconcile_el_once("startup alignment").await;
        match &result {
            Ok(()) => {
                if let Some(state) = &self.state {
                    tracing::info!(
                        height = state.last_height,
                        el_hash = %state.parent.hash,
                        "the EL serves the committed boundary; opening the ABCI socket"
                    );
                }
            }
            Err(error) => {
                self.record_fatal_failure(error);
            }
        }
        result
    }

    /// Reconciles the EL with the committed state once per set of ABCI connections, retrying
    /// missing data (SYNC-9-7).
    ///
    /// Success records the count read before the reconcile started, so a connection accepted
    /// meanwhile makes the next `Info` reconcile again.
    pub(super) async fn reconcile_el_once(&mut self, what: &'static str) -> Result<(), AbciError> {
        let Some(state) = &self.state else { return Ok(()) };
        if self.el_reconciled() {
            return Ok(());
        }
        let epoch = self.connections.current();
        let mut backoff = super::finalize::Backoff::startup(what, state.last_height);
        while let Err(error) = self.reconcile_el(state).await {
            self.await_startup_input(&mut backoff, "EL reconciliation", error).await?;
        }
        self.el_reconciled_epoch = Some(epoch);
        Ok(())
    }

    /// Makes sure the EL serves any execution floor, then the committed head.
    ///
    /// A missing head is re-executed from retained bodies, else synced from peers. An EL ahead
    /// of the state is fine: CometBFT replays and `FinalizeBlock` re-executes idempotently.
    async fn reconcile_el(&self, state: &AppState) -> Result<(), AbciError> {
        if let Some(floor) = state.execution_floor {
            self.check_execution_floor(floor).await?;
        }
        let (number, hash) = (state.last_height, state.parent.hash);
        let opts = self.opts;
        match within("EL header read", opts.engine_timeout, self.engine.header_by_number(number))
            .await?
        {
            Some(header) if header.hash_slow() == hash => Ok(()),
            Some(header) => Err(AbciError::SafetyHalt(format!(
                "execution engine serves {} at committed height {number}, the app state has {hash}",
                header.hash_slow()
            ))),
            None => {
                tracing::info!(
                    number,
                    %hash,
                    "execution engine lacks the committed head; re-executing the retained committed \
                     blocks"
                );
                let (missing, detail) = match self.restore_committed_execution(state).await? {
                    SuffixRestore::Restored => {
                        return self.sync_el_to("EL sync to the committed head", number, hash).await
                    }
                    SuffixRestore::Missing(missing) => {
                        (missing, "waiting for the EL to acquire it")
                    }
                    SuffixRestore::Syncing(missing) => (missing, "the EL is syncing below it"),
                };
                let pending = AbciError::ExecutionInputMissing {
                    head: number,
                    missing,
                    detail: detail.into(),
                };
                tracing::warn!(number, missing, %hash, "{pending}");
                self.trust.await_authentication(pending.to_string());
                self.sync_el_to("EL sync to the committed head", number, hash).await.map_err(
                    |error| match classify(&error) {
                        ErrorClass::MissingData => AbciError::ExecutionInputMissing {
                            head: number,
                            missing,
                            detail: error.to_string(),
                        },
                        _ => error,
                    },
                )
            }
        }
    }

    /// Makes sure the own EL serves the import's execution floor (DATA-5.4-4) and still holds its
    /// state (DATA-5.4-6). Another block there is a safety halt; a missing one is missing data.
    async fn check_execution_floor(&self, floor: ExecutionFloor) -> Result<(), AbciError> {
        let ExecutionFloor { number, hash } = floor;
        let timeout = self.opts.engine_timeout;
        match within("EL execution floor read", timeout, self.engine.header_by_number(number))
            .await?
        {
            Some(header) if header.hash_slow() == hash => {}
            Some(header) => {
                return Err(AbciError::SafetyHalt(format!(
                    "execution engine serves {} at execution floor {number}, the landed import \
                     has {hash}",
                    header.hash_slow()
                )));
            }
            None => return Err(AbciError::ElBlockMissing(number)),
        }
        let state = self.engine.historical_state_available(hash);
        if within("EL execution floor state read", timeout, state).await? {
            Ok(())
        } else {
            Err(AbciError::ElBlockMissing(number))
        }
    }

    /// Handles `Query`: `/trust`, `/status`, `/signers` (JSON) and `/val_state/<height>` (raw
    /// preimage). Callers authenticate the answers themselves.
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
        if path == "/trust" {
            return serde_json::to_vec(&self.trust.snapshot()).map_err(|e| e.to_string());
        }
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
        let Some(height) = path.strip_prefix("/val_state/") else {
            return Err(format!("unknown query path {path:?}"));
        };
        let parsed = height.parse::<u64>().ok().filter(|h| h.to_string() == height);
        let height = parsed.ok_or_else(|| format!("invalid height {height:?}"))?;
        self.val_state_preimage(height)
    }

    /// The validator-state preimage after the committed `height`, recomputed from the store's
    /// records, never from CometBFT's.
    ///
    /// Retained from s − 1 (s the committed checkpoint, never below the origin) through the
    /// head; s − 1's is the preimage an import package at s carries (5.4).
    pub fn val_state_preimage(&self, height: u64) -> Result<Vec<u8>, String> {
        let state = self.state.as_ref().ok_or("the app is not initialized")?;
        let floor = state.comet_history_floor().saturating_sub(1).max(state.origin_height());
        let last = state.last_height;
        if !(floor..=last).contains(&height) {
            return Err(format!(
                "the validator state at height {height} is not retained (retained: {floor}..={last})"
            ));
        }
        if height == last {
            return Ok(state.val_state.encode());
        }
        let reason = match self.store.load_val_state(height) {
            Ok(Record::Valid(recomputed)) => return Ok(recomputed.encode()),
            Ok(Record::Missing) => format!("no validator-state snapshot at or below {height}"),
            Ok(Record::Corrupt(reason)) => reason,
            Err(error) => format!("cannot read the validator records: {error}"),
        };
        tracing::warn!(
            height,
            %reason,
            "validator state at {height} is missing data; recomputing needs a snapshot at or \
             below it and the update records since"
        );
        Err(format!("the validator state at height {height} cannot be recomputed: {reason}"))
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
