//! Bind a reopened ABCI app to Comet's replay of the saved decision.
//! Only consume complete consensus messages from this launch.
use super::*;

pub(super) struct CometLog {
    path: PathBuf,
    offset: usize,
}

impl CometLog {
    pub fn new(nodes: &ContractConsensus, i: usize) -> Result<Self> {
        Self::at(nodes.comet_home(i).with_extension("log"))
    }

    fn at(path: PathBuf) -> Result<Self> {
        let offset = fs::metadata(&path)?.len().try_into()?;
        Ok(Self { path, offset })
    }

    fn suffix(&self) -> Result<Vec<u8>> {
        let mut log = fs::read(&self.path)?;
        ensure!(self.offset <= log.len(), "Comet log shrank");
        Ok(log.split_off(self.offset))
    }

    pub fn saved(&self, reply: u64, saved: u64, before: &str, after: &str) -> Result<[u64; 4]> {
        saved_handshake(&self.suffix()?, reply, saved, before, after)
    }
}

pub(super) struct Replay {
    log: CometLog,
    before: String,
    after: String,
}

impl Replay {
    pub fn new(nodes: &ContractConsensus, i: usize, old: &Window, next: &Window) -> Result<Self> {
        Ok(Self {
            log: CometLog::new(nodes, i)?,
            before: alloy_primitives::hex::encode_upper(old.tip().parent.hash),
            after: alloy_primitives::hex::encode_upper(next.tip().parent.hash),
        })
    }

    pub fn reached(&self, complete: bool) -> Result<bool> {
        Ok(handshake(&self.log.suffix()?, &self.before, &self.after)? ==
            if complete { 4 } else { 3 })
    }
}

fn consensus(log: &[u8]) -> Result<impl Iterator<Item = (&str, Vec<&str>)>> {
    let end = log.iter().rposition(|&b| b == b'\n').map_or(0, |i| i + 1);
    Ok(std::str::from_utf8(&log[..end])?.lines().filter_map(|line| {
        let (_, text) = line.strip_prefix("I[")?.split_once("] ")?;
        let (message, fields) = text.split_once(" module=")?;
        let mut words = fields.split_whitespace();
        (words.next() == Some("consensus")).then(|| (message.trim_end(), words.collect()))
    }))
}

