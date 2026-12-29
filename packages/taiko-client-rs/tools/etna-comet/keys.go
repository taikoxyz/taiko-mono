package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/big"
	"os"
	"path/filepath"
	"strings"

	"github.com/cometbft/cometbft/crypto"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	cmtjson "github.com/cometbft/cometbft/libs/json"
	"github.com/cometbft/cometbft/privval"
	"golang.org/x/crypto/sha3"
)

// publicIdentity is the public-only bootstrap output; all bytes use 0x hex.
type publicIdentity struct {
	PublicKey string `json:"publicKey"`
	Address   string `json:"address"`
}

const (
	kmsPrefix = "gcpkms://"
	keyUsage  = "a FilePV key file or " + kmsPrefix +
		"projects/<p>/locations/<l>/keyRings/<r>/cryptoKeys/<k>/cryptoKeyVersions/<n>"
)

func loadKey(ref string) (crypto.PrivKey, error) {
	if name, ok := strings.CutPrefix(ref, kmsPrefix); ok {
		return loadKMSKey(name)
	}
	return loadNativeKey(ref)
}

// loadNativeKey decodes a stock FilePV key and refuses inconsistent public metadata.
func loadNativeKey(path string) (secp256k1eth.PrivKey, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var key privval.FilePVKey
	if err = cmtjson.Unmarshal(raw, &key); err != nil {
		return nil, fmt.Errorf("invalid FilePV key: %w", err)
	}
	native, ok := key.PrivKey.(secp256k1eth.PrivKey)
	if !ok {
		return nil, errors.New("Etna consensus requires a secp256k1eth FilePV key")
	}
	pub := native.PubKey()
	if key.PubKey == nil || !pub.Equals(key.PubKey) || !bytes.Equal(pub.Address(), key.Address) {
		return nil, errors.New("inconsistent FilePV public key/address")
	}
	return native, nil
}

// keygen exclusively creates a new FilePV key, never via stock Save, which replaces files.
func keygen(args []string, out io.Writer) error {
	flags := flag.NewFlagSet("keygen", flag.ContinueOnError)
	keyPath := flags.String("priv-key", "", "new FilePV private key path (must not exist)")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *keyPath == "" || flags.NArg() != 0 {
		return errors.New("keygen requires --priv-key only")
	}
	pv := privval.NewFilePV(secp256k1eth.GenPrivKey(), *keyPath, "")
	keyBytes, err := cmtjson.MarshalIndent(pv.Key, "", "  ")
	if err != nil {
		return err
	}
	if err = createFile(*keyPath, keyBytes); err != nil {
		return err
	}
	return printIdentity(out, pv.Key.PubKey)
}

func pubkey(args []string, out io.Writer) error {
	flags := flag.NewFlagSet("pubkey", flag.ContinueOnError)
	ref := flags.String("priv-key", "", "existing consensus key: "+keyUsage)
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *ref == "" || flags.NArg() != 0 {
		return errors.New("pubkey requires --priv-key only")
	}
	key, err := loadKey(*ref)
	if err != nil {
		return err
	}
	return printIdentity(out, key.PubKey())
}

func printIdentity(out io.Writer, key crypto.PubKey) error {
	return json.NewEncoder(out).Encode(publicIdentity{"0x" + hex.EncodeToString(key.Bytes()), "0x" + hex.EncodeToString(key.Address())})
}

func createFile(path string, content []byte) (err error) {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return fmt.Errorf("create a new file: %w", err)
	}
	defer func() {
		if closeErr := file.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			os.Remove(path)
		}
	}()
	if _, err = file.Write(content); err != nil {
		return err
	}
	if err = file.Sync(); err != nil {
		return err
	}
	directory, err := os.Open(filepath.Dir(path))
	if err != nil {
		return err
	}
	return errors.Join(directory.Sync(), directory.Close())
}

