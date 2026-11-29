package relayer

import (
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync/atomic"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
)

// executionRevertedErrorCode is the JSON-RPC error code of a call that reverted.
const executionRevertedErrorCode = 3

// ErrStaleBridgeRead is returned for a getMessageStatus call that was answered as if the bridge
// did not have the function, by a reader that has seen the bridge answer it. The answer comes
// from a node whose state is older than the bridge upgrade, so the read is worth repeating.
var ErrStaleBridgeRead = errors.New("getMessageStatus is missing on a bridge that has answered it before")

// MessageStatusReader reads the status of sent messages on a destination bridge and remembers
// whether that bridge has answered getMessageStatus, so there has to be one per destination
// bridge. The zero value is ready to use, and a reader is safe for concurrent use.
type MessageStatusReader struct {
	// hasGetMessageStatus is set once getMessageStatus has answered, and nothing unsets it. It
	// is not persisted either: a restart is the only reset, and after one it is unset until the
	// first status is read.
	hasGetMessageStatus atomic.Bool
}

// Read returns the status of a sent message on its destination bridge.
//
// The status is read with getMessageStatus. messageStatus does not tell whether a message was
// delivered: a bridge that records processed messages in its ID bitmap keeps no messageStatus
// entry for a message that processMessage delivered, so messageStatus reads NEW for it for good,
// while getMessageStatus reports it as DONE.
//
// A bridge implementation without the bitmap has no getMessageStatus, and a call to a function a
// contract does not have reverts without data. Its messageStatus holds every status, so the
// status is read from there instead. Any other failure of the call is returned, a revert that
// carries data included, because falling back on it would read a delivered message as NEW and
// send a claim for it.
//
// Once the bridge has answered getMessageStatus, the fallback is closed for good and a revert
// without data is returned as ErrStaleBridgeRead. A bridge with the bitmap cannot be moved back
// to an implementation without it, so such a revert no longer says that the bridge lacks the
// function. It comes from a node that has not reached the upgrade yet, and the messageStatus
// read that would follow could reach one that has, where it reads NEW for a delivered message.
//
// getMessageStatus does not authenticate the message, and its DONE may rest on the source chain
// and message ID alone, so the event has to be one the source bridge emitted.
func (r *MessageStatusReader) Read(
	opts *bind.CallOpts,
	destBridge Bridge,
	event *bridge.BridgeMessageSent,
) (EventStatus, error) {
	status, err := destBridge.GetMessageStatus(opts, event.Message)
	if err == nil {
		// Only the read that sets the flag logs it, so a reader says this once.
		if r.hasGetMessageStatus.CompareAndSwap(false, true) {
			slog.Info("destBridge has answered getMessageStatus, messageStatus is not read from now on")
		}

		return EventStatus(status), nil
	}

	if !isExecutionReverted(err) || hasRevertData(err) {
		return 0, fmt.Errorf("destBridge.GetMessageStatus: %w", err)
	}

	if r.hasGetMessageStatus.Load() {
		StaleBridgeReads.Inc()

		return 0, fmt.Errorf("destBridge.GetMessageStatus: %w: %v", ErrStaleBridgeRead, err)
	}

	// Every status read takes this path until the bridge is upgraded.
	slog.Debug("destBridge has no getMessageStatus, reading messageStatus",
		"msgHash", common.Hash(event.MsgHash).Hex(),
		"err", err.Error(),
	)

	status, err = destBridge.MessageStatus(opts, event.MsgHash)
	if err != nil {
		return 0, fmt.Errorf("destBridge.MessageStatus: %w", err)
	}

	return EventStatus(status), nil
}

// isExecutionReverted reports whether err is the node's answer that a call reverted. A call that
// got no answer, such as a timeout or a transport error, is not a revert, and neither is any
// other JSON-RPC error.
func isExecutionReverted(err error) bool {
	var rpcErr rpc.Error
	if errors.As(err, &rpcErr) && rpcErr.ErrorCode() == executionRevertedErrorCode {
		return true
	}

	// Not every node answers a revert with that code, but they share the message.
	return strings.Contains(strings.ToLower(err.Error()), vm.ErrExecutionReverted.Error())
}

// hasRevertData reports whether the reverted call that err stands for returned data. A contract
// that reverts on purpose returns some: a custom error, a reason string or a panic code. A call
// to a function the contract does not have returns none.
//
// The data is the data field of the node's JSON-RPC error, which go-ethereum's client hands out
// through rpc.DataError as it was sent: the returned bytes as a hex string, "0x" for none. An
// error without the field has no data. Data in any other form cannot be told to be empty, and
// counts as data.
func hasRevertData(err error) bool {
	var dataErr rpc.DataError
	if !errors.As(err, &dataErr) {
		return false
	}

	switch data := dataErr.ErrorData().(type) {
	case nil:
		return false
	case string:
		return data != "" && !strings.EqualFold(data, "0x")
	default:
		return true
	}
}
