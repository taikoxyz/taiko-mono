package relayer

import (
	"context"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"testing"

	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/common/hexutil"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
)

var allEventStatuses = []EventStatus{
	EventStatusNew,
	EventStatusRetriable,
	EventStatusDone,
	EventStatusFailed,
	EventStatusRecalled,
}

// statusBridge is a destination bridge with scripted answers to the two status reads. It records
// what it was asked, and any other Bridge method panics on the nil embedded interface.
type statusBridge struct {
	Bridge

	// getMessageStatus
	status    EventStatus
	statusErr error
	// messageStatus
	hashStatus    EventStatus
	hashStatusErr error

	statusCalls     int
	hashStatusCalls int

	statusOpts     *bind.CallOpts
	hashStatusOpts *bind.CallOpts
	message        bridge.IBridgeMessage
	msgHash        [32]byte
}

func (b *statusBridge) GetMessageStatus(opts *bind.CallOpts, message bridge.IBridgeMessage) (uint8, error) {
	b.statusCalls++
	b.statusOpts = opts
	b.message = message

	return uint8(b.status), b.statusErr
}

func (b *statusBridge) MessageStatus(opts *bind.CallOpts, msgHash [32]byte) (uint8, error) {
	b.hashStatusCalls++
	b.hashStatusOpts = opts
	b.msgHash = msgHash

	return uint8(b.hashStatus), b.hashStatusErr
}

// jsonRPCError is an error response from a node as go-ethereum's client returns it: a code, a
// message, and whatever the response's data field held, nil if it had none.
type jsonRPCError struct {
	code int
	msg  string
	data interface{}
}

func (e jsonRPCError) Error() string          { return e.msg }
func (e jsonRPCError) ErrorCode() int         { return e.code }
func (e jsonRPCError) ErrorData() interface{} { return e.data }

var (
	_ rpc.Error     = jsonRPCError{}
	_ rpc.DataError = jsonRPCError{}
)

// codeOnlyError is an error with a JSON-RPC code and no way to ask it for data.
type codeOnlyError struct {
	code int
	msg  string
}

func (e codeOnlyError) Error() string  { return e.msg }
func (e codeOnlyError) ErrorCode() int { return e.code }

// errReverted is a node's answer to a call that reverted without returning data, as a call to a
// function the contract does not have does.
var errReverted = jsonRPCError{code: 3, msg: "execution reverted", data: "0x"}

// reasonRevertData is the data of a revert with a reason string: Error(string), ABI-encoded.
func reasonRevertData(t *testing.T, reason string) string {
	t.Helper()

	stringType, err := abi.NewType("string", "", nil)
	require.NoError(t, err)

	encoded, err := abi.Arguments{{Type: stringType}}.Pack(reason)
	require.NoError(t, err)

	return hexutil.Encode(append(crypto.Keccak256([]byte("Error(string)"))[:4], encoded...))
}

func destMessageStatusEvent() *bridge.BridgeMessageSent {
	return &bridge.BridgeMessageSent{
		MsgHash: [32]byte{0xab},
		Message: bridge.IBridgeMessage{
			Id:          42,
			Fee:         7,
			GasLimit:    100_000,
			From:        common.HexToAddress("0x1000000000000000000000000000000000000001"),
			SrcChainId:  1,
			SrcOwner:    common.HexToAddress("0x1000000000000000000000000000000000000002"),
			DestChainId: 167000,
			DestOwner:   common.HexToAddress("0x1000000000000000000000000000000000000003"),
			To:          common.HexToAddress("0x1000000000000000000000000000000000000004"),
			Value:       big.NewInt(9),
			Data:        []byte{0x01, 0x02, 0x03},
		},
	}
}

// getMessageStatus answers for every message, so its answer is final and costs one call.
func TestDestMessageStatusReturnsWhatGetMessageStatusAnswers(t *testing.T) {
	for _, status := range allEventStatuses {
		t.Run(status.String(), func(t *testing.T) {
			// messageStatus would say something else, and would fail the call, if it were read.
			b := &statusBridge{
				status:        status,
				hashStatus:    (status + 1) % EventStatus(len(allEventStatuses)),
				hashStatusErr: errors.New("must not be called"),
			}
			opts := &bind.CallOpts{Context: context.Background()}
			event := destMessageStatusEvent()

			got, err := DestMessageStatus(opts, b, event)

			require.NoError(t, err)
			assert.Equal(t, status, got)
			assert.Equal(t, 1, b.statusCalls)
			assert.Zero(t, b.hashStatusCalls)
			assert.Same(t, opts, b.statusOpts)
			assert.Equal(t, event.Message, b.message)
		})
	}
}

