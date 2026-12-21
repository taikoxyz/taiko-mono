//! The EL bootstrap before stock state sync. It never reads or initializes signing credentials.
use crate::{error::Result, import};
use clap::Parser;
use std::path::PathBuf;

/// Authenticate the landed checkpoint at `--height` on own finalized L1, install the EL at it in
/// a private stage and publish it as ROOT/ready/el, then print one JSON line with the checkpoint
/// and the stock state-sync trust root. Rerun after any interruption. A Safety error exits 2.
#[derive(Debug, Clone, Parser)]
pub struct Command {
    /// Own deployment and L1.
    #[command(flatten)]
    own: import::Own,
    /// Local inputs.
    #[command(flatten)]
    inputs: import::Inputs,
    /// The landed checkpoint s.
    #[arg(long)]
    height: u64,
    /// Import root, created if absent. It holds the lock, the stage and `ready`.
    #[arg(long)]
    root: PathBuf,
}

impl Command {
    /// Run the bootstrap on the one-shot runtime.
    pub async fn run(&self) -> Result<()> {
        let view = import::import(&self.own, &self.inputs, self.height, &self.root).await?;
        println!("{view}");
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn documented_flags_parse() {
        let own = ["--l1.http", "http://127.0.0.1:8545", "--l2.chain-id", "167001"];
        let required = [
            "--height",
            "600",
            "--root",
            "/r",
            "--comet-genesis",
            "/g",
            "--l2.http",
            "http://127.0.0.1:9545",
            "--el-source",
            "/s",
            "--el-chain",
            "/c",
            "--el-helper",
            "/e",
        ];
        let parse = |args: &[&str]| Command::try_parse_from(["abci-import"].iter().chain(args));
        let command = parse(&[&own[..], &required].concat()).unwrap();
        assert_eq!((command.own.l2_chain_id, command.height), (167001, 600));
        for skip in (0..required.len()).step_by(2) {
            let mut partial = own.to_vec();
            partial.extend(
                required.iter().enumerate().filter(|(i, _)| i / 2 != skip / 2).map(|x| x.1),
            );
            assert!(parse(&partial).is_err(), "{}", required[skip]);
        }
        for removed in ["import", "export", "status"] {
            assert!(parse(&[&[removed][..], &own, &required].concat()).is_err(), "{removed}");
        }
    }
}
