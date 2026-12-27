package main

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cometbft/cometbft/crypto/ed25519"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/privval"
	"github.com/decred/dcrd/dcrec/secp256k1/v4"
)

func commandJSON(t *testing.T, command func([]string, io.Writer) error, args ...string) map[string]string {
	t.Helper()
	var out bytes.Buffer
	if err := command(args, &out); err != nil {
		t.Fatal(err)
	}
	var result map[string]string
	if err := json.Unmarshal(out.Bytes(), &result); err != nil {
		t.Fatalf("non-JSON output: %s", out.Bytes())
	}
	return result
}

func TestKeygenWritesOnlyKey(t *testing.T) {
	dir := t.TempDir()
	key := filepath.Join(dir, "key.json")
	out := commandJSON(t, keygen, "--priv-key", key)
	native, err := loadNativeKey(key)
	if err != nil || len(native.PubKey().Bytes()) != 33 {
		t.Fatalf("bootstrap did not create a stock native key: %v", err)
	}
	if len(out) != 2 || out["publicKey"] != "0x"+hex.EncodeToString(native.PubKey().Bytes()) || out["address"] != "0x"+hex.EncodeToString(native.PubKey().Address()) {
		t.Fatalf("unexpected public output: %v", out)
	}
	if info, err := os.Stat(key); err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("key permissions: %v %v", info, err)
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 1 {
		t.Fatalf("keygen wrote more than the key: %v", entries)
	}
	for _, which := range []string{"existing", "symlink"} {
		t.Run(which, func(t *testing.T) {
			dir := t.TempDir()
			k := filepath.Join(dir, "key")
			sentinel := []byte("must survive")
			if which == "existing" {
				os.WriteFile(k, sentinel, 0600)
			} else {
				os.Symlink(filepath.Join(dir, "absent"), k)
			}
			if err := keygen([]string{"--priv-key", k}, io.Discard); err == nil {
				t.Fatal("existing/alias output accepted")
			}
			if b, err := os.ReadFile(k); err == nil && !bytes.Equal(b, sentinel) {
				t.Fatal("exclusive failure replaced existing output")
			}
			if _, err := os.Lstat(filepath.Join(dir, "absent")); !os.IsNotExist(err) {
				t.Fatal("keygen followed the symlink")
			}
		})
	}
}