// A bridge implementation without getMessageStatus reverts the call without data. Its
// messageStatus holds every status, and the relayer has to keep working against it.
func TestDestMessageStatusFallsBackToMessageStatusWhenGetMessageStatusReverts(t *testing.T) {
	for _, status := range allEventStatuses {
		t.Run(status.String(), func(t *testing.T) {
			b := &statusBridge{statusErr: errReverted, hashStatus: status}
			opts := &bind.CallOpts{Context: context.Background()}
			event := destMessageStatusEvent()

			got, err := DestMessageStatus(opts, b, event)

			require.NoError(t, err)
			assert.Equal(t, status, got)
			assert.Equal(t, 1, b.statusCalls)
			assert.Equal(t, 1, b.hashStatusCalls)
			// The fallback runs under the caller's options too, its context above all.
			assert.Same(t, opts, b.hashStatusOpts)
			assert.Equal(t, event.MsgHash, b.msgHash)
		})
	}
}

// The forms in which a node says that a call reverted and returned nothing.
func TestDestMessageStatusFallsBackOnARevertWithoutData(t *testing.T) {
	tests := []struct {
		name string
		err  error
	}{
		{
			name: "revert error code, empty data",
			err:  jsonRPCError{code: 3, msg: "execution reverted", data: "0x"},
		},
		{
			name: "revert error code, no data field",
			err:  jsonRPCError{code: 3, msg: "execution reverted"},
		},
		{
			name: "revert error code, empty data string",
			err:  jsonRPCError{code: 3, msg: "execution reverted", data: ""},
		},
		{
			name: "revert error code, no way to ask for data",
			err:  codeOnlyError{code: 3, msg: "execution reverted"},
		},
		{
			// The code alone identifies the revert, whatever the node calls it.
			name: "revert error code with another message",
			err:  jsonRPCError{code: 3, msg: "VM execution error.", data: "0x"},
		},
		{
			name: "generic error code with the revert message",
			err:  jsonRPCError{code: -32000, msg: "execution reverted"},
		},
		{
			name: "capitalized revert message",
			err:  jsonRPCError{code: -32000, msg: "Execution reverted", data: "0x"},
		},
		{
			name: "wrapped",
			err:  fmt.Errorf("eth_call: %w", errReverted),
		},
		{
			name: "revert message that lost its type on the way",
			err:  errors.New("execution reverted"),
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			b := &statusBridge{statusErr: tt.err, hashStatus: EventStatusRetriable}

			got, err := DestMessageStatus(&bind.CallOpts{}, b, destMessageStatusEvent())

			require.NoError(t, err)
			assert.Equal(t, EventStatusRetriable, got)
			assert.Equal(t, 1, b.hashStatusCalls)
		})
	}
}

// A revert that returns data is the bridge's own, which a bridge without getMessageStatus cannot
// raise. The status is unknown then, and messageStatus would call a delivered message NEW.
func TestDestMessageStatusReturnsARevertThatCarriesData(t *testing.T) {
	reason := reasonRevertData(t, "B_SOMETHING")

	tests := []struct {
		name string
		err  error
	}{
		{
			name: "reason string",
			err:  jsonRPCError{code: 3, msg: "execution reverted: B_SOMETHING", data: reason},
		},
		{
			name: "custom error",
			err:  jsonRPCError{code: 3, msg: "execution reverted", data: "0x1e4ec46b"},
		},
		{
			name: "generic error code with the revert message",
			err:  jsonRPCError{code: -32000, msg: "Execution reverted", data: "0x1e4ec46b"},
		},
		{
			name: "wrapped",
			err:  fmt.Errorf("eth_call: %w", jsonRPCError{code: 3, msg: "execution reverted", data: reason}),
		},
		{
			// Whether this holds any returned bytes cannot be told, so it is not taken for none.
			name: "data that is not a hex string",
			err: jsonRPCError{
				code: 3,
				msg:  "execution reverted",
				data: map[string]interface{}{"message": "reverted"},
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			// messageStatus has an answer ready, which must not be taken.
			b := &statusBridge{statusErr: tt.err, hashStatus: EventStatusNew}

			got, err := DestMessageStatus(&bind.CallOpts{}, b, destMessageStatusEvent())

			require.ErrorContains(t, err, "destBridge.GetMessageStatus")
			assert.Equal(t, tt.err, errors.Unwrap(err))
			assert.Equal(t, EventStatus(0), got)
			assert.Zero(t, b.hashStatusCalls)
		})
	}
}

