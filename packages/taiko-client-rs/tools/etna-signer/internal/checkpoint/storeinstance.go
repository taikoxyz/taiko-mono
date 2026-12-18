package checkpoint

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
)

// StoreInstanceFile is the store instance ID file in a Comet home's data directory. Every path
// that creates or rebuilds the stores writes a fresh one; it is never copied (RECOV-8.2-2).
const StoreInstanceFile = "etna-store-instance"

// writeStoreInstance atomically writes a fresh instance ID, which makes the signer fence through
// its last signed height (RECOV-8.2-2).
func writeStoreInstance(data string) (string, error) {
	var id [16]byte
	if _, err := rand.Read(id[:]); err != nil {
		return "", err
	}
	value := hex.EncodeToString(id[:])
	temp, err := os.CreateTemp(data, "."+StoreInstanceFile+".*")
	if err != nil {
		return "", err
	}
	name := temp.Name()
	defer os.Remove(name)
	_, writeErr := temp.WriteString(value + "\n")
	if err = errors.Join(writeErr, temp.Chmod(0o600), temp.Sync(), temp.Close()); err != nil {
		return "", err
	}
	if err = os.Rename(name, filepath.Join(data, StoreInstanceFile)); err != nil {
		return "", err
	}
	return value, syncDir(data)
}
