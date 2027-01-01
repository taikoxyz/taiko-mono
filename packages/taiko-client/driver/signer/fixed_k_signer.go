package signer

import (
	"github.com/decred/dcrd/dcrec/secp256k1/v4"
	"github.com/ethereum/go-ethereum/common/hexutil"
)

// FixedKSigner is an ethereum ECDSA signer who always sign payload with the given K value.
// In theory K value is randomly selected in ECDSA algorithm's step 3:
// https://en.wikipedia.org/wiki/Elliptic_Curve_Digital_Signature_Algorithm,
// but here we use a fixed K value instead.
type FixedKSigner struct {
	privKey *secp256k1.ModNScalar
}

func NewFixedKSigner(privKey string) *FixedKSigner {
	key := new(secp256k1.ModNScalar)
	key.SetByteSlice(hexutil.MustDecode(privKey))

	return &FixedKSigner{privKey: key}
}

func (s *FixedKSigner) SignWithK(k *secp256k1.ModNScalar, hash []byte) ([]byte, bool) {
	// k * G
	var kG secp256k1.JacobianPoint
	secp256k1.ScalarBaseMultNonConst(k, &kG)
	kG.ToAffine()

	// r = kG.X mod N
	// r != 0
	r, overflow := fieldToModNScalar(&kG.X)
	pubKeyRecoveryCode := byte(overflow<<1) | byte(kG.Y.IsOddBit())

	kinv := new(secp256k1.ModNScalar).InverseValNonConst(k)
	var e secp256k1.ModNScalar
	e.SetByteSlice(hash)
	sigS := new(secp256k1.ModNScalar).Mul2(s.privKey, &r).Add(&e).Mul(kinv)
	if sigS.IsZero() {
		return nil, false
	}
	if sigS.IsOverHalfOrder() {
		sigS.Negate()
		pubKeyRecoveryCode ^= 0x01
	}

	var sig [65]byte // r(32) + s(32) + v(1)
	r.PutBytesUnchecked(sig[:32])
	sigS.PutBytesUnchecked(sig[32:64])
	sig[64] = pubKeyRecoveryCode
	return sig[:], true
}

func fieldToModNScalar(v *secp256k1.FieldVal) (secp256k1.ModNScalar, uint32) {
	var buf [32]byte
	v.PutBytes(&buf)
	var s secp256k1.ModNScalar
	overflow := s.SetBytes(&buf)
	return s, overflow
}
