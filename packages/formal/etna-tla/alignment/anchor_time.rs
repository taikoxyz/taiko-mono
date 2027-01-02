//! Sample one continuous anchor confirmation, including the pauses between reads.
use super::*;
use std::{future::poll_fn, pin::pin, task::Poll};
use tokio::time::{Duration, Instant, timeout};

async fn run(case: &[u64]) -> Vec<Row> {
    let &[mode, delta, ref replies @ ..] = case else { panic!("missing mode or delta") };
    let fx = Fixture::genesis(1);
    let dir = tempfile::tempdir().unwrap();
    let node = mid_epoch(&fx, dir.path(), 5).await;
    let header = RawL1Header::from(&l1_header(67, Fixture::l1_timestamp(65) + delta));
    let other = B256::repeat_byte(0xee);
    assert_ne!(header.hash(), other);
    for n in [65, 66] {
        node.l1().insert_header(RawL1Header::from(&l1_header(n, Fixture::l1_timestamp(n))));
    }
    {
        let mut l1 = node.l1().state();
        l1.calls.clear();
        for &reply in replies {
            let answer = match reply {
                1 => Ok(66),
                2 => Err(L1Error::Rpc("unavailable".into())),
                3 | 4 => {
                    l1.canonical_script.push_back(Ok(if reply == 3 {
                        header.hash()
                    } else {
                        other
                    }));
                    Ok(67)
                }
                5 => Ok(65),
                _ => panic!("unknown L1 reply {reply}"),
            };
            l1.finalized_script.push_back(answer);
        }
    }

    let mut rows = Vec::new();
    let start = Instant::now();
    let mut confirmation = pin!(node.confirm_anchor(7, &header));
    let observer = poll_fn(|cx| {
        // Both mock reads complete synchronously. A wake without a new
        // finality read must not create another observation.
        let result = confirmation.as_mut().poll(cx);
        let calls = std::mem::take(&mut node.l1().state().calls);
        if calls.is_empty() {
            assert!(result.is_pending());
            return Poll::Pending;
        }
        let reply = replies[rows.len()];
        let (raw, canonical) = match (reply, calls.as_slice()) {
            (1 | 5, [L1Call::Finalized, L1Call::Header(n)]) => (*n, 0),
            (2, [L1Call::Finalized]) => (0, 0),
            (3 | 4, [L1Call::Finalized, L1Call::CanonicalHash(n)]) => (0, *n),
            _ => panic!("unexpected reads for reply {reply}: {calls:?}"),
        };
        let outcome = match &result {
            Poll::Pending => 0,
            Poll::Ready(Ok(())) => 1,
            Poll::Ready(Err(AbciError::SafetyHalt(reason))) => {
                assert!(
                    reason.contains("anchor L1 block 67") &&
                        reason.contains("not on the own L1 chain"),
                    "{reason}"
                );
                if reason.contains("timestamp") {
                    2
                } else {
                    assert!(reason.contains("the own L1 holds"), "{reason}");
                    3
                }
            }
            other => panic!("unexpected confirmation result {other:?}"),
        };
        let elapsed = start.elapsed().as_millis() as u64;
        rows.push([mode, rows.len() as u64 + 1, delta, reply, elapsed, raw, canonical, outcome]);
        result.map(|_| ())
    });
    let timed_out = timeout(Duration::from_secs(12), observer).await.is_err();
    assert_eq!(rows.len(), replies.len());
    assert_eq!(timed_out, rows.last().unwrap()[7] == 0);
    let l1 = node.l1().state();
    assert!(l1.finalized_script.is_empty() && l1.canonical_script.is_empty());
    rows
}

#[tokio::test(start_paused = true)]
async fn reads() {
    for case in schedules(vec![
        vec![1, 12, 1, 1, 1, 1, 1, 1, 1],
        vec![2, 13, 1, 1, 1, 1, 1, 1, 1, 1],
        vec![3, 14, 1, 1, 1, 1, 1, 1, 1, 3],
        vec![4, 12, 1, 1, 1, 1, 1, 1, 3],
        vec![5, 12, 1, 1, 1, 1, 1, 2, 1, 1],
        vec![6, 12, 1, 1, 1, 1, 1, 5, 1, 3],
        vec![7, 13, 4, 4, 4, 4, 4, 4, 4],
        vec![8, 13, 4, 4, 4, 4, 4, 1, 4, 4],
        vec![9, 12, 1, 1, 1, 1, 4, 4, 4],
        vec![10, 12, 1, 1, 1, 2, 1, 1, 1, 1],
        // Additional samples for the reverse comparison. The L1 is two
        // blocks behind, then in the last two runs advances by one.
        vec![11, 1, 5, 5, 5, 5, 5, 5, 5],
        vec![12, 2, 5, 5, 5, 5, 5, 5, 5, 5],
        vec![13, 12, 5, 5, 5, 1, 1, 1, 1],
        vec![14, 13, 5, 5, 5, 1, 1, 1, 1, 3],
    ]) {
        println!("ETNA {}", serde_json::to_string(&run(&case).await).unwrap());
    }
}
