//! Single-owner locks on writer storage. A lock confers no signing authority.
//!
//! A lock is held until its open-file description closes, so a second writer waits for exit.

use std::{
    ffi::OsString,
    fs::{DirBuilder, File, TryLockError},
    io,
    os::unix::fs::DirBuilderExt,
    path::{Path, PathBuf},
};

/// Why a directory's ownership was not taken.
#[derive(Debug, thiserror::Error)]
pub enum OwnershipError {
    /// Another live process holds it.
    #[error("component ownership is busy; stop the other owner of {0}")]
    Busy(PathBuf),
    /// Its lock file cannot be created or opened.
    #[error("cannot open the ownership lock of {0}: {1}")]
    Lock(PathBuf, io::Error),
}

/// The ownership of one storage directory, held for its lifetime.
pub struct ComponentLease {
    /// The locked file, never read: dropping it releases the ownership.
    _file: File,
}

impl ComponentLease {
    /// Creates `directory` (mode 0700) if it is missing, then takes its ownership. Fails while
    /// another live owner holds it, also through a symbolic link to it.
    pub fn standalone(directory: &Path) -> Result<Self, OwnershipError> {
        let file = lock_file(directory)
            .map_err(|error| OwnershipError::Lock(directory.to_owned(), error))?;
        match file.try_lock() {
            Ok(()) => Ok(Self { _file: file }),
            Err(TryLockError::WouldBlock) => Err(OwnershipError::Busy(directory.to_owned())),
            Err(TryLockError::Error(error)) => {
                Err(OwnershipError::Lock(directory.to_owned(), error))
            }
        }
    }
}

/// Opens the lock file, which sits beside the resolved directory, so every path to it names one
/// lock.
fn lock_file(directory: &Path) -> io::Result<File> {
    DirBuilder::new().recursive(true).mode(0o700).create(directory)?;
    let directory = directory.canonicalize()?;
    let mut name = OsString::from(".");
    name.push(directory.file_name().ok_or(io::ErrorKind::InvalidInput)?);
    name.push(".etna-owner.lock");
    File::options().write(true).create(true).truncate(false).open(directory.with_file_name(name))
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
            let busy = ComponentLease::standalone(path);
            assert!(matches!(busy, Err(OwnershipError::Busy(_))), "{}", path.display());
        }
        std::fs::write(root.path().join("file"), []).unwrap();
        let unusable = ComponentLease::standalone(&root.path().join("file/app"));
        assert!(matches!(unusable, Err(OwnershipError::Lock(..))), "not reported as busy");
        assert!(ComponentLease::standalone(&root.path().join("other")).is_ok());
        drop(first);
        assert!(ComponentLease::standalone(&alias).is_ok());
    }
}
