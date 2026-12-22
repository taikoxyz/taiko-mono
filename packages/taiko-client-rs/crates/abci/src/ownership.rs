//! Single-owner locks on writer storage. A lock confers no signing authority.
//!
//! A lock is held until its open-file description closes, so a second writer waits for exit.

use std::{
    ffi::OsString,
    fs::{DirBuilder, File},
    os::unix::fs::DirBuilderExt,
    path::Path,
};

/// Another process owns the storage, or its lock cannot be opened.
#[derive(Debug, thiserror::Error)]
#[error("component ownership is busy; stop the other owner of this storage")]
pub struct OwnershipError;

/// The ownership of one storage directory, held for its lifetime.
pub struct ComponentLease {
    /// The locked file, never read: dropping it releases the ownership.
    _file: File,
}

impl ComponentLease {
    /// Creates `directory` (mode 0700) if it is missing, then takes its ownership. Fails while
    /// another live owner holds it, also through a symbolic link to it.
    pub fn standalone(directory: &Path) -> Result<Self, OwnershipError> {
        DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(directory)
            .map_err(|_| OwnershipError)?;
        // The lock file sits beside the resolved directory, so every path to it names one lock.
        let directory = directory.canonicalize().map_err(|_| OwnershipError)?;
        let mut name = OsString::from(".");
        name.push(directory.file_name().ok_or(OwnershipError)?);
        name.push(".etna-owner.lock");
        let file = File::options()
            .write(true)
            .create(true)
            .truncate(false)
            .open(directory.with_file_name(name))
            .map_err(|_| OwnershipError)?;
        file.try_lock().map_err(|_| OwnershipError)?;
        Ok(Self { _file: file })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // A concurrent fork briefly inherits CLOEXEC files until exec, hence the isolated helper.
    #[test]
    fn storage_has_one_live_owner_through_every_path_to_it() {
        if !crate::test_utils::in_own_process(
            module_path!(),
            "storage_has_one_live_owner_through_every_path_to_it",
        ) {
            return;
        }
        use std::os::unix::fs::{PermissionsExt, symlink};
        let root = tempfile::tempdir().unwrap();
        let directory = root.path().join("missing/app");
        let first = ComponentLease::standalone(&directory).unwrap();
        let mode = std::fs::metadata(&directory).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o700);
        let alias = root.path().join("alias");
        symlink(&directory, &alias).unwrap();
        for path in [&directory, &alias] {
            assert!(ComponentLease::standalone(path).is_err(), "{}", path.display());
        }
        assert!(ComponentLease::standalone(&root.path().join("other")).is_ok());
        drop(first);
        assert!(ComponentLease::standalone(&alias).is_ok());
    }
}
