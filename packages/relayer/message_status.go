package relayer

import (
	"errors"
	"fmt"
	"strings"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/core/vm"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
)

// executionRevertedErrorCode is the JSON-RPC error code of a call that reverted.
const executionRevertedErrorCode = 3

// DestMessageStatus returns the status of a sent message on its destination bridge.
//
// The status is read with getMessageStatus. messageStatus does not tell whether a message was
// delivered: a bridge that records processed messages in its ID bitmap keeps no messageStatus
// entry for a message that processMessage delivered, so messageStatus reads NEW for it for good,
// while getMessageStatus reports it as DONE.
//
// A bridge implementation without the bitmap has no getMessageStatus and reverts the call. Its
// messageStatus holds every status, so the status is read from there instead. Any other failure
// of the call is returned, because falling back on it would read a delivered message as NEW and
// send a claim for it.
//
// getMessageStatus does not authenticate the message, and its DONE may rest on the source chain
// and message ID alone, so the event has to be one the source bridge emitted.
func DestMessageStatus(
	opts *bind.CallOpts,
	destBridge Bridge,
	event *bridge.BridgeMessageSent,
) (EventStatus, error) {
	status, err := destBridge.GetMessageStatus(opts, event.Message)
	if err == nil {
		return EventStatus(status), nil
	}

	if !isExecutionReverted(err) {
		return 0, fmt.Errorf("destBridge.GetMessageStatus: %w", err)
	}

	status, err = destBridge.MessageStatus(opts, event.MsgHash)
	if err != nil {
		return 0, fmt.Errorf("destBridge.MessageStatus: %w", err)
	}

	return EventStatus(status), nil
}

// isExecutionReverted reports whether err is the node's answer that a call reverted, which is
// also how a call to a function the contract does not have ends. A call that got no answer, such
// as a timeout or a transport error, is not a revert, and neither is any other JSON-RPC error.
func isExecutionReverted(err error) bool {
	var rpcErr rpc.Error
	if errors.As(err, &rpcErr) && rpcErr.ErrorCode() == executionRevertedErrorCode {
		return true
	}

	// Not every node answers a revert with that code, but they share the message.
	return strings.Contains(strings.ToLower(err.Error()), vm.ErrExecutionReverted.Error())
}
