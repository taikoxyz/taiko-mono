//! One kind of per-height record: an immutable file per height in a directory of its own, pruned
//! below the checkpoint.

use std::{fs, io, path::PathBuf};

use super::{StoreError, io_err, sync_dir, write_atomic};

/// The staging file of an append; no height is named like it.
const TMP: &str = "tmp";

/// The files of one kind of per-height record.
#[derive(Clone, Debug)]
pub(crate) struct HeightLog {
    /// The directory holding the files, each named by its height.
    pub(super) dir: PathBuf,
    /// Whether an append is fsynced.
    pub(super) durable: bool,
    /// The error of an append meeting another body at its height.
    pub(super) conflict: fn(u64) -> StoreError,
}

impl HeightLog {
    /// Durably records `body` at `height`; an equal record is a no-op, another conflicts.
    pub(crate) fn append(&self, height: u64, body: &[u8]) -> Result<(), StoreError> {
        match self.read(height)? {
            Some(previous) if previous == body => return Ok(()),
            Some(_) => return Err((self.conflict)(height)),
            None => {}
        }
        if !self.dir.exists() {
            fs::create_dir_all(&self.dir).map_err(|e| io_err("create", &self.dir, e))?;
            if self.durable {
                sync_dir(self.dir.parent().expect("a kind lives in the store directory"))?;
            }
        }
        write_atomic(&self.dir, &height.to_string(), TMP, body, self.durable)
    }

    /// The body recorded for `height`, if any.
    pub(crate) fn read(&self, height: u64) -> Result<Option<Vec<u8>>, StoreError> {
        let path = self.dir.join(height.to_string());
        match fs::read(&path) {
            Ok(body) => Ok(Some(body)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(source) => Err(io_err("read", &path, source)),
        }
    }

    /// Deletes every record below `floor` and returns how many. No directory fsync: a deletion
    /// lost to a crash is redone by the next pruning.
    pub(crate) fn prune_below(&self, floor: u64) -> Result<usize, StoreError> {
        let entries = match fs::read_dir(&self.dir) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(0),
            Err(source) => return Err(io_err("list", &self.dir, source)),
        };
        let mut removed = 0;
        for entry in entries {
            let path = entry.map_err(|source| io_err("list", &self.dir, source))?.path();
            let height = path.file_name().and_then(|name| name.to_str()?.parse::<u64>().ok());
            if height.is_some_and(|height| height < floor) {
                fs::remove_file(&path).map_err(|source| io_err("remove", &path, source))?;
                removed += 1;
            }
        }
        Ok(removed)
    }
}

#[cfg(test)]
impl HeightLog {
    /// Deletes the record of `height` and returns its body.
    pub(crate) fn remove(&self, height: u64) -> Option<Vec<u8>> {
        let body = self.read(height).unwrap()?;
        fs::remove_file(self.dir.join(height.to_string())).unwrap();
        Some(body)
    }

    /// Replaces the record of `height`.
    pub(crate) fn replace(&self, height: u64, body: &[u8]) {
        assert!(self.remove(height).is_some(), "the record exists");
        self.append(height, body).unwrap();
    }
}
