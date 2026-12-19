package processor

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/v4/signalservice"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/proof"
)

var (
	bridgeSignalService = crypto.Keccak256([]byte("signalService()"))[:4]
	usesBeaconRoots     = crypto.Keccak256([]byte("usesBeaconRoots()"))[:4]
	getStateRoot        = crypto.Keccak256([]byte("getStateRoot(uint64)"))[:4]
	checkpointNotFound  = hexutil.Encode(crypto.Keccak256([]byte("SS_CHECKPOINT_NOT_FOUND()"))[:4])
	invalidCheckpoint   = hexutil.Encode(crypto.Keccak256([]byte("SS_INVALID_CHECKPOINT()"))[:4])
	signalNotReceived   = hexutil.Encode(crypto.Keccak256([]byte("B_SIGNAL_NOT_RECEIVED()"))[:4])
)

type signalServiceCache struct {
	mu          sync.Mutex
	until       time.Time
	address     common.Address
	beaconRoots bool
}

// Share discovery across waiting messages, refreshing after a proxy upgrade.
func (p *Processor) destSignalService(ctx context.Context) (common.Address, bool, error) {
	if p.cfg == nil || p.cfg.DestBridgeAddress == (common.Address{}) {
		return common.Address{}, false, nil
	}

	c := &p.destService
	c.mu.Lock()
	defer c.mu.Unlock()

	if time.Now().Before(c.until) {
		return c.address, c.beaconRoots, nil
	}

	ctx, cancel := context.WithTimeout(ctx, p.ethClientTimeout)
	defer cancel()

	word, err := p.destinationGetter(ctx, p.cfg.DestBridgeAddress, bridgeSignalService)
	if err != nil {
		return common.Address{}, false, err
	}

	address := common.BytesToAddress(word[:])
	if word != common.BytesToHash(address[:]) {
		return common.Address{}, false, errors.New("invalid Bridge.signalService address")
	}

	if address != (common.Address{}) {
		word, err = p.destinationGetter(ctx, address, usesBeaconRoots)
		if err != nil {
			return common.Address{}, false, err
		}

		if word != (common.Hash{}) && word != common.BigToHash(common.Big1) {
			return common.Address{}, false, errors.New("invalid SignalService.usesBeaconRoots flag")
		}
	}

	c.address, c.beaconRoots = address, word != (common.Hash{})
	c.until = time.Now().Add(time.Minute)

	return c.address, c.beaconRoots, nil
}

// Legacy contracts revert or return no data for an unknown getter.
func (p *Processor) destinationGetter(ctx context.Context, to common.Address, selector []byte) (common.Hash, error) {
	data, err := p.destEthClient.CallContract(ctx, ethereum.CallMsg{To: &to, Data: selector}, nil)
	if err != nil {
		var rpcErr rpc.Error
		if (errors.As(err, &rpcErr) && rpcErr.ErrorCode() == 3) ||
			strings.Contains(strings.ToLower(err.Error()), "execution reverted") {
			return common.Hash{}, nil
		}

		return common.Hash{}, err
	}

	if len(data) != 0 && len(data) != common.HashLength {
		return common.Hash{}, fmt.Errorf("invalid getter result length %d", len(data))
	}

	return common.BytesToHash(data), nil
}

// Resolve the same root as the verifier, including checkpoint precedence over EIP-4788.
func (p *Processor) stateRoot(ctx context.Context, service common.Address, id uint64) (common.Hash, error) {
	ctx, cancel := context.WithTimeout(ctx, p.ethClientTimeout)
	defer cancel()

	var data [36]byte

	copy(data[:], getStateRoot)
	binary.BigEndian.PutUint64(data[28:], id)

	root, err := p.destEthClient.CallContract(ctx, ethereum.CallMsg{To: &service, Data: data[:]}, nil)
	if err != nil {
		return common.Hash{}, fmt.Errorf("SignalService.getStateRoot(%d): %w", id, err)
	}

	if len(root) != common.HashLength || common.Hash(root) == (common.Hash{}) {
		return common.Hash{}, fmt.Errorf("invalid SignalService root for %d", id)
	}

	return common.Hash(root), nil
}

// Bridge hides SignalService reverts. Retry if the proof lost its root, or if the Bridge rejected a
// proof that verifies now, which a backend behind the proof's head does.
func (p *Processor) checkFailedSignalProof(
	ctx context.Context, event *bridge.BridgeMessageSent, encoded []byte, claimErr error,
) error {
	if len(encoded) == 0 || isTransientProcessMessageError(claimErr) {
		return claimErr
	}

	address, _, err := p.destSignalService(ctx)
	if err == nil && address == (common.Address{}) {
		return claimErr
	}

	if err == nil {
		service, bindErr := signalservice.NewSignalServiceCaller(address, p.destEthClient)
		if bindErr != nil {
			return claimErr
		}

		err = service.VerifySignalReceived(&bind.CallOpts{Context: ctx},
			event.Message.SrcChainId, event.Raw.Address, event.MsgHash, encoded)
	}

	switch revertData(err) {
	case checkpointNotFound, invalidCheckpoint:
		return fmt.Errorf("%w: %w", proof.ErrProofUnavailable, claimErr)
	}

	if err == nil && (errors.Is(claimErr, errMessageNotReceived) || revertData(claimErr) == signalNotReceived) {
		return fmt.Errorf("%w: %w", proof.ErrProofUnavailable, claimErr)
	}

	if err != nil && isTransientProcessMessageError(err) {
		return err
	}

	return claimErr
}

func revertData(err error) string {
	var reverted rpc.DataError
	if !errors.As(err, &reverted) {
		return ""
	}

	data, _ := reverted.ErrorData().(string)

	return strings.ToLower(data)
}
