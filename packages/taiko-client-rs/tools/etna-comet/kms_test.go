package main

import (
	"bytes"
	"context"
	stdecdsa "crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/pem"
	"io"
	"maps"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"cloud.google.com/go/kms/apiv1/kmspb"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
	"github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type fakeKMS struct {
	kmspb.UnimplementedKeyManagementServiceServer
	keys sync.Map
}

type fakeKey struct {
	public          *kmspb.PublicKey
	signer          *stdecdsa.PrivateKey
	refusesFirst    bool // refuses the first of every two signing requests
	requests, highS atomic.Int32
}

var cloud fakeKMS

func startFakeKMS() (address string) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	server := grpc.NewServer()
	kmspb.RegisterKeyManagementServiceServer(server, &cloud)
	go server.Serve(listener)
	return listener.Addr().String()
}

func (f *fakeKMS) key(name string) (*fakeKey, error) {
	key, ok := f.keys.Load(name)
	if !ok {
		return nil, status.Errorf(codes.NotFound, "%s not found", name)
	}
	return key.(*fakeKey), nil
}

func (f *fakeKMS) GetPublicKey(_ context.Context, r *kmspb.GetPublicKeyRequest) (*kmspb.PublicKey, error) {
	key, err := f.key(r.Name)
	if err != nil {
		return nil, err
	}
	return key.public, nil
}

func (f *fakeKMS) AsymmetricSign(_ context.Context, r *kmspb.AsymmetricSignRequest) (*kmspb.AsymmetricSignResponse, error) {
	key, err := f.key(r.Name)
	if err != nil {
		return nil, err
	}
	if key.requests.Add(1)%2 == 1 && key.refusesFirst {
		return nil, status.Error(codes.PermissionDenied, "refused")
	}
	// The nonce is random, as in Cloud KMS. S can be in either half, although Cloud KMS documents only the
	// lower one.
	signature, err := stdecdsa.SignASN1(rand.Reader, key.signer, r.Digest.GetSha256())
	if err != nil {
		return nil, err
	}
	parsed, err := ecdsa.ParseDERSignature(signature)
	if err != nil {
		return nil, err
	}
	if s := parsed.S(); s.IsOverHalfOrder() {
		key.highS.Add(1)
	}
	return &kmspb.AsymmetricSignResponse{Name: r.Name, Signature: signature}, nil
}

func publicPEM(info []byte) string {
	return string(pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: info}))
}

func addKMSKey(t *testing.T, private secp256k1eth.PrivKey) (ref string, key *fakeKey) {
	t.Helper()
	native := secp256k1.PrivKeyFromBytes(private)
	parameters, err := asn1.Marshal(asn1.ObjectIdentifier{1, 3, 132, 0, 10})
	check(t, err)
	info, err := asn1.Marshal(struct {
		Algorithm pkix.AlgorithmIdentifier
		Point     asn1.BitString
	}{
		pkix.AlgorithmIdentifier{Algorithm: asn1.ObjectIdentifier{1, 2, 840, 10045, 2, 1}, Parameters: asn1.RawValue{FullBytes: parameters}},
		asn1.BitString{Bytes: native.PubKey().SerializeUncompressed(), BitLength: 65 * 8},
	})
	check(t, err)
	key = &fakeKey{signer: native.ToECDSA(), public: &kmspb.PublicKey{
		Pem:       publicPEM(info),
		Algorithm: kmspb.CryptoKeyVersion_EC_SIGN_SECP256K1_SHA256,
	}}
	name := "projects/p/locations/l/keyRings/r/cryptoKeys/" + t.Name() + "/cryptoKeyVersions/1"
	cloud.keys.Store(name, key)
	return "gcpkms://" + name, key
}

func TestPubkeyPrintsTheIdentityOfAFileOrKMSKey(t *testing.T) {
	file := filepath.Join(t.TempDir(), "key.json")
	want := commandJSON(t, keygen, "--priv-key", file)
	private, err := loadNativeKey(file)
	check(t, err)
	inKMS, _ := addKMSKey(t, private)
	for _, ref := range []string{file, inKMS} {
		if got := commandJSON(t, pubkey, "--priv-key", ref); !maps.Equal(got, want) {
			t.Fatalf("%s: got %v, want %v", ref, got, want)
		}
	}
	refused(t, pubkey([]string{"--priv-key", inKMS + "0"}, io.Discard), "NotFound")
	refused(t, pubkey(nil, io.Discard), "requires")
}

