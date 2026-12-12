package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

// fenceSuffix names a chain's fence beside its HRS state, never in the app store or Comet home.
const fenceSuffix = ".uncertain"

// fencePath is the fence of the HRS state at state.
func fencePath(state string) string { return state + fenceSuffix }

// inflightSuffix names the marker a signing step keeps beside its state while syncing it.
const inflightSuffix = ".inflight"

// inflightPath is the inflight marker of the HRS state at state.
func inflightPath(state string) string { return state + inflightSuffix }

// markInflight durably records the current boot ID before a signing step changes its state. On
// this boot the page cache can show a state whose failed fsync was already reported and cleared;
// a reboot drops that cache, so only this boot's marker matters (RECOV-8.2-3, SYNC-9-13). This
// holds only where the signer shares the host kernel (runc), not in a sandboxed runtime.
// errInflightWrite means nothing was fsynced and the HRS is unchanged; any other error is a
// failed fsync.
func markInflight(path string, syncFile func(*os.File) error, syncDir func(string) error) error {
	boot := bootID()
	if boot == "" {
		return fmt.Errorf("%w %s: the kernel boot ID is unreadable", errInflightWrite, path)
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return fmt.Errorf("%w %s: %w", errInflightWrite, path, err)
	}
	if _, err = f.WriteString(boot + "\n"); err != nil {
		f.Close()
		return fmt.Errorf("%w %s: %w", errInflightWrite, path, err)
	}
	err = syncFile(f)
	if err = errors.Join(err, f.Close()); err == nil {
		err = syncDir(filepath.Dir(path))
	}
	if err != nil {
		return fmt.Errorf("inflight marker %s: fsync: %w", path, err)
	}
	return nil
}

// errInflightWrite is an inflight marker that could not be created or written.
var errInflightWrite = errors.New("inflight marker not written")

// refuseInflight refuses a marker naming this boot: the signer died mid-sync, so the latest HRS
// is uncertain. Any other content (partial, or another boot's) predates a state write or a
// reboot and is removed. A non-regular or oversize inode refuses.
func refuseInflight(path string) error {
	current := bootID()
	if current == "" {
		return fmt.Errorf("inflight marker %s: the kernel boot ID is unreadable", path)
	}
	info, err := os.Lstat(path)
	switch {
	case os.IsNotExist(err):
		return nil
	case err != nil:
	case !info.Mode().IsRegular() || info.Size() > 128:
		err = fmt.Errorf("not a regular file of at most 128 bytes: %v, %d bytes", info.Mode(), info.Size())
	default:
		var raw []byte
		if raw, err = os.ReadFile(path); err == nil {
			if strings.TrimSpace(string(raw)) != current {
				if err = os.Remove(path); err != nil {
					return fmt.Errorf("stale inflight marker %s: %w", path, err)
				}
				return nil
			}
			err = fmt.Errorf("it names this boot %s", current)
		}
	}
	return fmt.Errorf("%w: inflight marker %s: a signing step was synchronizing its state on this boot when the signer stopped, and that fsync may have failed; inspect the kernel log and the signer's stderr (%v)", errSigningStateUnsafe, path, err)
}

// unsafeMarkerSuffix names the supervisor's signer-unsafe marker, kept beside the domains log so
// the evidence survives a fresh app store.
const unsafeMarkerSuffix = ".signer-unsafe"

// unsafeMarkerPath is chain's signer-unsafe marker in the directory of the domains log at log.
func unsafeMarkerPath(log, chain string) string {
	return filepath.Join(filepath.Dir(log), chain+unsafeMarkerSuffix)
}

// refuseFence refuses any inode at path; absence must be positively established.
func refuseFence(path string) error {
	return refuseEvidence(path, "signer fence")
}

// refuseUnsafeMarker refuses the supervisor's signer-unsafe marker like a fence (RECOV-8.2-3).
func refuseUnsafeMarker(path string) error {
	return refuseEvidence(path, "signer-unsafe marker")
}

// refuseEvidence is errSigningStateUnsafe unless Lstat establishes that nothing exists at path.
func refuseEvidence(path, what string) error {
	if _, err := os.Lstat(path); !os.IsNotExist(err) {
		return fmt.Errorf("%w: inspect retained %s %s (%v)", errSigningStateUnsafe, what, path, err)
	}
	return nil
}

// writeFence records a failed fsync so a restarted signer refuses the uncertain HRS
// (RECOV-8.2-3). An existing inode is already a fence; the exit 3 still latches the supervisor
// even when this record's own fsync fails.
func writeFence(path string, cause error) error {
	record, err := json.Marshal(map[string]any{"schema": 1, "operation": "FilePV signing", "state": strings.TrimSuffix(path, fenceSuffix), "error": cause.Error()})
	if err != nil {
		return fmt.Errorf("signer fence %s: %w", path, err)
	}
	var errs []error
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	switch {
	case err == nil:
		_, err = f.Write(append(record, '\n'))
		errs = append(errs, err, f.Sync(), f.Close())
	case !errors.Is(err, fs.ErrExist):
		return fmt.Errorf("signer fence %s: %w", path, err)
	}
	if err = errors.Join(append(errs, syncDirectory(filepath.Dir(path)))...); err != nil {
		return fmt.Errorf("signer fence %s: %w", path, err)
	}
	return nil
}
