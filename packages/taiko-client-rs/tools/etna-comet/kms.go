package main

import (
	"context"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/pem"
	"errors"
	"fmt"
	"time"

	kms "cloud.google.com/go/kms/apiv1"
	"cloud.google.com/go/kms/apiv1/kmspb"
	"github.com/cometbft/cometbft/crypto"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/decred/dcrd/dcrec/secp256k1/v4/ecdsa"
	"google.golang.org/api/option"
	"google.golang.org/grpc"
	"google.golang.org/grpc/keepalive"
)

const kmsTimeout = 5 * time.Second

// Without keepalive, the client keeps sending requests over a connection that has gone silent.
var kmsOptions = []option.ClientOption{option.WithGRPCDialOption(grpc.WithKeepaliveParams(
	keepalive.ClientParameters{Time: 30 * time.Second, Timeout: 10 * time.Second}))}

// kmsKey is a consensus key that never leaves Cloud KMS.
type kmsKey struct {
	client *kms.KeyManagementClient
	name   string
	public secp256k1eth.PubKey
}

func loadKMSKey(name string) (crypto.PrivKey, error) {
	client, err := kms.NewKeyManagementClient(context.Background(), kmsOptions...)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), kmsTimeout)
	defer cancel()
	answer, err := client.GetPublicKey(ctx, &kmspb.GetPublicKeyRequest{Name: name})
	if err != nil {
		return nil, fmt.Errorf("read the public key from Cloud KMS: %w", err)
	}
	if answer.Algorithm != kmspb.CryptoKeyVersion_EC_SIGN_SECP256K1_SHA256 {
		return nil, fmt.Errorf("Etna consensus requires an EC_SIGN_SECP256K1_SHA256 KMS key, not %s", answer.Algorithm)
	}
	block, _ := pem.Decode([]byte(answer.Pem))
	if block == nil {
		return nil, errors.New("Cloud KMS returned a public key that is not PEM")
	}
	// crypto/x509 does not know this curve.
	var info struct {
		Algorithm pkix.AlgorithmIdentifier
		Point     asn1.BitString
	}
	if _, err = asn1.Unmarshal(block.Bytes, &info); err != nil {
		return nil, fmt.Errorf("invalid KMS public key: %w", err)
	}
	public, err := secp256k1.ParsePubKey(info.Point.Bytes)
	if err != nil {
		return nil, fmt.Errorf("invalid KMS public key: %w", err)
	}
	return &kmsKey{client, name, public.SerializeCompressed()}, nil
}

func (k *kmsKey) Sign(message []byte) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), kmsTimeout)
	defer cancel()
	// KMS signs whatever 32 bytes it gets as the SHA-256 digest.
	answer, err := k.client.AsymmetricSign(ctx, &kmspb.AsymmetricSignRequest{
		Name: k.name, Digest: &kmspb.Digest{Digest: &kmspb.Digest_Sha256{Sha256: keccak(message)}}})
	if err != nil {
		return nil, fmt.Errorf("sign in Cloud KMS: %w", err)
	}
	der, err := ecdsa.ParseDERSignature(answer.Signature)
	if err != nil {
		return nil, fmt.Errorf("invalid KMS signature: %w", err)
	}
	r, s := der.R(), der.S()
	if s.IsOverHalfOrder() {
		s.Negate()
	}
	// The check that finds V also proves that KMS signed this message with this key, so the CRC32C fields
	// of the API would add nothing.
	signature := make([]byte, secp256k1eth.SignatureSize)
	r.PutBytesUnchecked(signature)
	s.PutBytesUnchecked(signature[32:])
	for v := range byte(2) {
		signature[64] = v
		if k.public.VerifySignature(message, signature) {
			return signature, nil
		}
	}
	return nil, errors.New("the KMS signature does not verify under the key's public key")
}

func (k *kmsKey) PubKey() crypto.PubKey { return k.public }

func (k *kmsKey) Bytes() []byte { return nil }

func (k *kmsKey) Equals(other crypto.PrivKey) bool { return k.public.Equals(other.PubKey()) }

func (k *kmsKey) Type() string { return secp256k1eth.KeyType }
