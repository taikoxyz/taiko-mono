package processor

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"strings"
	"sync"
	"time"

	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/v4/signalservice"
)

// Cache the destination SignalService for a minute so waiting messages do not each poll the
// destination contracts.
const destSignalServiceCacheTTL = time.Minute

var (
	bridgeSignalServiceSelector   = crypto.Keccak256([]byte("signalService()"))[:4]
	usesBeaconRootsSelector       = crypto.Keccak256([]byte("usesBeaconRoots()"))[:4]
	getCheckpointSelector         = crypto.Keccak256([]byte("getCheckpoint(uint48)"))[:4]
	errEmptyContractResult        = errors.New("empty contract call result")
	errSignalProofRootUnavailable = errors.New("signal proof root is no longer available")
	checkpointNotFoundSelector    = hexutil.Encode(crypto.Keccak256([]byte("SS_CHECKPOINT_NOT_FOUND()"))[:4])
	invalidCheckpointSelector     = hexutil.Encode(crypto.Keccak256([]byte("SS_INVALID_CHECKPOINT()"))[:4])
)

// destSignalService is the SignalService that verifies the processor's proofs.
type destSignalService struct {
	// address is zero when the destination Bridge is not configured or has no signalService()
	// getter.
	address common.Address
	// usesBeaconRoots is true on an Etna L2 SignalService, which also resolves L1 state roots
	// through EIP-4788 from the Etna fork on.
	usesBeaconRoots bool
}

type destSignalServiceCache struct {
	mu     sync.Mutex
	readAt time.Time
	value  destSignalService
}

// destSignalService returns the destination SignalService. A SignalService without the
// usesBeaconRoots() getter, as on L2 before its Etna upgrade, verifies checkpoint proofs only.
// Transport failures are retried without caching them.
func (p *Processor) destSignalService(ctx context.Context) (destSignalService, error) {
	if p.destBridgeAddress == (common.Address{}) {
		return destSignalService{}, nil
	}

	c := &p.destSignalServices
	c.mu.Lock()
	defer c.mu.Unlock()

	if !c.readAt.IsZero() && p.currentTime().Sub(c.readAt) < destSignalServiceCacheTTL {
		return c.value, nil
	}

	value, err := p.readDestSignalService(ctx)
	if err != nil {
		return destSignalService{}, err
	}

	c.value = value
	c.readAt = p.currentTime()

	return value, nil
}

func (p *Processor) readDestSignalService(ctx context.Context) (destSignalService, error) {
	// Ask the Bridge which SignalService will verify the proof. This also works
	// for devnets and avoids maintaining a separate destination address.
	word, err := p.readDestinationWord(ctx, p.destBridgeAddress, bridgeSignalServiceSelector)
	if isUnsupportedCallError(err) {
		return destSignalService{}, nil
	}

	if err != nil {
		return destSignalService{}, fmt.Errorf("Bridge.signalService(): %w", err)
	}

	address := common.BytesToAddress(word[:])
	if address == (common.Address{}) || word != common.BytesToHash(address[:]) {
		return destSignalService{}, errors.New("Bridge.signalService() returned an invalid address")
	}

	word, err = p.readDestinationWord(ctx, address, usesBeaconRootsSelector)
	if isUnsupportedCallError(err) {
		return destSignalService{address: address}, nil
	}

	if err != nil {
		return destSignalService{}, fmt.Errorf("SignalService.usesBeaconRoots(): %w", err)
	}

	switch word {
	case common.Hash{}:
		return destSignalService{address: address}, nil
	case common.BigToHash(common.Big1):
		return destSignalService{address: address, usesBeaconRoots: true}, nil
	default:
		return destSignalService{}, errors.New("SignalService.usesBeaconRoots() returned an invalid bool")
	}
}

// hasCheckpoint reports whether the destination SignalService can read the checkpoint at
// blockNumber. The L2 SignalService's Etna upgrade moves checkpoints to a new storage namespace,
// so the checkpoints indexed before it are unreadable and a proof against one fails.
func (p *Processor) hasCheckpoint(ctx context.Context, signalService common.Address, blockNumber uint64) (bool, error) {
	data := append(append([]byte{}, getCheckpointSelector...),
		common.BigToHash(new(big.Int).SetUint64(blockNumber)).Bytes()...)

	result, err := p.destEthClient.CallContract(ctx, ethereum.CallMsg{To: &signalService, Data: data}, nil)
	if err != nil {
		// SS_CHECKPOINT_NOT_FOUND.
		if isUnsupportedCallError(err) {
			return false, nil
		}

		return false, fmt.Errorf("SignalService.getCheckpoint(%d): %w", blockNumber, err)
	}

	// The checkpoint is a static tuple of three words.
	if len(result) != 3*common.HashLength {
		return false, fmt.Errorf("SignalService.getCheckpoint(%d): expected %d return bytes, got %d",
			blockNumber, 3*common.HashLength, len(result))
	}

	return true, nil
}

func (p *Processor) readDestinationWord(ctx context.Context, address common.Address, data []byte) (common.Hash, error) {
	result, err := p.destEthClient.CallContract(ctx, ethereum.CallMsg{To: &address, Data: data}, nil)
	if err != nil {
		return common.Hash{}, err
	}

	switch len(result) {
	case 0:
		return common.Hash{}, errEmptyContractResult
	case common.HashLength:
		return common.Hash(result), nil
	default:
		return common.Hash{}, fmt.Errorf("expected %d return bytes, got %d", common.HashLength, len(result))
	}
}

// Legacy contracts may revert on an unknown selector or return empty data.
func isUnsupportedCallError(err error) bool {
	return err != nil && (errors.Is(err, errEmptyContractResult) ||
		strings.Contains(strings.ToLower(err.Error()), "execution reverted"))
}

// Bridge hides SignalService reverts. Check the proof directly before discarding the message.
func (p *Processor) checkFailedSignalProof(
	ctx context.Context,
	event *bridge.BridgeMessageSent,
	proof []byte,
	claimErr error,
) error {
	if len(proof) == 0 || isTransientProcessMessageError(claimErr) {
		return claimErr
	}

	service, err := p.destSignalService(ctx)
	if err == nil && service.address != (common.Address{}) {
		contractABI, abiErr := signalservice.SignalServiceMetaData.GetAbi()
		if abiErr != nil {
			return claimErr
		}

		data, packErr := contractABI.Pack("verifySignalReceived",
			event.Message.SrcChainId, event.Raw.Address, event.MsgHash, proof)
		if packErr != nil {
			return claimErr
		}

		_, err = p.destEthClient.CallContract(ctx, ethereum.CallMsg{To: &service.address, Data: data}, nil)
	}

	var reverted rpc.DataError
	if errors.As(err, &reverted) {
		data, _ := reverted.ErrorData().(string)
		switch strings.ToLower(data) {
		case checkpointNotFoundSelector, invalidCheckpointSelector:
			return fmt.Errorf("%w: %w", errSignalProofRootUnavailable, claimErr)
		}
	}

	if err != nil && isTransientProcessMessageError(err) {
		return err
	}

	return claimErr
}
