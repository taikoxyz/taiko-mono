package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/cometbft/cometbft/crypto"
)

// The domains log lists every chain_id whose HRS state was ever initialized for this key. It
// lives on another volume than the states, so a logged chain without its state is lost signing
// state, never a fresh start (RECOV-8.2-1/3).
const domainsLogHeader = "etna-signer-domains-v1"

// errSigningStateUnsafe marks signing state that is lost or uncertain. The supervisor latches the
// exit; deleting or recreating state never restores service (RECOV-8.2-3).
var errSigningStateUnsafe = errors.New("signing state lost or uncertain (RECOV-8.2-3)")

// exitSigningStateUnsafe is the exit status for errSigningStateUnsafe; other errors exit 1.
const exitSigningStateUnsafe = 3

// unsafeState wraps a refusal of the signing state as errSigningStateUnsafe.
func unsafeState(format string, args ...any) error {
	return fmt.Errorf("%w: %s", errSigningStateUnsafe, fmt.Sprintf(format, args...))
}

// maxDomainsLog bounds the log a signer reads.
const maxDomainsLog = 1 << 20

// maxChainIDLen is stock CometBFT's types.MaxChainIDLen.
const maxChainIDLen = 50

// validChainID accepts the stock length and the Etna `etna-<base64url>` charset, so a chain ID
// is always one log line and one file name (START-10-15).
func validChainID(c string) error {
	if len(c) == 0 || len(c) > maxChainIDLen {
		return fmt.Errorf("chain ID must have 1 to %d characters", maxChainIDLen)
	}
	for _, r := range c {
		if !(r >= 'A' && r <= 'Z' || r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '_' || r == '-') {
			return errors.New("chain ID must match [A-Za-z0-9_-]")
		}
	}
	return nil
}

// syncDirectory makes a created, renamed or removed directory entry durable.
func syncDirectory(path string) error {
	f, e := os.Open(path)
	if e != nil {
		return e
	}
	defer f.Close()
	return f.Sync()
}

// syncDomainsLog fsyncs the domains log and its directory; tests replace it.
var syncDomainsLog = func(f *os.File) error {
	if err := f.Sync(); err != nil {
		return err
	}
	return syncDirectory(filepath.Dir(f.Name()))
}

// ownerLock takes a nonblocking exclusive flock on a single-link lock file (RECOV-8.2-2).
func ownerLock(path string) (*os.File, error) {
	f, e := os.OpenFile(path, os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if e != nil {
		return nil, e
	}
	if e = singleLinkState(path); e == nil {
		e = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
	}
	if e != nil {
		f.Close()
		return nil, fmt.Errorf("another signer owns signing authority: %w", e)
	}
	return f, nil
}

// readSignerState reads chain's state from its canonical single-link path and authenticates it.
func readSignerState(path, chain string, pub crypto.PubKey) (signerState, error) {
	canonical, e := existingFile(path)
	if e != nil {
		return signerState{}, e
	}
	if canonical != path {
		return signerState{}, errors.New("signer state must be canonical")
	}
	if e = singleLinkState(path); e != nil {
		return signerState{}, e
	}
	raw, e := os.ReadFile(path)
	if e != nil {
		return signerState{}, e
	}
	return parseSignerState(raw, chain, pub)
}

// initDomainsLog durably creates the log with only its header; it never replaces a path.
func initDomainsLog(path string) (err error) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer func() {
		if closeErr := f.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			// Only the file created here, holding no chain, is removed.
			err = errors.Join(err, os.Remove(path))
		}
	}()
	if err = f.Chmod(0600); err != nil {
		return err
	}
	if _, err = f.Write([]byte(domainsLogHeader + "\n")); err != nil {
		return err
	}
	if err = f.Sync(); err != nil {
		return err
	}
	return syncDirectory(filepath.Dir(path))
}

// readDomainsLog returns the logged chains; a torn final line is malformed.
func readDomainsLog(f *os.File) (map[string]bool, error) {
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errors.New("domains log must be a regular file")
	}
	raw, err := io.ReadAll(io.NewSectionReader(f, 0, maxDomainsLog+1))
	if err != nil {
		return nil, err
	}
	if len(raw) > maxDomainsLog {
		return nil, errors.New("domains log exceeds 1 MiB")
	}
	body, ok := bytes.CutPrefix(raw, []byte(domainsLogHeader+"\n"))
	if !ok {
		return nil, errors.New("domains log has no etna-signer-domains-v1 header")
	}
	if len(body) > 0 && body[len(body)-1] != '\n' {
		return nil, errors.New("domains log ends in a torn line")
	}
	logged := map[string]bool{}
	if len(body) == 0 {
		return logged, nil
	}
	for _, line := range strings.Split(string(body[:len(body)-1]), "\n") {
		if line == "" {
			return nil, errors.New("blank domains log line")
		}
		if err := validChainID(line); err != nil {
			return nil, fmt.Errorf("invalid domains log line: %w", err)
		}
		if logged[line] {
			return nil, fmt.Errorf("duplicate domains log line %s", line)
		}
		logged[line] = true
	}
	return logged, nil
}

