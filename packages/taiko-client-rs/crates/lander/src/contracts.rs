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

#[cfg(test)]
mod tests {
    use super::IEtnaInbox::{Landed, configHashCall};
    use crate::test_utils::vectors;
    use alloy::sol_types::{SolCall, SolEvent};
    use alloy_primitives::{B256, LogData};

    /// The generated `Landed` event and `configHash()` view match the shared vectors.
    #[test]
    fn generated_abi_matches_the_shared_vectors() {
        let landed = "/governance_events/landed";
        assert_eq!(Landed::SIGNATURE, vectors::str_at(&format!("{landed}/signature")));
        assert_eq!(Landed::SIGNATURE_HASH, vectors::b256_at(&format!("{landed}/topic0")));
        let mut topics = vec![Landed::SIGNATURE_HASH];
        topics.extend(vectors::b256s_at(&format!("{landed}/indexed_topics")));
        let data = vectors::bytes_at(&format!("{landed}/data"));
        let log = LogData::new(topics.clone(), data.clone()).unwrap();
        let event = Landed::decode_log_data(&log).unwrap();
        assert_eq!(event.encode_topics().into_iter().map(B256::from).collect::<Vec<_>>(), topics);
        assert_eq!(event.encode_data(), data.to_vec());

        assert_eq!(configHashCall::SIGNATURE, vectors::str_at("/view_abi/config_hash/signature"));
        assert_eq!(
            configHashCall::SELECTOR.as_slice(),
            vectors::bytes_at("/view_abi/config_hash/selector").as_ref()
        );
    }
}