func initState(args []string) error {
	flags := flag.NewFlagSet("init-state", flag.ContinueOnError)
	states := flags.String("sign-state-dir", "", "existing directory of the key's signing states")
	chain := flags.String("chain-id", "", "chain_id of the genesis document")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *states == "" || *chain == "" || filepath.Base(*chain) != *chain || flags.NArg() != 0 {
		return errors.New("init-state requires --sign-state-dir and --chain-id")
	}
	content, err := cmtjson.MarshalIndent(privval.FilePVLastSignState{}, "", "  ")
	if err != nil {
		return err
	}
	return createFile(statePath(*states, *chain), content)
}

// keccak returns the Ethereum legacy Keccak-256 hash, not FIPS SHA3-256.
func keccak(data []byte) []byte {
	h := sha3.NewLegacyKeccak256()
	_, _ = h.Write(data)
	return h.Sum(nil)
}

// addressWord ABI-encodes a 20-byte Ethereum address in one 32-byte word.
func addressWord(address string) ([]byte, error) {
	if len(address) != 42 || !strings.HasPrefix(address, "0x") {
		return nil, errors.New("address must be 0x-prefixed 20-byte hex")
	}
	raw, err := hex.DecodeString(address[2:])
	if err != nil {
		return nil, errors.New("address must be 0x-prefixed 20-byte hex")
	}
	return append(make([]byte, 12), raw...), nil
}

// registrationPreimage returns the EIP-712 preimage that must match EtnaStaking's
// registerDigest; stock Sign hashes it exactly once.
func registrationPreimage(owner, staking, chain string) ([]byte, error) {
	ownerWord, err := addressWord(owner)
	if err != nil {
		return nil, fmt.Errorf("owner: %w", err)
	}
	stakingWord, err := addressWord(staking)
	if err != nil {
		return nil, fmt.Errorf("staking: %w", err)
	}
	if chain == "" || strings.IndexFunc(chain, func(c rune) bool { return c < '0' || c > '9' }) != -1 {
		return nil, errors.New("L2 chain ID must be a decimal uint256")
	}
	id, ok := new(big.Int).SetString(chain, 10)
	if !ok || id.Sign() < 0 || id.BitLen() > 256 {
		return nil, errors.New("L2 chain ID must be a decimal uint256")
	}
	domain := append(keccak([]byte("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)")), keccak([]byte("EtnaStaking"))...)
	domain = append(domain, keccak([]byte("1"))...)
	domain = append(domain, id.FillBytes(make([]byte, 32))...)
	domain = append(domain, stakingWord...)
	structure := append(keccak([]byte("Register(address owner)")), ownerWord...)
	preimage := append([]byte{0x19, 0x01}, keccak(domain)...)
	return append(preimage, keccak(structure)...), nil
}

func pop(args []string, out io.Writer) error {
	flags := flag.NewFlagSet("pop", flag.ContinueOnError)
	ref := flags.String("priv-key", "", "existing consensus key: "+keyUsage)
	owner := flags.String("owner", "", "registration owner's Ethereum address")
	staking := flags.String("staking", "", "L2 EtnaStaking proxy address")
	chain := flags.String("l2-chain-id", "", "decimal L2 chain ID (uint256)")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *ref == "" || flags.NArg() != 0 {
		return errors.New("pop requires --priv-key, --owner, --staking and --l2-chain-id")
	}
	preimage, err := registrationPreimage(*owner, *staking, *chain)
	if err != nil {
		return err
	}
	key, err := loadKey(*ref)
	if err != nil {
		return err
	}
	signature, err := key.Sign(preimage)
	if err != nil {
		return err
	}
	result := struct {
		PublicKey string `json:"publicKey"`
		Signature string `json:"signature"`
	}{"0x" + hex.EncodeToString(key.PubKey().Bytes()), "0x" + hex.EncodeToString(signature)}
	return json.NewEncoder(out).Encode(result)
}