// statePlacement keeps the domains log outside the state directory, so a lost state volume cannot
// also take the evidence of its chains.
func statePlacement(chain, state, log string) error {
	if err := validChainID(chain); err != nil {
		return err
	}
	if filepath.Base(state) != chain+".json" {
		return fmt.Errorf("signing state must be named %s.json", chain)
	}
	stateDir, err := filepath.Abs(filepath.Dir(state))
	if err != nil {
		return err
	}
	logDir, err := filepath.Abs(filepath.Dir(log))
	if err != nil {
		return err
	}
	if stateDir == logDir {
		return errors.New("domains log must be outside the signing state directory")
	}
	// Directory aliases resolve to the same canonical directory.
	stateCanonical, stateErr := filepath.EvalSymlinks(stateDir)
	logCanonical, logErr := filepath.EvalSymlinks(logDir)
	if stateErr == nil && logErr == nil && stateCanonical == logCanonical {
		return errors.New("domains log must be outside the signing state directory")
	}
	return nil
}

// initState durably creates chain's zero HRS, then logs the chain, under the key's owner lock and
// the log's exclusive lock. A logged chain or an existing state is refused, so an HRS is never
// reset (RECOV-8.2-1). A crash between the two leaves an unlogged zero state that serve refuses.
func initState(chain, key, state, log string) error {
	if err := statePlacement(chain, state, log); err != nil {
		return err
	}
	key, err := existingFile(key)
	if err != nil {
		return fmt.Errorf("existing signing key: %w", err)
	}
	if err = singleLinkState(key); err != nil {
		return err
	}
	if _, err = loadNativeKey(key); err != nil {
		return err
	}
	keyLock, err := ownerLock(key + ".lock")
	if err != nil {
		return err
	}
	defer keyLock.Close()
	journal, err := os.OpenFile(log, os.O_RDWR|os.O_APPEND|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return fmt.Errorf("domains log: %w", err)
	}
	defer journal.Close()
	if err = syscall.Flock(int(journal.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return fmt.Errorf("another signer owns the domains log: %w", err)
	}
	logged, err := readDomainsLog(journal)
	if err != nil {
		return fmt.Errorf("domains log: %w", err)
	}
	if logged[chain] {
		return fmt.Errorf("chain %s is already initialized; its HRS is never reset", chain)
	}
	if err = createZeroState(chain, state); err != nil {
		return fmt.Errorf("new signing state: %w", err)
	}
	// One write: a crash leaves at worst a torn line, which serve refuses.
	if _, err = journal.Write([]byte(chain + "\n")); err != nil {
		return fmt.Errorf("append %s to the domains log: %w", chain, err)
	}
	if err = journal.Sync(); err != nil {
		return fmt.Errorf("domains log: %w", err)
	}
	return syncDirectory(filepath.Dir(log))
}

// createZeroState durably creates chain's unsigned state. A failed write removes the file, which
// is unlogged, so nothing has signed with it.
func createZeroState(chain, state string) (err error) {
	f, err := os.OpenFile(state, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	defer func() {
		if closeErr := f.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			err = errors.Join(err, os.Remove(state))
		}
	}()
	if _, err = f.Write(zeroStateBytes(chain)); err != nil {
		return err
	}
	if err = f.Sync(); err != nil {
		return err
	}
	return syncDirectory(filepath.Dir(state))
}

// openSigningState opens chain's HRS for serving. A refusal of the state itself is
// errSigningStateUnsafe: nothing is created or reset (RECOV-8.2-1..3). The caller holds the locks
// until release while serving (RECOV-8.2-2).
func openSigningState(chain, key, state, log string) (_ *guardedPV, release func(), err error) {
	if err = statePlacement(chain, state, log); err != nil {
		return nil, nil, err
	}
	var locks []*os.File
	unlock := func() {
		for i := len(locks) - 1; i >= 0; i-- {
			locks[i].Close()
		}
	}
	defer func() {
		if err != nil {
			unlock()
		}
	}()
	// Key ownership prevents two state paths, or two hosts sharing a volume, using one key.
	canonicalKey, err := existingFile(key)
	if err != nil {
		return nil, nil, fmt.Errorf("existing signing file %s: %w", key, err)
	}
	key = canonicalKey
	if err = singleLinkState(key); err != nil {
		return nil, nil, err
	}
	native, err := loadNativeKey(key)
	if err != nil {
		return nil, nil, err
	}
	keyLock, err := ownerLock(key + ".lock")
	if err != nil {
		return nil, nil, err
	}
	locks = append(locks, keyLock)
	journal, err := os.OpenFile(log, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, nil, unsafeState("domains log %s: %v", log, err)
	}
	locks = append(locks, journal)
	if err = syscall.Flock(int(journal.Fd()), syscall.LOCK_SH|syscall.LOCK_NB); err != nil {
		return nil, nil, fmt.Errorf("another signer owns the domains log: %w", err)
	}
	logged, err := readDomainsLog(journal)
	if err != nil {
		return nil, nil, unsafeState("domains log %s: %v", log, err)
	}
	// An init-state killed before its fsync leaves a line a host crash can lose; make the log as
	// read durable before any signature depends on it (RECOV-8.2-3).
	if err = syncDomainsLog(journal); err != nil {
		return nil, nil, unsafeState("domains log %s: fsync: %v", log, err)
	}
	if !logged[chain] {
		return nil, nil, unsafeState("chain %s is not initialized in domains log %s; a state that init-state did not log is never used", chain, log)
	}
	canonical, err := existingFile(state)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil, unsafeState("signing state %s of logged chain %s is missing: %v", state, chain, err)
	}
	if err != nil {
		return nil, nil, unsafeState("signing state %s: %v", state, err)
	}
	// An alias must resolve to this chain's own state, never another chain's.
	if filepath.Base(canonical) != chain+".json" {
		return nil, nil, unsafeState("signing state %s resolves to %s, not %s.json", state, canonical, chain)
	}
	if err = singleLinkState(canonical); err != nil {
		return nil, nil, unsafeState("signing state %s: %v", canonical, err)
	}
	stateLock, err := ownerLock(canonical + ".lock")
	if err != nil {
		return nil, nil, err
	}
	locks = append(locks, stateLock)
	if err = refuseFence(fencePath(canonical)); err != nil {
		return nil, nil, err
	}
	if err = refuseInflight(inflightPath(canonical)); err != nil {
		return nil, nil, err
	}
	// The supervisor's marker for a forced kill or an unsafe exit outlives a fresh app store.
	if err = refuseUnsafeMarker(unsafeMarkerPath(log, chain)); err != nil {
		return nil, nil, err
	}
	if err = removeStaleTemporaries(canonical); err != nil {
		return nil, nil, err
	}
	loaded, err := readSignerState(canonical, chain, native.PubKey())
	if err != nil {
		return nil, nil, unsafeState("signer state %s: %v", canonical, err)
	}
	return newGuardedPV(native, chain, canonical, loaded), unlock, nil
}