// Only a revert without data means the bridge has no getMessageStatus. Anything else leaves the
// status unknown, and reading it from messageStatus instead would call a delivered message NEW.
func TestDestMessageStatusReturnsAGetMessageStatusErrorThatIsNotARevert(t *testing.T) {
	tests := []struct {
		name string
		err  error
	}{
		{
			name: "connection refused",
			err:  &net.OpError{Op: "dial", Net: "tcp", Err: errors.New("connect: connection refused")},
		},
		{
			name: "deadline exceeded",
			err:  context.DeadlineExceeded,
		},
		{
			name: "http rate limit",
			err:  rpc.HTTPError{StatusCode: http.StatusTooManyRequests, Status: "429 Too Many Requests"},
		},
		{
			name: "json-rpc rate limit",
			err:  jsonRPCError{code: -32005, msg: "rate limit exceeded"},
		},
		{
			name: "json-rpc internal error",
			err:  jsonRPCError{code: -32603, msg: "internal error"},
		},
		{
			name: "no contract at the address",
			err:  bind.ErrNoCode,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			// messageStatus has an answer ready, which must not be taken.
			b := &statusBridge{statusErr: tt.err, hashStatus: EventStatusNew}

			got, err := DestMessageStatus(&bind.CallOpts{}, b, destMessageStatusEvent())

			require.ErrorContains(t, err, "destBridge.GetMessageStatus")
			// Wrapped rather than flattened: the processor tells a transient failure by its type.
			assert.Equal(t, tt.err, errors.Unwrap(err))
			assert.Equal(t, EventStatus(0), got)
			assert.Zero(t, b.hashStatusCalls)
		})
	}
}

func TestDestMessageStatusReturnsAnErrorOfTheFallbackRead(t *testing.T) {
	// Not even a revert is read as a status here: messageStatus exists on every implementation.
	for _, callErr := range []error{
		&net.OpError{Op: "dial", Net: "tcp", Err: errors.New("connect: connection refused")},
		errReverted,
	} {
		b := &statusBridge{statusErr: errReverted, hashStatusErr: callErr}

		got, err := DestMessageStatus(&bind.CallOpts{}, b, destMessageStatusEvent())

		require.ErrorContains(t, err, "destBridge.MessageStatus")
		assert.Equal(t, callErr, errors.Unwrap(err))
		assert.Equal(t, EventStatus(0), got)
	}
}

// bridgeNode answers eth_call for a bridge. It is served by go-ethereum's RPC server and read
// through its client and the bridge binding, so that a call leaves, and an error arrives, in the
// form they take with a real node.
type bridgeNode struct {
	getMessageStatusOutput hexutil.Bytes
	getMessageStatusErr    error
	messageStatusOutput    hexutil.Bytes

	calls                 []string
	getMessageStatusInput hexutil.Bytes
	messageStatusInput    hexutil.Bytes
}

type ethCallArgs struct {
	Input hexutil.Bytes `json:"input"`
}

func (n *bridgeNode) Call(args ethCallArgs, _ string) (hexutil.Bytes, error) {
	bridgeABI, err := bridge.BridgeMetaData.GetAbi()
	if err != nil {
		return nil, err
	}

	method, err := bridgeABI.MethodById(args.Input)
	if err != nil {
		return nil, err
	}

	n.calls = append(n.calls, method.Name)

	switch method.Name {
	case "getMessageStatus":
		n.getMessageStatusInput = args.Input

		return n.getMessageStatusOutput, n.getMessageStatusErr
	case "messageStatus":
		n.messageStatusInput = args.Input

		return n.messageStatusOutput, nil
	default:
		return nil, fmt.Errorf("unexpected call of %s", method.Name)
	}
}

// revertedCall is the error go-ethereum answers an eth_call with when the call reverts: the
// revert code, and the returned bytes as hex in the data field. A call to a function the contract
// does not have returns none, which reads "0x".
type revertedCall struct {
	data string
}