func fromHex(t *testing.T, s string) []byte {
	t.Helper()
	b, err := hex.DecodeString(strings.TrimPrefix(s, "0x"))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// The signatures are the shared Etna registration vectors the contracts check too.
func TestPopUsesTheL2StakingDomain(t *testing.T) {
	raw, err := os.ReadFile("../../../../testdata/etna_vectors/vectors.json")
	if err != nil {
		t.Fatal(err)
	}
	var vectors struct {
		Keys []struct {
			PrivateKey string `json:"private_key"`
			PublicKey  string `json:"public_key"`
		} `json:"keys"`
		Register []struct {
			Name      string `json:"name"`
			Chain     string `json:"l2_chain_id"`
			Staking   string `json:"staking"`
			Owner     string `json:"owner"`
			Key       string `json:"key"`
			Signature string `json:"pop_sig"`
		} `json:"register_digests"`
	}
	if err = json.Unmarshal(raw, &vectors); err != nil {
		t.Fatal(err)
	}
	names := map[string]bool{}
	for _, v := range vectors.Register {
		names[v.Name] = true
	}
	// The second key's X has a leading zero byte.
	for _, name := range []string{"a2_owner_aa", "a2_owner_bb", "leading_zero_x_owner_aa"} {
		if !names[name] {
			t.Fatalf("missing registration vector %s", name)
		}
	}
	for _, v := range vectors.Register {
		t.Run(v.Name, func(t *testing.T) {
			var private string
			for _, k := range vectors.Keys {
				if k.PublicKey == v.Key {
					private = k.PrivateKey
				}
			}
			if private == "" {
				t.Fatal("missing vector key")
			}
			key := filepath.Join(t.TempDir(), "key")
			secret := new(big.Int).SetBytes(fromHex(t, private)).FillBytes(make([]byte, 32))
			privval.NewFilePV(secp256k1eth.PrivKey(secret), key, "").Key.Save()
			got := commandJSON(t, pop, "--priv-key", key, "--owner", v.Owner, "--staking", v.Staking, "--l2-chain-id", v.Chain)
			if len(got) != 2 || got["publicKey"] != v.Key || got["signature"] != v.Signature {
				t.Fatalf("PoP mismatch: %v", got)
			}
		})
	}
}

func TestPopRejectsInvalidInputs(t *testing.T) {
	key := newKey(t)
	base := []string{"--priv-key", key, "--owner", "0x" + strings.Repeat("a", 40), "--staking", "0x" + strings.Repeat("2", 40), "--l2-chain-id", "1"}
	commandJSON(t, pop, base...)
	for _, c := range []struct {
		index int
		value string
	}{{1, "/absent-key"}, {3, "0x1234"}, {3, "0x" + strings.Repeat("z", 40)}, {5, ""}, {7, "-1"}, {7, "1.5"}, {7, new(big.Int).Lsh(big.NewInt(1), 256).String()}, {7, "0x1"}} {
		args := append([]string(nil), base...)
		args[c.index] = c.value
		if err := pop(args, io.Discard); err == nil {
			t.Fatalf("invalid PoP input accepted: %v", args)
		}
	}
}

func newKey(t *testing.T) string {
	t.Helper()
	key := filepath.Join(t.TempDir(), "key.json")
	commandJSON(t, keygen, "--priv-key", key)
	return key
}

func TestKeyLoaderRejectsEd25519(t *testing.T) {
	key := filepath.Join(t.TempDir(), "key.json")
	privval.NewFilePV(ed25519.GenPrivKey(), key, "").Key.Save()
	if _, err := loadNativeKey(key); err == nil || !strings.Contains(err.Error(), "secp256k1eth") {
		t.Fatalf("an ed25519 consensus key was accepted: %v", err)
	}
}

func TestNativeKeyLoaderRejectsMalformedStockKeys(t *testing.T) {
	key := newKey(t)
	original, err := os.ReadFile(key)
	if err != nil {
		t.Fatal(err)
	}
	for _, which := range []string{"zero", "order", "short", "off_curve", "wrong_public_key", "wrong_address"} {
		t.Run(which, func(t *testing.T) {
			var raw map[string]any
			if err := json.Unmarshal(original, &raw); err != nil {
				t.Fatal(err)
			}
			switch which {
			case "zero":
				raw["priv_key"].(map[string]any)["value"] = base64.StdEncoding.EncodeToString(make([]byte, 32))
			case "order":
				raw["priv_key"].(map[string]any)["value"] = base64.StdEncoding.EncodeToString(secp256k1.Params().N.Bytes())
			case "short":
				raw["priv_key"].(map[string]any)["value"] = base64.StdEncoding.EncodeToString([]byte{1})
			case "off_curve":
				raw["pub_key"].(map[string]any)["value"] = base64.StdEncoding.EncodeToString(append([]byte{2}, bytes.Repeat([]byte{255}, 32)...))
			case "wrong_public_key":
				priv := make(secp256k1eth.PrivKey, 32)
				priv[31] = 1
				raw["pub_key"].(map[string]any)["value"] = base64.StdEncoding.EncodeToString(priv.PubKey().Bytes())
			case "wrong_address":
				raw["address"] = strings.Repeat("0", 40)
			}
			encoded, err := json.Marshal(raw)
			if err != nil {
				t.Fatal(err)
			}
			if err = os.WriteFile(key, encoded, 0600); err != nil {
				t.Fatal(err)
			}
			if _, err = loadNativeKey(key); err == nil {
				t.Fatal("malformed/mismatched stock identity accepted")
			}
		})
	}
}

func TestRegistrationPreimagePreservesFullUint256ChainID(t *testing.T) {
	// Independently derived with cast.
	msg, err := registrationPreimage("0x"+strings.Repeat("a", 40), "0x"+strings.Repeat("2", 40), "115792089237316195423570985008687907853269984665640564039457584007913129639935")
	if err != nil {
		t.Fatal(err)
	}
	if got := "0x" + hex.EncodeToString(keccak(msg)); got != "0x50570e5da360c91dd1e3427d78c7a8076cda5aca0b49fe7a5025519739cdaa73" {
		t.Fatalf("full-width chain domain mismatch: %s", got)
	}
}