func TestPopSignsWithAKMSKeyOrFailsAtOnce(t *testing.T) {
	private := secp256k1eth.GenPrivKey()
	ref, key := addKMSKey(t, private)
	owner, staking := "0x"+strings.Repeat("a", 40), "0x"+strings.Repeat("2", 40)
	args := []string{"--priv-key", ref, "--owner", owner, "--staking", staking, "--l2-chain-id", "167001"}
	key.refusesFirst = true
	refused(t, pop(args, io.Discard), "PermissionDenied")
	got := commandJSON(t, pop, args...)
	preimage, err := registrationPreimage(owner, staking, "167001")
	check(t, err)
	public := private.PubKey()
	if !bytes.Equal(fromHex(t, got["publicKey"]), public.Bytes()) || !public.VerifySignature(preimage, fromHex(t, got["signature"])) {
		t.Fatalf("PoP mismatch: %v", got)
	}
}

func TestAKMSKeySignsVotesAndKeepsItsState(t *testing.T) {
	private := secp256k1eth.GenPrivKey()
	ref, key := addKMSKey(t, private)
	load := func(states string) types.PrivValidator {
		t.Helper()
		// Without a logger, a failed signature panics instead of being tried again forever.
		signer, err := loadSigner(ref, states, "etna", nil)
		check(t, err)
		return signer
	}
	states := t.TempDir()
	check(t, initState([]string{"--sign-state-dir", states, "--chain-id", "etna"}))
	signer := load(states)
	const votes = 64
	var last cmtproto.Vote
	recoveryIDs := map[byte]int{}
	for height := range int64(votes) {
		last = cmtproto.Vote{Type: cmtproto.PrevoteType, Height: height + 1}
		check(t, signer.SignVote("etna", &last))
		if !private.PubKey().VerifySignature(types.VoteSignBytes("etna", &last), last.Signature) {
			t.Fatalf("the vote at height %d does not verify: %x", last.Height, last.Signature)
		}
		recoveryIDs[last.Signature[64]]++
	}
	if highS := key.highS.Load(); highS == 0 || highS == votes || len(recoveryIDs) != 2 {
		t.Fatalf("%d votes covered %d high S and the recovery IDs %v", votes, highS, recoveryIDs)
	}

	// This process holds the lock of the first directory until it ends.
	copied := t.TempDir()
	raw, err := os.ReadFile(statePath(states, "etna"))
	check(t, err)
	write(t, statePath(copied, "etna"), raw)
	signer = load(copied)
	again := cmtproto.Vote{Type: cmtproto.PrevoteType, Height: votes}
	check(t, signer.SignVote("etna", &again))
	if !bytes.Equal(again.Signature, last.Signature) {
		t.Fatal("the reloaded key signed the same vote anew")
	}
	refused(t, signer.SignVote("etna", &cmtproto.Vote{Type: cmtproto.PrevoteType, Height: votes, BlockID: cmtproto.BlockID{Hash: make([]byte, 32)}}), "conflicting data")
	refused(t, signer.SignVote("etna", &cmtproto.Vote{Type: cmtproto.PrevoteType, Height: votes - 1}), "height regression")
}

func TestAKMSKeyOfAnotherAlgorithmIsRefused(t *testing.T) {
	ref, key := addKMSKey(t, secp256k1eth.GenPrivKey())
	p256, err := stdecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(t, err)
	info, err := x509.MarshalPKIXPublicKey(p256.Public())
	check(t, err)
	key.public = &kmspb.PublicKey{Pem: publicPEM(info), Algorithm: kmspb.CryptoKeyVersion_EC_SIGN_P256_SHA256}
	_, err = loadKey(ref)
	refused(t, err, "EC_SIGN_SECP256K1_SHA256")
}

func TestAKMSSignatureOfAnotherKeyIsRefused(t *testing.T) {
	ref, key := addKMSKey(t, secp256k1eth.GenPrivKey())
	key.signer = secp256k1.PrivKeyFromBytes(secp256k1eth.GenPrivKey()).ToECDSA()
	loaded, err := loadKey(ref)
	check(t, err)
	_, err = loaded.Sign([]byte("vote"))
	refused(t, err, "does not verify")
}

func TestTheValidatorCommitsAfterItsKMSRefusedToSign(t *testing.T) {
	ref, key := addKMSKey(t, secp256k1eth.GenPrivKey())
	// The proposal and each vote are refused once.
	key.refusesFirst = true
	app, node, ended, dump := startNode(t, ref, true)
	defer func() { node.Process.Kill(); <-ended }()
	close(app.release)
	select {
	case <-app.held:
	case <-time.After(20 * time.Second):
		dump()
		t.Fatal("no FinalizeBlock at height 2")
	}
}
