package jwt

import (
	"encoding/hex"
	"errors"
	"fmt"
	"strings"

	"github.com/prysmaticlabs/prysm/v5/io/file"
)

// Taken from: https://github.com/prysmaticlabs/prysm/blob/v2.1.4/cmd/beacon-chain/execution/options.go#L43
// ParseSecretFromFile reads a hex-encoded JWT secret of at least 32 bytes from a file, in the format of
// https://github.com/ethereum/execution-apis/blob/main/src/engine/authentication.md.
// An empty path returns nil without an error.
func ParseSecretFromFile(jwtSecretFile string) ([]byte, error) {
	if jwtSecretFile == "" {
		return nil, nil
	}
	enc, err := file.ReadFileAsBytes(jwtSecretFile)
	if err != nil {
		return nil, err
	}
	strData := strings.TrimSpace(string(enc))
	if len(strData) == 0 {
		return nil, fmt.Errorf("provided JWT secret in file %s cannot be empty", jwtSecretFile)
	}
	secret, err := hex.DecodeString(strings.TrimPrefix(strData, "0x"))
	if err != nil {
		return nil, err
	}
	if len(secret) < 32 {
		return nil, errors.New("provided JWT secret should be a hex string of at least 32 bytes")
	}
	return secret, nil
}
