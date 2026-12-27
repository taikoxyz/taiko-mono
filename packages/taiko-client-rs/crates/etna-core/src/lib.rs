//! Portable Etna consensus primitives shared by nodes, the lander and the Raiko2 guests.
//!
//! The crate proves nothing about its inputs: callers authenticate them and compose these checks
//! with their own range and execution rules.

#![cfg_attr(not(test), no_std)]
extern crate alloc;
#[cfg(test)]
extern crate std;
pub mod comet;
pub mod committee;
pub mod domain;
pub mod extra_data;
pub mod fallback;
pub mod key;
pub mod l1_header;
pub mod miss;
pub mod params;
pub mod staking;
#[cfg(test)]
mod test_utils;
pub mod types;
pub mod validator;
