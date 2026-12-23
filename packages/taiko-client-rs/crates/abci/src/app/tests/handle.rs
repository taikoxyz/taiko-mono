//! [`App::handle`] dispatch of the methods without app logic.

use crate::wire::{Request, Response, request, response};
use tendermint::{Hash, Time, account, block::Height};

use super::*;

/// A fresh, uninitialized fixture app.
fn app(dir: &Path) -> App<MockL1, MockEngine> {
    Fixture::genesis(1).app(dir)
}

#[tokio::test]
async fn echo_and_flush_answer_in_kind() {
    let dir = tempfile::tempdir().unwrap();
    let mut app = app(dir.path());
    let echo = request::Echo { message: "ping".into() };
    assert_eq!(
        app.handle(Request::Echo(echo)).await.unwrap(),
        Response::Echo(response::Echo { message: "ping".into() })
    );
    assert_eq!(app.handle(Request::Flush).await.unwrap(), Response::Flush);
}

#[tokio::test]
async fn vote_extensions_are_empty_and_accepted() {
    let dir = tempfile::tempdir().unwrap();
    let mut app = app(dir.path());
    let extend = request::ExtendVote {
        hash: Hash::None,
        height: Height::from(5u32),
        time: Time::unix_epoch(),
        txs: vec![],
        proposed_last_commit: None,
        misbehavior: vec![],
        next_validators_hash: Hash::None,
        proposer_address: account::Id::new([1; 20]),
    };
    assert_eq!(
        app.handle(Request::ExtendVote(extend)).await.unwrap(),
        Response::ExtendVote(response::ExtendVote { vote_extension: Default::default() })
    );
    let verify = request::VerifyVoteExtension {
        hash: Hash::None,
        validator_address: account::Id::new([2; 20]),
        height: Height::from(5u32),
        vote_extension: vec![1, 2, 3].into(),
    };
    assert_eq!(
        app.handle(Request::VerifyVoteExtension(verify)).await.unwrap(),
        Response::VerifyVoteExtension(response::VerifyVoteExtension::Accept)
    );
}
