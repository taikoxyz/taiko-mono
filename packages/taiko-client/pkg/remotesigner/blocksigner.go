package remotesigner

import (
	"context"
	"fmt"
	"math/big"
	"time"

	"github.com/ethereum-optimism/optimism/op-node/p2p"
	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/log"
)

// BlockSignerSetup sets up the driver's remote preconfirmation block signer: op-node's remote signer,
// which calls opsigner_signBlockPayload, with each call bounded by Timeout and each signature required
// to recover to Config.Address. Setting it up calls health_status once.
type BlockSignerSetup struct {
	Config  opsigner.CLIConfig
	Timeout time.Duration
}

// SetupSigner implements p2p.SignerSetup.
func (s *BlockSignerSetup) SetupSigner(context.Context) (p2p.Signer, error) {
	if err := checkClientCert(s.Config.TLSConfig); err != nil {
		return nil, err
	}
	remote, err := p2p.NewRemoteSigner(log.Root(), s.Config)
	if err != nil {
		return nil, fmt.Errorf("remote block signer: %w", err)
	}
	return &blockSigner{Signer: remote, address: common.HexToAddress(s.Config.Address), timeout: s.Timeout}, nil
}

type blockSigner struct {
	p2p.Signer
	address common.Address
	timeout time.Duration
}

// Sign implements p2p.Signer.
func (s *blockSigner) Sign(ctx context.Context, domain [32]byte, chainID *big.Int, msg []byte) (*[65]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, s.timeout)
	defer cancel()
	sig, err := s.Signer.Sign(ctx, domain, chainID, msg)
	if err != nil {
		return nil, err
	}
	hash, err := opsigner.NewBlockPayloadArgs(domain, chainID, msg, nil).ToSigningHash()
	if err != nil {
		return nil, err
	}
	pub, err := crypto.SigToPub(hash[:], sig[:])
	if err != nil {
		return nil, fmt.Errorf("recover remote block signature: %w", err)
	}
	if signer := crypto.PubkeyToAddress(*pub); signer != s.address {
		return nil, fmt.Errorf("remote signer signed the block as %s, want %s", signer, s.address)
	}
	return sig, nil
}
