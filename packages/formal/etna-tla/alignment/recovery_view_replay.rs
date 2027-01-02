//! Bind a reopened ABCI app to Comet's replay of the saved decision.
//! Only consume complete consensus messages from this launch.
use super::*;

pub(super) struct Replay {
    path: PathBuf,
    offset: usize,
    before: String,
    after: String,
}

impl Replay {
    pub fn new(nodes: &ContractConsensus, i: usize, old: &Window, next: &Window) -> Result<Self> {
        let path = nodes.comet_home(i).with_extension("log");
        let offset = fs::metadata(&path)?.len().try_into()?;
        Ok(Self {
            path,
            offset,
            before: alloy_primitives::hex::encode_upper(old.tip().parent.hash),
            after: alloy_primitives::hex::encode_upper(next.tip().parent.hash),
        })
    }

    pub fn reached(&self, complete: bool) -> Result<bool> {
        let log = fs::read(&self.path)?;
        let suffix = log.get(self.offset..).context("Comet log shrank")?;
        Ok(handshake(suffix, &self.before, &self.after)? == if complete { 4 } else { 3 })
    }
}

fn handshake(log: &[u8], before: &str, after: &str) -> Result<usize> {
    let mut step = 0;
    for line in log.split_inclusive(|b| *b == b'\n').filter(|s| s.ends_with(b"\n")) {
        let Some((_, text)) =
            std::str::from_utf8(line)?.strip_prefix("I[").and_then(|l| l.split_once("] "))
        else {
            continue
        };
        let Some((message, fields)) = text.trim_end().split_once(" module=") else { continue };
        let mut words = fields.split_whitespace();
        if words.next() != Some("consensus") {
            continue
        }
        let args = words.collect::<Vec<_>>();
        let expected = match message.trim_end() {
            "ABCI Handshake App Info" => {
                ensure!(
                    args.starts_with(&["height=8", &format!("hash={before}")]),
                    "reopened app hash"
                );
                0
            }
            "ABCI Replay Blocks" => {
                ensure!(
                    args == ["appHeight=8", "storeHeight=9", "stateHeight=8"],
                    "replay heights"
                );
                1
            }
            "Replay last block using real app" => 2,
            "Replay last block using mock app" => anyhow::bail!("expected real replay"),
            "Completed ABCI Handshake - CometBFT and App are synced" => {
                // Comet logs the initial Info height alongside the replay result.
                ensure!(args == ["appHeight=8", &format!("appHash={after}")], "replay result");
                3
            }
            _ => continue,
        };
        ensure!(step == expected, "unexpected replay order at {message}");
        step += 1;
    }
    Ok(step)
}

#[test]
fn handshake_order() -> Result<()> {
    let pending = concat!(
        "I[0] ABCI Handshake App Info   module=consensus height=8 hash=AA software-version=1\n",
        "I[1] ABCI Replay Blocks module=consensus appHeight=8 storeHeight=9 stateHeight=8\n",
        "I[2] Replay last block using real app module=consensus \n"
    );
    let done = "I[3] Completed ABCI Handshake - CometBFT and App are synced module=consensus appHeight=8 appHash=BB\n";
    let full = format!("{pending}{done}");
    let read = |s: &str| handshake(s.as_bytes(), "AA", "BB");
    assert_eq!(read(pending)?, 3);
    assert_eq!(read(&full)?, 4);
    assert_eq!(read(full.trim_end())?, 3);
    assert_eq!(read(&pending.replace("module=consensus", "module=consensus2"))?, 0);
    for invalid in [
        full.replace("hash=AA", "hash=AB"),
        full.replace("storeHeight=9", "storeHeight=8"),
        full.replace("stateHeight=8", "stateHeight=9"),
        full.replace("real app", "mock app"),
        full.replace("appHash=BB", "appHash=AA"),
        format!("{pending}{pending}"),
        done.to_owned(),
    ] {
        assert!(read(&invalid).is_err());
    }
    Ok(())
}