fn handshake(log: &[u8], before: &str, after: &str) -> Result<usize> {
    let mut step = 0;
    for (message, args) in consensus(log)? {
        let expected = match message {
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

// A clean stop leaves both Comet stores at the same height. The completion
// line pairs the original Info height with the app hash at that saved height.
fn saved_handshake(
    log: &[u8],
    reply: u64,
    saved: u64,
    before: &str,
    after: &str,
) -> Result<[u64; 4]> {
    fn number(arg: &str, prefix: &str) -> Result<u64> {
        Ok(arg.strip_prefix(prefix).with_context(|| format!("expected {prefix}"))?.parse()?)
    }
    ensure!(matches!((reply, saved), (8, 8) | (8, 9) | (9, 9)), "unexpected Info or store height");
    let apply = reply < saved;
    let completion = if apply { 3 } else { 2 };
    let mut result = [0; 4];
    let mut step = 0;
    for (message, args) in consensus(log)? {
        let expected = match message {
            "ABCI Handshake App Info" => {
                ensure!(
                    args.len() >= 2 &&
                        args[1] == format!("hash={before}") &&
                        args[2..]
                            .iter()
                            .all(|v| !v.starts_with("height=") && !v.starts_with("hash=")),
                    "ambiguous or incorrect Info"
                );
                result[0] = number(args[0], "height=")?;
                ensure!(result[0] == reply, "Info height");
                0
            }
            "ABCI Replay Blocks" => {
                ensure!(args.len() == 3 && number(args[0], "appHeight=")? == reply, "app height");
                result[1] = number(args[1], "storeHeight=")?;
                result[2] = number(args[2], "stateHeight=")?;
                ensure!(result[1..3] == [saved, saved], "expected both Comet stores at {saved}");
                1
            }
            "Applying block" => {
                ensure!(apply && args.len() == 1, "unexpected application replay");
                result[3] = number(args[0], "height=")?;
                ensure!(result[3] == 9, "expected H9 application replay");
                2
            }
            "Replay last block using real app" | "Replay last block using mock app" => {
                anyhow::bail!("unexpected last-block replay")
            }
            "Completed ABCI Handshake - CometBFT and App are synced" => {
                ensure!(
                    args.len() == 2 &&
                        number(args[0], "appHeight=")? == reply &&
                        args[1] == format!("appHash={after}"),
                    "handshake result"
                );
                completion
            }
            _ => continue,
        };
        ensure!(step == expected, "unexpected saved handshake order at {message}");
        step += 1;
    }
    ensure!(step == completion + 1, "incomplete saved handshake");
    Ok(result)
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

#[test]
fn saved_handshake_order() -> Result<()> {
    let info =
        "I[0] ABCI Handshake App Info   module=consensus height=8 hash=AA software-version=1\n";
    let replay =
        "I[1] ABCI Replay Blocks module=consensus appHeight=8 storeHeight=9 stateHeight=9\n";
    let apply = "I[2] Applying block module=consensus height=9\n";
    let done = "I[3] Completed ABCI Handshake - CometBFT and App are synced module=consensus appHeight=8 appHash=BB\n";
    let short = [info, replay, apply, done].concat();
    let same = [info, replay, done]
        .concat()
        .replace("height=8 hash=AA", "height=9 hash=BB")
        .replace("appHeight=8", "appHeight=9");
    let missed = [info, replay, done]
        .concat()
        .replace("storeHeight=9 stateHeight=9", "storeHeight=8 stateHeight=8")
        .replace("appHash=BB", "appHash=AA");
    let read_missed = |s: &str| saved_handshake(s.as_bytes(), 8, 8, "AA", "AA");
    assert_eq!(read_missed(&missed)?, [8, 8, 8, 0]);
    assert!(read_missed(&missed.replace("I[3]", &format!("{apply}I[3]"))).is_err());
    assert!(read_missed(&missed.replace("appHash=AA", "appHash=BB")).is_err());
    assert!(read_missed(&missed.replace("hash=AA", "hash=BB")).is_err());
    assert!(read_missed(&missed.replace("storeHeight=8", "storeHeight=9")).is_err());
    assert!(saved_handshake(missed.as_bytes(), 8, 9, "AA", "AA").is_err());
    assert!(saved_handshake(short.as_bytes(), 8, 8, "AA", "BB").is_err());
    assert!(saved_handshake(same.as_bytes(), 9, 8, "BB", "BB").is_err());
    // A complete handshake from the preceding launch is still on disk.
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("comet.log");
    fs::write(&path, &short)?;
    let log = CometLog::at(path.clone())?;
    assert!(log.saved(8, 9, "AA", "BB").is_err());
    fs::write(&path, format!("{short}{}", same.trim_end()))?;
    assert!(log.saved(9, 9, "BB", "BB").is_err());
    fs::write(&path, format!("{short}{same}"))?;
    assert_eq!(log.saved(9, 9, "BB", "BB")?, [9, 9, 9, 0]);
    fs::write(&path, "")?;
    assert!(log.suffix().is_err());

    let read = |s: &str, height| {
        saved_handshake(s.as_bytes(), height, 9, if height == 8 { "AA" } else { "BB" }, "BB")
    };
    assert_eq!(read(&short, 8)?, [8, 9, 9, 9]);
    assert_eq!(read(&same, 9)?, [9, 9, 9, 0]);
    assert_eq!(read(format!("{same}{apply}").trim_end(), 9)?, [9, 9, 9, 0]);
    assert!(read(&same, 8).is_err());
    assert!(read(&same.replace("I[3]", &format!("{apply}I[3]")), 9).is_err());
    for invalid in [
        short.trim_end().to_owned(),
        short.replace(apply, ""),
        short.replace("height=9", "height=8"),
        short.replace("hash=AA", "hash=AB"),
        short.replace("hash=AA", "hash=AA height=9"),
        short.replace("storeHeight=9", "storeHeight=8"),
        short.replace("stateHeight=9", "stateHeight=8"),
        short.replace("appHeight=8", "appHeight=9"),
        short.replace("appHash=BB", "appHash=AA"),
        short.replace(apply, &apply.replace("module=consensus", "module=consensus2")),
        [info, apply, replay, done].concat(),
        [info, replay, apply, apply, done].concat(),
        format!("{short}{done}"),
        format!("{short}I[4] Replay last block using real app module=consensus\n"),
        format!("{short}I[4] Replay last block using mock app module=consensus\n"),
    ] {
        assert!(read(&invalid, 8).is_err(), "{invalid}");
    }
    Ok(())
}
