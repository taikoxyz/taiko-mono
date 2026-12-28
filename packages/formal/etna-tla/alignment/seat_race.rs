//! Check the parent lookup on each side of the seat competition.

use std::env;

use alloy_primitives::{Address, U256};
use etna_core::miss::{miss_bitmap, missing_addresses};

#[test]
fn parent_masks() {
    let inputs: Vec<[u64; 4]> =
        serde_json::from_str(&env::var("ETNA_RACE_PARENTS").unwrap()).unwrap();
    let mut masks = Vec::new();
    // Rename the four fallback addresses by key number. Only A can
    // miss, even when B holds A's former seat.
    let signers = [1, 2, 3, 4].map(Address::with_last_byte);
    for [mode, height, missing, word] in inputs {
        assert!(missing <= 1);
        let votes = [true, true, true, missing == 0];
        let absent = missing_addresses(&signers, &votes).unwrap();
        assert_eq!(absent.as_slice(), &signers[4 - missing as usize..]);
        let mask = miss_bitmap(&absent, |key| {
            assert_eq!(key, signers[3]);
            U256::from(word)
        });
        masks.push([mode, height, u64::try_from(mask).unwrap()]);
    }
    println!("ETNA {}", serde_json::to_string(&masks).unwrap());
}
