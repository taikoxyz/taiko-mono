//! Carry a round-one G0 decision into a real CometBFT successor.
use super::*;
use crate::{AppState, test_utils::test_key};

// CometBFT timestamps the height-six votes with the system clock. Insert
// a current L1 block at height seven's first ABCI request, after the last
// controlled read of the selected sibling. The checkpoint stays at three.
pub(super) struct Child {
    pin: u64,
    block: Option<successor::NextBlock>,
}

impl Child {
    pub(super) fn new(pin: u64) -> Self {
        assert!(pin > 69);
        Self { pin, block: None }
    }

    pub(super) async fn handle(
        &mut self,
        app: &mut Node,
        fx: &Fixture,
        req: Request,
    ) -> Result<Response, AbciError> {
        let block = self.block.get_or_insert_with(|| {
            assert!(matches!(req, Request::PrepareProposal(_) | Request::ProcessProposal(_)));
            let parent = app.state().unwrap();
            assert_eq!(parent.last_height, 6);
            assert_eq!(app.l1().state().finalized, 69);
            let input = InboxStorage { min_total_stake: U256::from(1), ..landed(app, fx, 3) };
            insert(app.l1(), fx, self.pin, &input, 1, None);
            // The synthetic snapshot at six places A in seat zero. Its
            // key-to-seat slot is an additional read in the parent state.
            assert_eq!(parent.next_validators[0].0, test_key(1));
            successor::prepare_seat(app, fx, parent.parent.hash);
            successor::NextBlock::new(self.pin, 3)
        });
        let proposal = match &req {
            Request::ProcessProposal(p) => Some(p.hash),
            _ => None,
        };
        let reply = block.handle(app, req, None).await?;
        if let Some(id) = proposal {
            let el = app.verdicts.get(&id).unwrap().block.header.hash_slow();
            recovery_quorum::snapshot_at(app, 7, el);
        }
        if let Response::FinalizeBlock(ref response) = reply {
            assert!(response.validator_updates.is_empty());
        }
        Ok(reply)
    }
}

pub(super) fn observations(line: &str, input: [u64; 4], parent: &AppState) -> Vec<Vec<u64>> {
    let rows: Vec<Vec<u64>> = serde_json::from_str(line).unwrap();
    assert_eq!(rows.len(), 9);
    rows.into_iter()
        .enumerate()
        .map(|(i, row)| {
            assert_eq!(row.len(), 19);
            assert_eq!(row[0], i as u64 + 1);
            [input.as_slice(), &row, &[parent.anchor.number]].concat()
        })
        .collect()
}