// removeStaleTemporaries removes temporaries of state writes a crash interrupted before rename.
// The caller holds the owner lock, so no write is in progress.
func removeStaleTemporaries(state string) error {
	matches, err := filepath.Glob(state + ".tmp-*")
	if err != nil {
		return err
	}
	for _, match := range matches {
		if info, err := os.Lstat(match); err != nil || !info.Mode().IsRegular() {
			return fmt.Errorf("unexpected inode at signer state temporary %s", match)
		}
		if err = os.Remove(match); err != nil {
			return fmt.Errorf("stale signer state temporary %s: %w", match, err)
		}
	}
	return nil
}

// initDomainsLogCommand is `etna-signer init-domains-log --domains-log L`, run once per key.
func initDomainsLogCommand(args []string) error {
	flags := flag.NewFlagSet("init-domains-log", flag.ContinueOnError)
	log := flags.String("domains-log", "", "new domains log path (must not exist), on another volume than the signing state")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *log == "" || flags.NArg() != 0 {
		return errors.New("init-domains-log requires --domains-log only")
	}
	return initDomainsLog(*log)
}

// initStateCommand is `etna-signer init-state`, run once per chain_id with the signer stopped.
func initStateCommand(args []string) error {
	flags := flag.NewFlagSet("init-state", flag.ContinueOnError)
	chain := flags.String("chain-id", "", "full Comet chain ID of the new signing domain")
	key := flags.String("priv-key", "", "existing registered or fallback FilePV key")
	state := flags.String("priv-state", "", "new <state-dir>/<chain-id>.json (must not exist)")
	log := flags.String("domains-log", "", "existing domains log")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *chain == "" || *key == "" || *state == "" || *log == "" || flags.NArg() != 0 {
		return errors.New("init-state requires --chain-id, --priv-key, --priv-state and --domains-log")
	}
	return initState(*chain, *key, *state, *log)
}
