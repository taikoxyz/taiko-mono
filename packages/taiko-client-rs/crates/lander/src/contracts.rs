//! The Inbox's ABI and the errors a landing can estimate.

use alloy::sol;

sol!(
    #[sol(all_derives, rpc)]
    "../../../protocol/contracts/layer1/etna/iface/IEtnaInbox.sol"
);

sol! {
    /// Every block of the batch is already settled.
    error AlreadySettled();
    /// No landing ended at the batch's parent, as after a reorg that dropped it.
    error MissingParentLanding();
}