func (revertedCall) Error() string            { return "execution reverted" }
func (revertedCall) ErrorCode() int           { return 3 }
func (e revertedCall) ErrorData() interface{} { return e.data }

func statusWord(status EventStatus) hexutil.Bytes {
	return common.LeftPadBytes([]byte{byte(status)}, 32)
}

func TestDestMessageStatusAgainstANode(t *testing.T) {
	reason := reasonRevertData(t, "B_SOMETHING")

	tests := []struct {
		name      string
		node      *bridgeNode
		want      EventStatus
		wantErr   string
		wantCalls []string
	}{
		{
			// The delivered message has no messageStatus entry, which is why that is not read.
			name: "bridge with getMessageStatus",
			node: &bridgeNode{
				getMessageStatusOutput: statusWord(EventStatusDone),
				messageStatusOutput:    statusWord(EventStatusNew),
			},
			want:      EventStatusDone,
			wantCalls: []string{"getMessageStatus"},
		},
		{
			name: "bridge without getMessageStatus",
			node: &bridgeNode{
				getMessageStatusErr: revertedCall{data: "0x"},
				messageStatusOutput: statusWord(EventStatusRetriable),
			},
			want:      EventStatusRetriable,
			wantCalls: []string{"getMessageStatus", "messageStatus"},
		},
		{
			// The server leaves the data field out for an error that has no data to give.
			name: "bridge without getMessageStatus, node that sends no data field",
			node: &bridgeNode{
				getMessageStatusErr: codeOnlyError{code: 3, msg: "execution reverted"},
				messageStatusOutput: statusWord(EventStatusRetriable),
			},
			want:      EventStatusRetriable,
			wantCalls: []string{"getMessageStatus", "messageStatus"},
		},
		{
			name: "getMessageStatus that reverts with data",
			node: &bridgeNode{
				getMessageStatusErr: revertedCall{data: reason},
				messageStatusOutput: statusWord(EventStatusNew),
			},
			wantErr:   "destBridge.GetMessageStatus: execution reverted",
			wantCalls: []string{"getMessageStatus"},
		},
		{
			name: "node that cannot answer",
			node: &bridgeNode{
				getMessageStatusErr: errors.New("header not found"),
				messageStatusOutput: statusWord(EventStatusNew),
			},
			wantErr:   "destBridge.GetMessageStatus: header not found",
			wantCalls: []string{"getMessageStatus"},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			server := rpc.NewServer()
			t.Cleanup(server.Stop)
			require.NoError(t, server.RegisterName("eth", tt.node))

			client := ethclient.NewClient(rpc.DialInProc(server))
			t.Cleanup(client.Close)

			destBridge, err := bridge.NewBridge(common.HexToAddress("0x1670000000000000000000000000000000000001"), client)
			require.NoError(t, err)

			event := destMessageStatusEvent()

			got, err := DestMessageStatus(&bind.CallOpts{Context: context.Background()}, destBridge, event)

			if tt.wantErr != "" {
				require.ErrorContains(t, err, tt.wantErr)
			} else {
				require.NoError(t, err)
			}

			assert.Equal(t, tt.want, got)
			assert.Equal(t, tt.wantCalls, tt.node.calls)

			// The call the binding makes is the one the contract defines: its selector, followed by
			// the message encoded as it is for isMessageSent, which takes the same argument.
			bridgeABI, err := bridge.BridgeMetaData.GetAbi()
			require.NoError(t, err)

			isMessageSentInput, err := bridgeABI.Pack("isMessageSent", event.Message)
			require.NoError(t, err)

			wantInput := crypto.Keccak256([]byte(
				"getMessageStatus((uint64,uint64,uint32,address,uint64,address,uint64,address,address,uint256,bytes))",
			))[:4]
			wantInput = append(wantInput, isMessageSentInput[4:]...)
			assert.Equal(t, hexutil.Bytes(wantInput), tt.node.getMessageStatusInput)

			if len(tt.wantCalls) == 2 {
				wantInput = crypto.Keccak256([]byte("messageStatus(bytes32)"))[:4]
				wantInput = append(wantInput, event.MsgHash[:]...)
				assert.Equal(t, hexutil.Bytes(wantInput), tt.node.messageStatusInput)
			}
		})
	}
}
