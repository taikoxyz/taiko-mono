//! Read the validator app that belongs to the same ContractConsensus fixture.
use std::path::PathBuf;

use test_harness::ContractConsensus;

pub fn app_dir(c: &ContractConsensus, i: usize) -> PathBuf {
    // ContractConsensus::start creates the two directories side by side.
    assert!(i < c.peers.len());
    c.comet_home(i).with_file_name(format!("app-{i}"))
}
