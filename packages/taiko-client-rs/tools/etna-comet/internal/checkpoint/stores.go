package checkpoint

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
)

func syncDir(path string) (err error) {
	f, e := os.Open(path)
	if e != nil {
		return e
	}
	defer func() { err = errors.Join(err, f.Close()) }()
	return f.Sync()
}

// syncStockTree fsyncs a closed tree, children before their directory, and refuses links and
// other unexpected inodes rather than follow an alias outside the fresh home.
func syncStockTree(path string) (err error) {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !info.IsDir() && (!info.Mode().IsRegular() || info.Sys().(*syscall.Stat_t).Nlink != 1) {
		return fmt.Errorf("unexpected inode in private stock staging: %s", path)
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, f.Close()) }()
	opened, err := f.Stat()
	if err != nil {
		return err
	}
	if !os.SameFile(info, opened) {
		return errors.New("stock staging inode changed during sync")
	}
	if info.IsDir() {
		names, err := f.Readdirnames(-1)
		if err != nil {
			return err
		}
		for _, name := range names {
			if err := syncStockTree(filepath.Join(path, name)); err != nil {
				return err
			}
		}
	}
	return f.Sync()
}

// seenCommitKey is the pinned stock seen-commit key of store/store.go.
func seenCommitKey(height int64) []byte { return []byte(fmt.Sprintf("SC:%d", height)) }
