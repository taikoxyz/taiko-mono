//! Compare FilePV positions across observations of a single signing domain.

use std::{fs, path::Path};

use anyhow::{Context, Result, ensure};

pub struct Progress {
    owner: String,
    position: (u64, u64, u64),
    bytes: Vec<u8>,
}

impl Progress {
    pub fn continues(&self, previous: &Self) -> Result<()> {
        ensure!(self.owner == previous.owner, "different WAL owner");
        ensure!(
            self.position >= previous.position,
            "FilePV regressed from {:?} to {:?}",
            previous.position,
            self.position
        );
        ensure!(
            self.position != previous.position || self.bytes == previous.bytes,
            "FilePV changed at {:?}",
            self.position
        );
        Ok(())
    }
}

pub fn sample(
    file: &Path,
    owner: &Path,
    address: &str,
    minimum: u64,
    head: u64,
) -> Result<Progress> {
    let owner = fs::read_to_string(owner)?;
    ensure!(owner == address, "unexpected WAL owner");
    let bytes = fs::read(file)?;
    let state: serde_json::Value = serde_json::from_slice(&bytes)?;
    let height = state["height"].as_str().context("FilePV height")?.parse::<u64>()?;
    let round = state["round"].as_u64().context("FilePV round")?;
    let step = state["step"].as_u64().context("FilePV step")?;
    ensure!(
        (minimum..=head.saturating_add(1)).contains(&height),
        "FilePV height {height} at head {head}"
    );
    ensure!(
        if height == 0 { round == 0 && step == 0 } else { (1..=3).contains(&step) },
        "invalid FilePV step"
    );
    Ok(Progress { owner, position: (height, round, step), bytes })
}

#[test]
fn retains_signing_position() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let file = dir.path().join("state.json");
    let owner = dir.path().join("validator-key");
    let key = "01".repeat(20);
    fs::write(&owner, &key)?;
    let read = || sample(&file, &owner, &key, 7, 12);
    assert!(read().is_err());
    let state = |h: u64, r: u64, s: u64| {
        fs::write(
            &file,
            serde_json::json!({"height":h.to_string(),"round":r,"step":s}).to_string(),
        )?;
        read()
    };
    let before = state(12, 2, 2)?;
    read()?.continues(&before)?;
    for (h, r, s) in [(7, 2, 2), (12, 1, 3), (12, 2, 1)] {
        assert!(state(h, r, s)?.continues(&before).is_err());
    }
    for (h, r, s) in [(12, 2, 3), (12, 3, 1), (13, 0, 1)] {
        state(h, r, s)?.continues(&before)?;
    }
    for (h, r, s) in [(6, 0, 2), (14, 0, 2), (12, 2, 0), (12, 2, 4)] {
        assert!(state(h, r, s).is_err());
    }
    let mut changed = before.bytes.clone();
    changed.push(b'\n');
    fs::write(&file, changed)?;
    assert!(read()?.continues(&before).is_err());
    fs::write(&file, &before.bytes)?;
    let other = "02".repeat(20);
    fs::write(&owner, &other)?;
    assert!(read().is_err());
    assert!(sample(&file, &owner, &other, 7, 12)?.continues(&before).is_err());
    Ok(())
}
