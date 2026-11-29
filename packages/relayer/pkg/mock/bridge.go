package mock

import (
	"math/big"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
)

var (
	SuccessMsgHash = [32]byte{0x1}
	SuccessId      = big.NewInt(1)
	FailSignal     = [32]byte{0x2}
)

var dummyAddress = "0x63FaC9201494f0bd17B9892B9fae4d52fe3BD377"

var ProcessMessageTx = types.NewTransaction(
	PendingNonce,
	common.HexToAddress(dummyAddress),
	big.NewInt(1),
	100,
	big.NewInt(10),
	nil,
)

type Bridge struct {
	// IsMessageSentResult is returned by IsMessageSent. Defaults to false so
	// existing callers see the previous hardcoded behavior.
	IsMessageSentResult bool
	IsMessageSentCalls  int
	// IsMessageSentErr, when set, is returned by IsMessageSent to simulate an
	// origin-chain RPC failure.
	IsMessageSentErr  error
	IsMessageSentOpts *bind.CallOpts
	// HasGetMessageStatus makes GetMessageStatus answer with
	// GetMessageStatusResult. Defaults to false: the mock is then a bridge
	// implementation without the function, the call reverts, and the status
	// is the one MessageStatus gives for the message hash.
	HasGetMessageStatus    bool
	GetMessageStatusResult relayer.EventStatus
	// GetMessageStatusErr, when set, is returned by GetMessageStatus to
	// simulate a destination-chain RPC failure.
	GetMessageStatusErr error
}

func (b *Bridge) SuspendMessages(
	opts *bind.TransactOpts,
	_msgHashes [][32]byte,
	_toSuspend bool,
) (*types.Transaction, error) {
	return ProcessMessageTx, nil
}

func (b *Bridge) IsMessageSent(opts *bind.CallOpts, _message bridge.IBridgeMessage) (bool, error) {
	b.IsMessageSentCalls++
	b.IsMessageSentOpts = opts

	return b.IsMessageSentResult, b.IsMessageSentErr
}

func (b *Bridge) FilterMessageSent(
	opts *bind.FilterOpts,
	signal [][32]byte,
) (*bridge.BridgeMessageSentIterator, error) {
	return &bridge.BridgeMessageSentIterator{}, nil
}

func (b *Bridge) FilterMessageProcessed(
	opts *bind.FilterOpts,
	msgHash [][32]byte,
) (*bridge.BridgeMessageProcessedIterator, error) {
	return &bridge.BridgeMessageProcessedIterator{}, nil
}

func (b *Bridge) FilterMessageStatusChanged(
	opts *bind.FilterOpts,
	signal [][32]byte,
) (*bridge.BridgeMessageStatusChangedIterator, error) {
	return &bridge.BridgeMessageStatusChangedIterator{}, nil
}

func (b *Bridge) MessageStatus(opts *bind.CallOpts, msgHash [32]byte) (uint8, error) {
	if msgHash == SuccessMsgHash {
		return uint8(relayer.EventStatusNew), nil
	}

	if msgHash == FailSignal {
		return uint8(relayer.EventStatusFailed), nil
	}

	return uint8(relayer.EventStatusDone), nil
}

func (b *Bridge) GetMessageStatus(opts *bind.CallOpts, _message bridge.IBridgeMessage) (uint8, error) {
	if b.GetMessageStatusErr != nil {
		return 0, b.GetMessageStatusErr
	}

	if !b.HasGetMessageStatus {
		return 0, vm.ErrExecutionReverted
	}

	return uint8(b.GetMessageStatusResult), nil
}

func (b *Bridge) ProcessMessage(
	opts *bind.TransactOpts,
	_message bridge.IBridgeMessage,
	_proof []byte,
) (*types.Transaction, error) {
	return ProcessMessageTx, nil
}

func (b *Bridge) ParseMessageSent(log types.Log) (*bridge.BridgeMessageSent, error) {
	return &bridge.BridgeMessageSent{}, nil
}

func (b *Bridge) SendMessage(opts *bind.TransactOpts, _message bridge.IBridgeMessage) (*types.Transaction, error) {
	return ProcessMessageTx, nil
}

func (b *Bridge) IsMessageReceived(opts *bind.CallOpts, _message bridge.IBridgeMessage, _proof []byte) (bool, error) {
	return true, nil
}

func (b *Bridge) Paused(opts *bind.CallOpts) (bool, error) {
	return false, nil
}
