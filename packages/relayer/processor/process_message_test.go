package processor

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/ethereum-optimism/optimism/op-service/retry"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/rpc"
	"github.com/prometheus/client_golang/prometheus/testutil"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/taikol2"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/encoding"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/proof"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/queue"
)

func Test_sendProcessMessageCall(t *testing.T) {
	p := newTestProcessor(false)

	_, err := p.sendProcessMessageCall(
		context.Background(),
		1,
		&bridge.BridgeMessageSent{
			Message: bridge.IBridgeMessage{
				Id:          1,
				From:        common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
				DestChainId: mock.MockChainID.Uint64(),
				SrcChainId:  mock.MockChainID.Uint64(),
				SrcOwner:    common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
				DestOwner:   common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
				To:          common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
				Value:       big.NewInt(0),
				Fee:         mock.ProcessMessageTx.Cost().Uint64() + 1,
				GasLimit:    1,
				Data:        []byte{},
			},
			Raw: types.Log{
				Address: relayer.ZeroAddress,
				Topics: []common.Hash{
					relayer.ZeroHash,
				},
				Data: []byte{0xff},
			},
		}, []byte{})

	assert.Equal(t, err, errUnprocessable)
}

// receiptTxManager is a mock.TxManager whose Send returns a fixed receipt,
// letting tests control the actual on-chain cost of a processed message.
type receiptTxManager struct {
	mock.TxManager
	receipt *types.Receipt
	err     error
}

func (t *receiptTxManager) Send(ctx context.Context, candidate txmgr.TxCandidate) (*types.Receipt, error) {
	if t.err != nil {
		return nil, t.err
	}

	return t.receipt, nil
}

func messageProcessedLog(
	t *testing.T,
	message bridge.IBridgeMessage,
	stats bridge.BridgeProcessingStats,
) *types.Log {
	t.Helper()

	bridgeABI, err := bridge.BridgeMetaData.GetAbi()
	require.NoError(t, err)

	messageProcessed := bridgeABI.Events["MessageProcessed"]
	data, err := messageProcessed.Inputs.NonIndexed().Pack(message, stats)
	require.NoError(t, err)

	return &types.Log{
		Address: common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
		Topics:  []common.Hash{messageProcessed.ID, common.Hash(mock.SuccessMsgHash)},
		Data:    data,
	}
}
func newProcessMessageEvent(fee uint64) *bridge.BridgeMessageSent {
	return &bridge.BridgeMessageSent{
		MsgHash: mock.SuccessMsgHash,
		Message: bridge.IBridgeMessage{
			Id:          1,
			From:        common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
			DestChainId: mock.MockChainID.Uint64(),
			SrcChainId:  mock.MockChainID.Uint64(),
			SrcOwner:    common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
			DestOwner:   common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
			To:          common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
			Value:       big.NewInt(0),
			Fee:         fee,
			GasLimit:    100000,
			Data:        []byte{},
		},
		Raw: types.Log{
			Address: relayer.ZeroAddress,
			Topics: []common.Hash{
				relayer.ZeroHash,
			},
			Data: []byte{0xff},
		},
	}
}

func Test_sendProcessMessageCall_afterTransactingProfitability(t *testing.T) {
	tests := []struct {
		name                  string
		fee                   uint64
		latestBaseFee         int64
		canonicalBlockBaseFee int64
		receiptBlockBaseFee   int64
		gasUsedInFeeCalc      uint32
		gasUsed               uint64
		effectiveGasPrice     int64
		wantProfitable        bool
	}{
		{
			// The actual cost exceeds the pre-send estimate, but the Bridge's
			// 1_500_000 wei relayer payout covers it.
			name:                  "relayer fee covers actual cost",
			fee:                   200_000_000,
			latestBaseFee:         1_000,
			canonicalBlockBaseFee: 1_000,
			receiptBlockBaseFee:   1_000,
			gasUsedInFeeCalc:      1_000,
			gasUsed:               1_500,
			effectiveGasPrice:     1_000,
			wantProfitable:        true,
		},
		{
			// The Bridge pays (maxFee + baseFee) / 2 =
			// (1_000_000 + 100_000) / 2 = 550_000 wei. That is less than
			// the 1_000_000 wei transaction cost even though the fee cap covers it.
			// The canonical block at the same number has a different base fee,
			// modeling a reorg between receipt retrieval and profitability evaluation.
			name:                  "fee cap covers actual cost but relayer fee does not",
			fee:                   100_000_000,
			latestBaseFee:         100,
			canonicalBlockBaseFee: 1_000,
			receiptBlockBaseFee:   100,
			gasUsedInFeeCalc:      1_000,
			gasUsed:               1_000,
			effectiveGasPrice:     1_000,
			wantProfitable:        false,
		},
		{
			// The transaction cost is larger than uint64. It must remain
			// unprofitable instead of wrapping below the relayer fee.
			name:                  "actual cost exceeds uint64",
			fee:                   ^uint64(0),
			latestBaseFee:         1,
			canonicalBlockBaseFee: 1,
			receiptBlockBaseFee:   1,
			gasUsedInFeeCalc:      ^uint32(0),
			gasUsed:               ^uint64(0),
			effectiveGasPrice:     2,
			wantProfitable:        false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			event := newProcessMessageEvent(tt.fee)
			receiptBlockHash := common.HexToHash("0x1234")
			receipt := &types.Receipt{
				Status:            types.ReceiptStatusSuccessful,
				GasUsed:           tt.gasUsed,
				EffectiveGasPrice: big.NewInt(tt.effectiveGasPrice),
				BlockHash:         receiptBlockHash,
				BlockNumber:       big.NewInt(1),
			}
			receipt.Logs = []*types.Log{messageProcessedLog(t, event.Message, bridge.BridgeProcessingStats{
				GasUsedInFeeCalc:   tt.gasUsedInFeeCalc,
				ProcessedByRelayer: true,
			})}

			p := newTestProcessor(true)
			p.destEthClient = &profitabilityEthClient{
				EthClient:        &mock.EthClient{},
				receiptBlockHash: receiptBlockHash,
				latestBlock: processorBlockWithBaseFee(
					big.NewInt(tt.latestBaseFee),
				),
				canonicalBlock: processorBlockWithBaseFee(
					big.NewInt(tt.canonicalBlockBaseFee),
				),
				receiptBlockHeader: processorHeaderWithBaseFee(
					big.NewInt(tt.receiptBlockBaseFee),
				),
			}
			p.txmgr = &receiptTxManager{receipt: receipt}

			profBefore := testutil.ToFloat64(relayer.ProfitableMessageAfterTransacting)
			unprofBefore := testutil.ToFloat64(relayer.UnprofitableMessageAfterTransacting)

			_, err := p.sendProcessMessageCall(context.Background(), 1, event, []byte{})
			require.NoError(t, err)

			profDelta := testutil.ToFloat64(relayer.ProfitableMessageAfterTransacting) - profBefore
			unprofDelta := testutil.ToFloat64(relayer.UnprofitableMessageAfterTransacting) - unprofBefore

			if tt.wantProfitable {
				assert.Equal(t, float64(1), profDelta)
				assert.Equal(t, float64(0), unprofDelta)
			} else {
				assert.Equal(t, float64(0), profDelta)
				assert.Equal(t, float64(1), unprofDelta)
			}
		})
	}
}

func Test_sendProcessMessageCall_afterTransactingProfitabilityEvaluationErrors(t *testing.T) {
	tests := []struct {
		name              string
		effectiveGasPrice *big.Int
	}{
		{
			name: "missing effective gas price",
		},
		{
			name:              "missing MessageProcessed event",
			effectiveGasPrice: big.NewInt(1),
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p := newTestProcessor(true)
			p.txmgr = &receiptTxManager{receipt: &types.Receipt{
				Status:            types.ReceiptStatusSuccessful,
				GasUsed:           1,
				EffectiveGasPrice: tt.effectiveGasPrice,
			}}

			before := testutil.ToFloat64(relayer.AfterTransactingProfitabilityEvaluationErrors)

			_, err := p.sendProcessMessageCall(
				context.Background(),
				1,
				newProcessMessageEvent(100_000_000),
				[]byte{},
			)
			require.NoError(t, err)

			after := testutil.ToFloat64(relayer.AfterTransactingProfitabilityEvaluationErrors)
			assert.Equal(t, float64(1), after-before)
		})
	}
}

func Test_sendProcessMessageCall_afterTransactingProfitabilitySkipsNilReceiptLogs(t *testing.T) {
	p := newTestProcessor(true)
	p.txmgr = &receiptTxManager{receipt: &types.Receipt{
		Status:            types.ReceiptStatusSuccessful,
		GasUsed:           1,
		EffectiveGasPrice: big.NewInt(1),
		Logs:              []*types.Log{nil},
	}}

	before := testutil.ToFloat64(relayer.AfterTransactingProfitabilityEvaluationErrors)

	_, err := p.sendProcessMessageCall(
		context.Background(),
		1,
		newProcessMessageEvent(100_000_000),
		[]byte{},
	)
	require.NoError(t, err)

	after := testutil.ToFloat64(relayer.AfterTransactingProfitabilityEvaluationErrors)
	assert.Equal(t, float64(1), after-before)
}

// candidateTxManager records the candidate it is asked to send.
type candidateTxManager struct {
	mock.TxManager
	candidate *txmgr.TxCandidate
}

func (t *candidateTxManager) Send(ctx context.Context, candidate txmgr.TxCandidate) (*types.Receipt, error) {
	t.candidate = &candidate

	return &types.Receipt{Status: types.ReceiptStatusSuccessful}, nil
}

// estimateGasEthClient returns a fixed eth_estimateGas result.
type estimateGasEthClient struct {
	*mock.EthClient
	estimatedGas  uint64
	blockGasLimit uint64
	err           error
	estimateCalls int
}

func (c *estimateGasEthClient) EstimateGas(ctx context.Context, msg ethereum.CallMsg) (uint64, error) {
	c.estimateCalls++

	return c.estimatedGas, c.err
}

func (c *estimateGasEthClient) BlockByNumber(ctx context.Context, number *big.Int) (*types.Block, error) {
	block, err := c.EthClient.BlockByNumber(ctx, number)
	if err != nil {
		return block, err
	}

	header := block.Header()
	header.GasLimit = c.blockGasLimit

	if header.GasLimit == 0 {
		header.GasLimit = 30_000_000
	}

	return types.NewBlockWithHeader(header), nil
}

func Test_sendProcessMessageCall_gasLimit(t *testing.T) {
	// newProcessMessageEvent has a 100_000 message gas limit and an EOA recipient,
	// so the padded limit is 105_000. The cost per gas is 2 * baseFee + 100.
	tests := []struct {
		name           string
		profitableOnly bool
		fee            uint64
		estimatedGas   uint64
		blockGasLimit  uint64
		estimateErr    error
		wantGasLimit   uint64
		wantErr        error
	}{
		{
			name:         "estimate below the padded limit keeps the padded limit",
			fee:          100_000_000,
			estimatedGas: 90_000,
			wantGasLimit: 105_000,
		},
		{
			name:         "estimate above the padded limit is buffered",
			fee:          100_000_000,
			estimatedGas: 1_000_000,
			wantGasLimit: 1_100_000,
		},
		{
			name:        "transient estimate error is returned without sending",
			fee:         100_000_000,
			estimateErr: context.DeadlineExceeded,
			wantErr:     context.DeadlineExceeded,
		},
		{
			name:         "non profitable only still buffers an estimate that fits",
			fee:          1,
			estimatedGas: 100_000,
			wantGasLimit: 110_000,
		},
		{
			name:           "profitable only keeps padded limit when the estimate equals it",
			profitableOnly: true,
			fee:            1_000_000_000,
			estimatedGas:   105_000,
			wantGasLimit:   105_000,
		},
		{
			name:          "buffer stays within the destination block gas limit",
			fee:           100_000_000,
			estimatedGas:  1_000_000,
			blockGasLimit: 1_050_000,
			wantGasLimit:  1_050_000,
		},
		{
			name:          "an estimate above the sampled block limit can be retried",
			fee:           100_000_000,
			estimatedGas:  1_100_000,
			blockGasLimit: 1_050_000,
			wantErr:       errEstimateExceedsBlockGasLimit,
		},
		{
			name:          "estimate equal to the block gas limit is sent at the limit",
			fee:           100_000_000,
			estimatedGas:  1_050_000,
			blockGasLimit: 1_050_000,
			wantGasLimit:  1_050_000,
		},
		{
			// The padded limit is sent unchanged when it covers the estimate, so it is clamped too.
			name:           "profitable only padded limit stays within the destination block gas limit",
			profitableOnly: true,
			fee:            1_000_000_000,
			estimatedGas:   90_000,
			blockGasLimit:  100_000,
			wantGasLimit:   100_000,
		},
		{
			name:          "padded limit also stays within the destination block gas limit",
			fee:           100_000_000,
			estimatedGas:  90_000,
			blockGasLimit: 100_000,
			wantGasLimit:  100_000,
		},
		{
			name:         "buffer stays within the Osaka cap when the estimate fits",
			fee:          100_000_000,
			estimatedGas: 16_000_000,
			wantGasLimit: 16_777_216,
		},
		{
			name:         "estimate above the Osaka cap still gets headroom",
			fee:          100_000_000,
			estimatedGas: 17_000_000,
			wantGasLimit: 18_700_000,
		},
		{
			name:           "profitable only keeps the affordable padded limit when the estimate fits",
			profitableOnly: true,
			fee:            10_800_000,
			estimatedGas:   100_000,
			wantGasLimit:   105_000,
		},
		{
			name:           "profitable at the raised limit",
			profitableOnly: true,
			fee:            1_000_000_000,
			estimatedGas:   1_000_000,
			wantGasLimit:   1_100_000,
		},
		{
			// The fee covers the padded limit but not the buffered estimate.
			name:           "unprofitable at the raised limit",
			profitableOnly: true,
			fee:            51_000_000,
			estimatedGas:   1_000_000,
			wantErr:        relayer.ErrUnprofitable,
		},
		{
			name:           "failed estimate is an error when profitable only",
			profitableOnly: true,
			fee:            1_000_000_000,
			estimateErr:    errEstimate,
			wantErr:        errEstimate,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p := newTestProcessor(tt.profitableOnly)
			p.destEthClient = &estimateGasEthClient{
				EthClient:     &mock.EthClient{},
				estimatedGas:  tt.estimatedGas,
				blockGasLimit: tt.blockGasLimit,
				err:           tt.estimateErr,
			}
			txManager := &candidateTxManager{}
			p.txmgr = txManager

			_, err := p.sendProcessMessageCall(
				context.Background(),
				1,
				newProcessMessageEvent(tt.fee),
				[]byte{},
			)

			if tt.wantErr != nil {
				require.ErrorIs(t, err, tt.wantErr)
				assert.Nil(t, txManager.candidate)

				if errors.Is(tt.wantErr, context.DeadlineExceeded) || errors.Is(tt.wantErr, errEstimateExceedsBlockGasLimit) {
					assert.True(t, isTransientProcessMessageError(err))
				}

				return
			}

			require.NoError(t, err)
			require.NotNil(t, txManager.candidate)
			assert.Equal(t, tt.wantGasLimit, txManager.candidate.GasLimit)
		})
	}
}

var errEstimate = errors.New("estimate failed")

// An estimate the endpoint failed to answer is retried in both modes; one the node answered
// with a revert is not.
func Test_sendProcessMessageCall_estimateErrorRetryability(t *testing.T) {
	tests := []struct {
		name          string
		err           error
		wantTransient bool
	}{
		{name: "rate limited", err: rpc.HTTPError{StatusCode: 429, Status: "429 Too Many Requests"}, wantTransient: true},
		{name: "bad gateway", err: rpc.HTTPError{StatusCode: 502, Status: "502 Bad Gateway"}, wantTransient: true},
		{name: "connection closed", err: io.EOF, wantTransient: true},
		{name: "reverted", err: errors.New("execution reverted"), wantTransient: false},
		{name: "out of quota", err: signalProofRevert("0x51d8fe3a"), wantTransient: true}, // QM_OUT_OF_QUOTA()
	}

	for _, profitableOnly := range []bool{false, true} {
		for _, tt := range tests {
			t.Run(fmt.Sprintf("%s/profitableOnly=%v", tt.name, profitableOnly), func(t *testing.T) {
				p := newTestProcessor(profitableOnly)
				p.destEthClient = &estimateGasEthClient{EthClient: &mock.EthClient{}, err: tt.err}
				txManager := &candidateTxManager{}
				p.txmgr = txManager

				_, err := p.sendProcessMessageCall(context.Background(), 1, newProcessMessageEvent(1_000_000_000), []byte{})

				require.Error(t, err)
				assert.Equal(t, tt.wantTransient, isTransientProcessMessageError(err))
				assert.Nil(t, txManager.candidate)
			})
		}
	}
}

// A message claimed while the proof was generated must be acked, not estimated: its
// estimate reverts, and returning that error would dead-letter the message.
func Test_sendProcessMessageCall_claimedMessageIsUnprocessableWithoutEstimating(t *testing.T) {
	for _, profitableOnly := range []bool{false, true} {
		t.Run(fmt.Sprintf("profitableOnly=%v", profitableOnly), func(t *testing.T) {
			p := newTestProcessor(profitableOnly)
			ethClient := &estimateGasEthClient{
				EthClient: &mock.EthClient{},
				err:       errors.New("execution reverted"),
			}
			p.destEthClient = ethClient
			txManager := &candidateTxManager{}
			p.txmgr = txManager

			// The mock bridge reports every hash other than SuccessMsgHash or FailSignal as DONE.
			event := newProcessMessageEvent(1_000_000_000)
			event.MsgHash = [32]byte{0x3}

			_, err := p.sendProcessMessageCall(context.Background(), 1, event, []byte{})

			require.ErrorIs(t, err, errUnprocessable)
			assert.Zero(t, ethClient.estimateCalls)
			assert.Nil(t, txManager.candidate)
		})
	}
}

func Test_relayerFeeFromReceipt_timesOutHeaderLookup(t *testing.T) {
	event := newProcessMessageEvent(100_000_000)
	receipt := &types.Receipt{
		BlockHash: common.HexToHash("0x1234"),
		Logs: []*types.Log{messageProcessedLog(t, event.Message, bridge.BridgeProcessingStats{
			GasUsedInFeeCalc:   1,
			ProcessedByRelayer: true,
		})},
	}

	p := newTestProcessor(true)
	p.ethClientTimeout = 10 * time.Millisecond
	p.destEthClient = &blockingHeaderEthClient{EthClient: &mock.EthClient{}}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	watchdog := time.AfterFunc(250*time.Millisecond, cancel)
	defer watchdog.Stop()

	_, err := p.relayerFeeFromReceipt(ctx, receipt, event)
	require.ErrorIs(t, err, context.DeadlineExceeded)
}

func TestGetBaseFee_Layer2UsesHeaderBaseFee(t *testing.T) {
	p := newTestProcessor(false)
	p.taikoL2 = &taikol2.TaikoL2{}
	p.destEthClient = &blockByNumberEthClient{
		EthClient: &mock.EthClient{},
		block:     processorBlockWithBaseFee(big.NewInt(123)),
	}

	got, _, err := p.getBaseFeeAndBlockGasLimit(context.Background())

	assert.NoError(t, err)
	assert.Equal(t, big.NewInt(123), got)
}

func TestGetBaseFee_Layer2MissingBaseFeeFails(t *testing.T) {
	p := newTestProcessor(false)
	p.taikoL2 = &taikol2.TaikoL2{}
	p.destEthClient = &blockByNumberEthClient{EthClient: &mock.EthClient{}, block: processorBlockWithBaseFee(nil)}

	got, _, err := p.getBaseFeeAndBlockGasLimit(context.Background())

	assert.Nil(t, got)
	assert.ErrorIs(t, err, relayer.ErrMissingDestBaseFee)
}

func TestSaveMessageStatusChangedEventSkipsLogsWithoutTopics(t *testing.T) {
	p := newTestProcessor(false)

	err := p.saveMessageStatusChangedEvent(
		context.Background(),
		&types.Receipt{
			TxHash: relayer.ZeroHash,
			Logs: []*types.Log{
				{},
			},
		},
		&bridge.BridgeMessageSent{
			Message: bridge.IBridgeMessage{
				SrcChainId:  mock.MockChainID.Uint64(),
				DestChainId: mock.MockChainID.Uint64(),
				SrcOwner:    common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
			},
			MsgHash: relayer.ZeroHash,
			Raw: types.Log{
				BlockNumber: 1,
			},
		},
	)

	assert.Nil(t, err)
}

func Test_ProcessMessage_messageUnprocessable(t *testing.T) {
	p := newTestProcessor(true)
	body := &queue.QueueMessageSentBody{
		Event: &bridge.BridgeMessageSent{
			Message: bridge.IBridgeMessage{
				GasLimit:   1,
				SrcChainId: mock.MockChainID.Uint64(),
				Id:         1,
			},
			Raw: types.Log{
				Address: relayer.ZeroAddress,
				Topics: []common.Hash{
					relayer.ZeroHash,
				},
				Data: []byte{0xff},
			},
		},
		ID: 0,
	}

	marshalled, err := json.Marshal(body)
	assert.Nil(t, err)

	msg := queue.Message{
		Body: marshalled,
	}

	shouldRequeue, _, err := p.processMessage(context.Background(), msg)

	assert.Nil(t, err)

	assert.Equal(t, false, shouldRequeue)
}

func Test_ProcessMessage_unprofitable(t *testing.T) {
	p := newTestProcessor(true)

	body := queue.QueueMessageSentBody{
		Event: &bridge.BridgeMessageSent{
			Message: bridge.IBridgeMessage{
				Id:          1,
				From:        common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
				DestChainId: mock.MockChainID.Uint64(),
				SrcChainId:  mock.MockChainID.Uint64(),
				SrcOwner:    common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
				DestOwner:   common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
				To:          common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
				Value:       big.NewInt(0),
				GasLimit:    600000,
				Fee:         1,
				Data:        []byte{},
			},
			MsgHash: mock.SuccessMsgHash,
			Raw: types.Log{
				Address: relayer.ZeroAddress,
				Topics: []common.Hash{
					relayer.ZeroHash,
				},
				Data: []byte{0xff},
			},
		},
		ID: 0,
	}

	marshalled, err := json.Marshal(body)
	assert.Nil(t, err)

	msg := queue.Message{
		Body: marshalled,
	}

	shouldRequeue, _, err := p.processMessage(context.Background(), msg)

	assert.Equal(
		t,
		err,
		relayer.ErrUnprofitable,
	)

	assert.False(t, shouldRequeue)
}

// erc20MessageData encodes the payload that an ERC20Vault puts in Message.Data.
func erc20MessageData(t *testing.T, token common.Address, amount *big.Int) []byte {
	t.Helper()

	newType := func(name string, components ...abi.ArgumentMarshaling) abi.Argument {
		argType, err := abi.NewType(name, "", components)
		require.NoError(t, err)

		return abi.Argument{Type: argType}
	}

	payload, err := abi.Arguments{
		newType("tuple",
			abi.ArgumentMarshaling{Name: "chainId", Type: "uint64"},
			abi.ArgumentMarshaling{Name: "addr", Type: "address"},
			abi.ArgumentMarshaling{Name: "decimals", Type: "uint8"},
			abi.ArgumentMarshaling{Name: "symbol", Type: "string"},
			abi.ArgumentMarshaling{Name: "name", Type: "string"},
		),
		newType("address"),
		newType("address"),
		newType("uint256"),
	}.Pack(
		relayer.CanonicalERC20{ChainId: 1, Addr: token, Decimals: 18, Symbol: "TEST", Name: "Test"},
		common.HexToAddress("0x1"),
		common.HexToAddress("0x2"),
		amount,
	)
	require.NoError(t, err)

	data, err := abi.Arguments{newType("bytes")}.Pack(payload)
	require.NoError(t, err)

	return append(common.Hex2Bytes("7f07c947"), data...)
}

// queuedCopy is the event as the indexer publishes it.
func queuedCopy(t *testing.T, event *bridge.BridgeMessageSent) queue.Message {
	t.Helper()

	body, err := json.Marshal(queue.QueueMessageSentBody{Event: event, ID: 1})
	require.NoError(t, err)

	return queue.Message{Body: body}
}

// Anyone can call Bridge.sendMessage with the data of an ERC20 send, and claiming that message
// releases no token.
func TestProcessMessageIgnoresATokenPayloadThatTheVaultDidNotSend(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p := newTestProcessor(false)
		p.cfg.DestERC20VaultAddress = common.HexToAddress("0x20")
		p.destQuotaManager = &stubQuotaManager{
			available: big.NewInt(1000),
			full:      big.NewInt(1000),
			period:    big.NewInt(86_400),
		}
		txManager := &candidateTxManager{}
		p.txmgr = txManager

		event := newProcessMessageEvent(1)
		event.Message.To = p.cfg.DestERC20VaultAddress
		event.Message.Data = erc20MessageData(t, common.HexToAddress("0x30"), big.NewInt(1001))

		start := time.Now()
		_, _, err := p.processMessage(t.Context(), queuedCopy(t, event))

		require.NoError(t, err)
		assert.Zero(t, time.Since(start))
		assert.NotNil(t, txManager.candidate)
	})
}

func TestProcessMessageParksAClaimUntilTheQuotaRefills(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		quota := &stubQuotaManager{
			available: big.NewInt(1000),
			full:      big.NewInt(5000),
			period:    big.NewInt(86_400),
		}
		p := newTestProcessor(false)
		p.destQuotaManager = quota
		txManager := &candidateTxManager{}
		p.txmgr = txManager
		q := &recordingQueue{}
		p.queue = q

		event := newProcessMessageEvent(1)
		event.Message.Value = big.NewInt(2000)

		start := time.Now()
		msg := queuedCopy(t, event)
		requeue, retries, err := p.processMessage(t.Context(), msg)
		p.handleProcessMessageResult(t.Context(), msg, requeue, retries, err)

		assert.Zero(t, time.Since(start), "a claim that waits for quota must not hold its delivery")
		require.Equal(t, p.queueName()+"-transient", q.publishedQueue)
		assert.Equal(t, 1, q.acked)
		assert.Nil(t, txManager.candidate)

		quota.available = big.NewInt(2001)

		_, _, err = p.processMessage(t.Context(), queue.Message{Body: q.publishedBody})
		require.NoError(t, err)
		assert.NotNil(t, txManager.candidate)
	})
}

func TestProcessMessageDropsCopiesOnlyWhileTheMessageIsParked(t *testing.T) {
	event := newProcessMessageEvent(1)
	event.Message.Value = big.NewInt(2000)

	// park returns a processor that has just parked the event, and a function that delivers a
	// message and reports whether it was parked.
	park := func(t *testing.T, ackErr error) (*Processor, *recordingQueue, func(queue.Message) bool) {
		t.Helper()

		p := newTestProcessor(false)
		p.destQuotaManager = &stubQuotaManager{
			available: big.NewInt(1000),
			full:      big.NewInt(5000),
			period:    big.NewInt(86_400),
		}
		q := &recordingQueue{ackErr: ackErr}
		p.queue = q

		deliver := func(msg queue.Message) bool {
			q.publishedBody = nil
			requeue, retries, err := p.processMessage(t.Context(), msg)
			p.handleProcessMessageResult(t.Context(), msg, requeue, retries, err)

			return q.publishedBody != nil
		}

		require.True(t, deliver(queuedCopy(t, event)))

		return p, q, deliver
	}

	t.Run("while the message is parked", func(t *testing.T) {
		_, q, deliver := park(t, nil)
		parked := queue.Message{Body: q.publishedBody}

		assert.False(t, deliver(queuedCopy(t, event)))
		assert.True(t, deliver(parked), "the parked message itself must be checked again")
		assert.False(t, deliver(parked), "an older retry must not displace the next one")
		assert.False(t, deliver(queuedCopy(t, event)))
		assert.Equal(t, 5, q.acked)
	})

	t.Run("after the parked message returned and failed", func(t *testing.T) {
		p, q, deliver := park(t, nil)
		parked := queue.Message{Body: q.publishedBody}

		quota := p.destQuotaManager
		p.destQuotaManager = &stubQuotaManager{availableErr: errors.New("execution reverted")}

		assert.False(t, deliver(parked))

		p.destQuotaManager = quota

		assert.True(t, deliver(queuedCopy(t, event)))
	})

	t.Run("while publishing the retry", func(t *testing.T) {
		_, q, deliver := park(t, nil)
		q.beforePublish = func() {
			q.beforePublish = nil

			assert.False(t, deliver(queuedCopy(t, event)))
		}

		assert.True(t, deliver(queue.Message{Body: q.publishedBody}))
		assert.Equal(t, 3, q.acked)
	})

	t.Run("after the retry was lost", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			_, q, deliver := park(t, nil)

			time.Sleep(30 * time.Second)
			require.True(t, deliver(queue.Message{Body: q.publishedBody}))

			time.Sleep(31 * time.Second)
			assert.False(t, deliver(queuedCopy(t, event)))
			time.Sleep(30 * time.Second)
			assert.True(t, deliver(queuedCopy(t, event)))
		})
	})

	t.Run("after publish failed", func(t *testing.T) {
		_, q, deliver := park(t, nil)
		q.publishErr = errors.New("channel closed")
		deliver(queue.Message{Body: q.publishedBody})
		require.True(t, q.requeued)

		q.publishErr = nil

		assert.True(t, deliver(queuedCopy(t, event)))
	})

	t.Run("after the ack failed", func(t *testing.T) {
		_, _, deliver := park(t, errors.New("channel closed"))

		assert.True(t, deliver(queuedCopy(t, event)))
	})

	t.Run("after a new subscription", func(t *testing.T) {
		p, _, deliver := park(t, nil)

		require.NoError(t, p.subscribe(t.Context()))
		assert.True(t, deliver(queuedCopy(t, event)))
	})

	t.Run("after a reorg replaced the source transaction", func(t *testing.T) {
		_, _, deliver := park(t, nil)

		replacement := *event
		replacement.Raw.TxHash = common.HexToHash("0xa2")

		assert.True(t, deliver(queuedCopy(t, &replacement)))
		assert.False(t, deliver(queuedCopy(t, event)))
	})
}

type pausedBridge struct {
	mock.Bridge

	paused bool
}

func (b *pausedBridge) Paused(*bind.CallOpts) (bool, error) {
	return b.paused, nil
}

func TestProcessMessageParksAClaimUntilTheBridgeIsUnpaused(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p := newTestProcessor(false)
		destBridge := &pausedBridge{paused: true}
		p.destBridge = destBridge
		txManager := &candidateTxManager{}
		p.txmgr = txManager
		q := &recordingQueue{}
		p.queue = q

		msg := queuedCopy(t, newProcessMessageEvent(1))

		// A pause can outlast any number of attempts, so the retry limit must not apply.
		for attempt := 1; attempt <= int(p.maxMessageRetries)+1; attempt++ {
			requeue, retries, err := p.processMessage(t.Context(), msg)
			p.handleProcessMessageResult(t.Context(), msg, requeue, retries, err)

			require.Equal(t, p.queueName()+"-transient", q.publishedQueue)
			require.Equal(t, attempt, q.acked)
			require.Zero(t, q.nacked)
			require.Nil(t, txManager.candidate)

			msg = queue.Message{Body: q.publishedBody}
		}

		destBridge.paused = false

		_, _, err := p.processMessage(t.Context(), msg)
		require.NoError(t, err)
		assert.NotNil(t, txManager.candidate)
	})
}

// A reorg or a recovery can move the source transaction to another block after its message was queued.
func TestProcessMessageProvesTheBlockThatHoldsTheTransactionNow(t *testing.T) {
	const current = 9 // the block of the mock receipt

	for _, queued := range []uint64{current - 4, current, current + 141} {
		t.Run(fmt.Sprintf("queued at block %d", queued), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				start := time.Now()
				p := newTestProcessor(false)
				p.eventRepo = &mock.EventRepository{CheckpointSyncedEventByBlockNumberOrGreaterFunc: func(
					_ context.Context, _, _, block uint64,
				) (*relayer.Event, error) {
					synced := uint64(current - 1)
					if time.Since(start) >= 30*time.Second {
						synced = current
					}

					if synced < block {
						return nil, nil
					}

					return &relayer.Event{BlockID: synced}, nil
				}}
				txManager := &candidateTxManager{}
				p.txmgr = txManager

				event := newProcessMessageEvent(1)
				event.Raw.BlockNumber = queued

				ctx, cancel := context.WithTimeout(t.Context(), time.Hour)
				defer cancel()

				_, _, err := p.processMessage(ctx, queuedCopy(t, event))
				require.NoError(t, err)
				assert.NotNil(t, txManager.candidate)
				assert.Equal(t, 30*time.Second, time.Since(start))
			})
		})
	}
}

// movingTransaction is a source chain that has moved the transaction once the claim reads its checkpoint.
type movingTransaction struct {
	mock.EthClient
	receipt *types.Receipt
}

func (c *movingTransaction) TransactionReceipt(context.Context, common.Hash) (*types.Receipt, error) {
	if c.receipt == nil {
		return nil, ethereum.NotFound
	}

	return c.receipt, nil
}

// noProof has no signal in any block.
type noProof struct {
	mock.Caller
}

func (c *noProof) CallContext(_ context.Context, result any, _ string, _ ...any) error {
	result.(*proof.StorageProof).StorageProof = []proof.StorageResult{{Value: proof.Bytes{0}}}
	return nil
}

func TestProcessMessageRetriesAClaimWhoseTransactionMovedMeanwhile(t *testing.T) {
	receipt := func(number int64, hash string) *types.Receipt {
		return &types.Receipt{BlockNumber: big.NewInt(number), BlockHash: common.HexToHash(hash)}
	}

	for name, tt := range map[string]struct {
		later *types.Receipt
		retry bool
	}{
		"the same block":                   {receipt(9, "0xa"), false},
		"a higher block":                   {receipt(10, "0xb"), true},
		"another block at the same height": {receipt(9, "0xb"), true},
		"no block":                         {nil, true},
	} {
		t.Run(name, func(t *testing.T) {
			p := newTestProcessor(false)
			source := &movingTransaction{receipt: receipt(9, "0xa")}
			messages := &recordingQueue{}
			p.srcEthClient, p.srcCaller, p.queue = source, &noProof{}, messages
			p.eventRepo = &mock.EventRepository{CheckpointSyncedEventByBlockNumberOrGreaterFunc: func(
				_ context.Context, _, _, block uint64,
			) (*relayer.Event, error) {
				source.receipt = tt.later
				return &relayer.Event{BlockID: block}, nil
			}}

			msg := queuedCopy(t, newProcessMessageEvent(1))
			requeue, retried, err := p.processMessage(t.Context(), msg)
			require.ErrorContains(t, err, "missing or empty signal storage proof")
			assert.Equal(t, tt.retry, errors.Is(err, proof.ErrProofUnavailable))

			p.handleProcessMessageResult(t.Context(), msg, requeue, retried, err)
			assert.Equal(t, tt.retry, messages.publishedQueue != "")
			assert.Equal(t, tt.retry, messages.nacked == 0)
		})
	}
}

// unreceived is a bridge that does not accept the proof of any message.
type unreceived struct {
	mock.Bridge
}

func (b *unreceived) IsMessageReceived(*bind.CallOpts, bridge.IBridgeMessage, []byte) (bool, error) {
	return false, nil
}

func TestProcessMessageRetriesAMovedTransactionOnlyIfTheProofFailed(t *testing.T) {
	for name, tt := range map[string]struct {
		destBridge relayer.Bridge
		want       error
		retry      bool
	}{
		"the bridge rejects the proof": {&unreceived{}, errMessageNotReceived, true},
		"the message has no fee":       {&mock.Bridge{}, errImpossible, false},
	} {
		t.Run(name, func(t *testing.T) {
			p := newTestProcessor(true)
			source := &movingTransaction{receipt: &types.Receipt{BlockNumber: big.NewInt(9)}}
			messages := &recordingQueue{}
			p.srcEthClient, p.destBridge, p.queue = source, tt.destBridge, messages
			p.eventRepo = &mock.EventRepository{CheckpointSyncedEventByBlockNumberOrGreaterFunc: func(
				_ context.Context, _, _, block uint64,
			) (*relayer.Event, error) {
				source.receipt = nil
				return &relayer.Event{BlockID: block}, nil
			}}

			msg := queuedCopy(t, newProcessMessageEvent(0))
			requeue, retried, err := p.processMessage(t.Context(), msg)
			require.ErrorIs(t, err, tt.want)

			p.handleProcessMessageResult(t.Context(), msg, requeue, retried, err)
			assert.Equal(t, tt.retry, messages.publishedQueue != "")
			assert.Equal(t, tt.retry, messages.nacked == 0)
		})
	}
}

func TestProcessMessageAcksAClaimAboveTheFullQuota(t *testing.T) {
	p := newTestProcessor(false)
	p.destQuotaManager = &stubQuotaManager{
		available: big.NewInt(1000),
		full:      big.NewInt(1000),
		period:    big.NewInt(86_400),
	}
	q := &recordingQueue{}
	p.queue = q

	event := newProcessMessageEvent(1)
	event.Message.Value = big.NewInt(2000)

	msg := queuedCopy(t, event)
	requeue, retries, err := p.processMessage(t.Context(), msg)
	p.handleProcessMessageResult(t.Context(), msg, requeue, retries, err)

	assert.Equal(t, 1, q.acked)
	assert.Empty(t, q.publishedQueue)
}

func TestGenerateEncodedSignalProofUsesDestChainCheckpoint(t *testing.T) {
	const (
		srcChainID  = uint64(1)
		destChainID = uint64(2)
	)

	repo := mock.NewEventRepository()
	repo.CheckpointSyncedEventByBlockNumberOrGreaterFunc = func(
		ctx context.Context,
		chainID uint64,
		syncedChainID uint64,
		blockNumber uint64,
	) (*relayer.Event, error) {
		if chainID != destChainID || syncedChainID != srcChainID {
			return nil, errors.New("unexpected chain IDs")
		}

		return &relayer.Event{BlockID: 10}, nil
	}

	ethClient := &mock.EthClient{}
	prover, err := proof.New(ethClient)
	assert.Nil(t, err)

	caller := &recordingCaller{}

	p := &Processor{
		eventRepo:               repo,
		srcChainId:              big.NewInt(int64(srcChainID)),
		destChainId:             big.NewInt(int64(destChainID)),
		srcEthClient:            ethClient,
		srcCaller:               caller,
		prover:                  prover,
		srcSignalService:        &mock.SignalService{},
		srcSignalServiceAddress: common.HexToAddress("0x0000000000000000000000000000000000000001"),
		ethClientTimeout:        time.Second,
	}

	event := &bridge.BridgeMessageSent{
		MsgHash: [32]byte{0x01},
		Message: bridge.IBridgeMessage{
			SrcChainId:  srcChainID,
			DestChainId: destChainID,
			From:        common.HexToAddress("0x0000000000000000000000000000000000000002"),
			SrcOwner:    common.HexToAddress("0x0000000000000000000000000000000000000002"),
			DestOwner:   common.HexToAddress("0x0000000000000000000000000000000000000002"),
			To:          common.HexToAddress("0x0000000000000000000000000000000000000002"),
			GasLimit:    1,
		},
		Raw: types.Log{
			Address:     common.HexToAddress("0x0000000000000000000000000000000000000003"),
			BlockNumber: 1,
		},
	}

	_, err = p.generateEncodedSignalProof(context.Background(), event)
	assert.Nil(t, err)
	// The proof is built at the checkpoint the wait found.
	assert.Equal(t, []any{"0xa"}, caller.blocks)
}

type blockByNumberEthClient struct {
	*mock.EthClient
	block *types.Block
}

type profitabilityEthClient struct {
	*mock.EthClient
	latestBlock        *types.Block
	canonicalBlock     *types.Block
	receiptBlockHash   common.Hash
	receiptBlockHeader *types.Header
}

type blockingHeaderEthClient struct {
	*mock.EthClient
}

func (c *blockingHeaderEthClient) HeaderByHash(ctx context.Context, hash common.Hash) (*types.Header, error) {
	<-ctx.Done()

	return nil, ctx.Err()
}

func (c *profitabilityEthClient) BlockByNumber(ctx context.Context, number *big.Int) (*types.Block, error) {
	if number == nil {
		return c.latestBlock, nil
	}

	return c.canonicalBlock, nil
}

func (c *profitabilityEthClient) HeaderByHash(ctx context.Context, hash common.Hash) (*types.Header, error) {
	if hash != c.receiptBlockHash {
		return nil, errors.New("unexpected receipt block hash")
	}

	return c.receiptBlockHeader, nil
}

func (c *blockByNumberEthClient) BlockByNumber(ctx context.Context, number *big.Int) (*types.Block, error) {
	return c.block, nil
}

func processorBlockWithBaseFee(baseFee *big.Int) *types.Block {
	return types.NewBlockWithHeader(processorHeaderWithBaseFee(baseFee))
}

func processorHeaderWithBaseFee(baseFee *big.Int) *types.Header {
	header := *mock.Header
	header.BaseFee = baseFee

	return &header
}

// msgStatusErrBridge fails the message status read, as an unreachable destination node would.
type msgStatusErrBridge struct {
	mock.Bridge
	err error
}

func (b *msgStatusErrBridge) MessageStatus(_ *bind.CallOpts, _ [32]byte) (uint8, error) {
	return 0, b.err
}

func Test_eventStatusFromMsgHash(t *testing.T) {
	p := newTestProcessor(false)

	status, err := p.eventStatusFromMsgHash(context.Background(), mock.SuccessMsgHash)

	require.NoError(t, err)
	assert.Equal(t, relayer.EventStatusNew, status)
}

func Test_eventStatusFromMsgHashReturnsTheCallError(t *testing.T) {
	p := newTestProcessor(false)
	p.destBridge = &msgStatusErrBridge{err: errors.New("dial tcp: connect: connection refused")}

	// An unreadable status must not read as EventStatusNew, which is the value a zero would give:
	// that would send a claim for a message that may already be processed.
	status, err := p.eventStatusFromMsgHash(context.Background(), mock.SuccessMsgHash)

	require.ErrorContains(t, err, "svc.destBridge.MessageStatus")
	assert.Equal(t, relayer.EventStatus(0), status)
}

// blockErrClient fails the block lookup the base fee is derived from.
type blockErrClient struct {
	mock.EthClient
}

func (c *blockErrClient) BlockByNumber(_ context.Context, _ *big.Int) (*types.Block, error) {
	return nil, errors.New("dial tcp: connect: connection refused")
}

func Test_getBaseFeeReturnsTheBlockError(t *testing.T) {
	p := newTestProcessor(false)
	p.destEthClient = &blockErrClient{}

	baseFee, _, err := p.getBaseFeeAndBlockGasLimit(context.Background())

	require.ErrorContains(t, err, "connection refused")
	assert.Nil(t, baseFee)
}

func Test_relayerFeeFromReceiptIgnoresUnrelatedLogs(t *testing.T) {
	p := newTestProcessor(false)

	// Logs from another contract, or for another message, must not be decoded as this claim's
	// MessageProcessed event: the fee that comes out drives the profitability accounting.
	receipt := &types.Receipt{
		Logs: []*types.Log{
			nil,
			{Address: common.HexToAddress("0xdead"), Topics: []common.Hash{{}, {}}},
			{Address: p.cfg.DestBridgeAddress, Topics: []common.Hash{{}}},
		},
	}

	fee, err := p.relayerFeeFromReceipt(
		context.Background(),
		receipt,
		&bridge.BridgeMessageSent{MsgHash: [32]byte{1}},
	)

	require.Error(t, err)
	assert.Nil(t, fee)
}

// balanceErrClient fails the balance read the relayer gauge is fed from.
type balanceErrClient struct {
	mock.EthClient
}

func (c *balanceErrClient) BalanceAt(_ context.Context, _ common.Address, _ *big.Int) (*big.Int, error) {
	return nil, errors.New("dial tcp: connect: connection refused")
}

func Test_logRelayerBalanceToleratesAFailedRead(t *testing.T) {
	p := newTestProcessor(false)
	p.destEthClient = &balanceErrClient{}

	before := testutil.ToFloat64(relayer.RelayerKeyBalanceGauge)

	// The balance is only reported, never acted on, so a node that will not answer must not stop
	// the claim that triggered the read.
	assert.NotPanics(t, func() { p.logRelayerBalance(context.Background()) })

	assert.Equal(t, before, testutil.ToFloat64(relayer.RelayerKeyBalanceGauge),
		"a failed read must not publish a stale or zero balance")
}

func Test_saveMessageStatusChangedEventSkipsAReceiptWithoutTheEvent(t *testing.T) {
	repo := mock.NewEventRepository()
	p := newTestProcessor(false)
	p.eventRepo = repo

	// Nothing in this receipt is a MessageStatusChanged, so there is no status to record. Saving
	// anything here would put a row with a zero status into the event table.
	receipt := &types.Receipt{
		TxHash: common.HexToHash("0xabc"),
		Logs: []*types.Log{
			nil,
			{Topics: []common.Hash{}},
			{Topics: []common.Hash{common.HexToHash("0xdead")}},
		},
	}

	err := p.saveMessageStatusChangedEvent(context.Background(), receipt, &bridge.BridgeMessageSent{
		Message: bridge.IBridgeMessage{SrcChainId: 1, DestChainId: 2},
	})

	require.NoError(t, err)
	assert.Equal(t, 0, repo.SavedCount())
}

// singleReceiptClient returns a receipt whose logs the test controls.
type singleReceiptClient struct {
	mock.EthClient
	receipt *types.Receipt
}

func (c *singleReceiptClient) TransactionReceipt(
	_ context.Context,
	_ common.Hash,
) (*types.Receipt, error) {
	return c.receipt, nil
}

func Test_processSingleSkipsLogsThatAreNotMessageSent(t *testing.T) {
	p := newTestProcessor(false)

	txHash := mock.SucceedTxHash
	p.targetTxHash = &txHash
	p.srcEthClient = &singleReceiptClient{receipt: &types.Receipt{
		Logs: []*types.Log{
			{Topics: []common.Hash{}},
			{Topics: []common.Hash{common.HexToHash("0xdead")}},
		},
	}}

	// A targeted transaction that emitted no MessageSent has nothing to claim, and that is a
	// clean outcome rather than an error.
	assert.NoError(t, p.processSingle(context.Background()))
}

// The row the processor writes for its own claim used to carry nothing but the transaction
// hash. The API reads the claimer off a MessageStatusChanged row through the block it was
// mined in, and this row is the first one it finds for any message the relayer claimed, so
// those messages came back with no claimer at all. The whole log is stored now, in the shape
// the indexer stores it, and keyed the way the indexer keys it, so the two writers' rows for
// one message are one series.
func Test_saveMessageStatusChangedEventStoresTheWholeLog(t *testing.T) {
	repo := mock.NewEventRepository()
	p := newTestProcessor(false)
	p.eventRepo = repo

	bridgeAbi, err := abi.JSON(strings.NewReader(bridge.BridgeABI))
	require.NoError(t, err)

	msgHash := common.HexToHash("0x789cd5dcc77d50bec34b6458af936a3bfa802f3aa8b8466c07b2c6b663c92575")
	claimTxHash := common.HexToHash("0x27a4811c18012da320c7a1bf4d788aeca068ac2e34a5f2ff73df33fa5f0e4b44")
	blockHash := common.HexToHash("0xabababababababababababababababababababababababababababababababab")

	statusLog := &types.Log{
		Address:     common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
		Topics:      []common.Hash{bridgeAbi.Events["MessageStatusChanged"].ID, msgHash},
		Data:        common.LeftPadBytes([]byte{uint8(relayer.EventStatusDone)}, 32),
		BlockNumber: 16,
		TxHash:      claimTxHash,
		TxIndex:     1,
		BlockHash:   blockHash,
		Index:       3,
	}

	err = p.saveMessageStatusChangedEvent(
		context.Background(),
		&types.Receipt{TxHash: claimTxHash, Logs: []*types.Log{statusLog}},
		&bridge.BridgeMessageSent{
			MsgHash: msgHash,
			Message: bridge.IBridgeMessage{
				SrcChainId:  1,
				DestChainId: 2,
				SrcOwner:    common.HexToAddress("0xC4279588B8dA563D264e286E2ee7CE8c244444d6"),
			},
			Raw: types.Log{BlockNumber: 7},
		},
	)
	require.NoError(t, err)

	saved := repo.SavedEvents()
	require.Len(t, saved, 1)

	// The same shape the indexer writes, so one reader serves both
	stored := &bridge.BridgeMessageStatusChanged{}
	require.NoError(t, json.Unmarshal(saved[0].Data, stored), "the stored row must be a complete log")
	assert.Equal(t, claimTxHash, stored.Raw.TxHash)
	assert.Equal(t, uint(1), stored.Raw.TxIndex)
	assert.Equal(t, blockHash, stored.Raw.BlockHash)
	assert.Equal(t, uint64(16), stored.Raw.BlockNumber)
	assert.Equal(t, uint8(relayer.EventStatusDone), stored.Status)
	assert.Equal(t, msgHash, common.Hash(stored.MsgHash))

	// Keyed the way the indexer keys the same log: the chain the status was emitted on, the
	// other chain, and the block it was emitted in
	assert.Equal(t, relayer.EventStatusDone, saved[0].Status)
	assert.Equal(t, int64(2), saved[0].ChainID)
	assert.Equal(t, int64(1), saved[0].DestChainID)
	assert.Equal(t, uint64(16), saved[0].EmittedBlockID)
	assert.Equal(t, msgHash.Hex(), saved[0].MsgHash)
}

// Only the destination bridge's own status log determines the recorded outcome.
func Test_saveMessageStatusChangedEventIgnoresAStatusLogAnotherContractEmitted(t *testing.T) {
	repo := mock.NewEventRepository()
	p := newTestProcessor(false)
	p.eventRepo = repo

	bridgeAbi, err := abi.JSON(strings.NewReader(bridge.BridgeABI))
	require.NoError(t, err)

	msgHash := common.HexToHash("0x789cd5dcc77d50bec34b6458af936a3bfa802f3aa8b8466c07b2c6b663c92575")
	claimTxHash := common.HexToHash("0x27a4811c18012da320c7a1bf4d788aeca068ac2e34a5f2ff73df33fa5f0e4b44")
	destOwner := common.HexToAddress("0x000000000000000000000000000000000000dEaD")

	statusLog := func(from common.Address, status relayer.EventStatus, index uint) *types.Log {
		return &types.Log{
			Address:     from,
			Topics:      []common.Hash{bridgeAbi.Events["MessageStatusChanged"].ID, msgHash},
			Data:        common.LeftPadBytes([]byte{uint8(status)}, 32),
			BlockNumber: 16,
			TxHash:      claimTxHash,
			TxIndex:     1,
			BlockHash:   common.HexToHash("0xabababababababababababababababababababababababababababababababab"),
			Index:       index,
		}
	}

	receipt := &types.Receipt{
		TxHash: claimTxHash,
		Logs: []*types.Log{
			// A contract emitted a matching event ahead of the bridge status log.
			statusLog(destOwner, relayer.EventStatusDone, 3),
			// A log from the bridge without the indexed hash is not this event either
			{
				Address: p.cfg.DestBridgeAddress,
				Topics:  []common.Hash{bridgeAbi.Events["MessageStatusChanged"].ID},
				Data:    common.LeftPadBytes([]byte{uint8(relayer.EventStatusDone)}, 32),
			},
			statusLog(p.cfg.DestBridgeAddress, relayer.EventStatusRetriable, 5),
		},
	}

	err = p.saveMessageStatusChangedEvent(context.Background(), receipt, &bridge.BridgeMessageSent{
		MsgHash: msgHash,
		Message: bridge.IBridgeMessage{SrcChainId: 1, DestChainId: 2, DestOwner: destOwner},
	})
	require.NoError(t, err)

	saved := repo.SavedEvents()
	require.Len(t, saved, 1)
	assert.Equal(t, relayer.EventStatusRetriable, saved[0].Status,
		"the attempt failed; a claim reported here would be false")

	stored := &bridge.BridgeMessageStatusChanged{}
	require.NoError(t, json.Unmarshal(saved[0].Data, stored))
	assert.Equal(t, p.cfg.DestBridgeAddress, stored.Raw.Address)
	assert.Equal(t, uint(5), stored.Raw.Index)
}

type proofCheckingBridge struct {
	mock.Bridge
	received bool
	proof    []byte
}

func (b *proofCheckingBridge) IsMessageReceived(
	_ *bind.CallOpts, _ bridge.IBridgeMessage, proof []byte,
) (bool, error) {
	b.proof = proof
	return b.received, nil
}

func TestProcessMessageRebuildsAStaleProof(t *testing.T) {
	for _, stage := range []string{"preflight", "estimate", "receipt", "checkpoint upgrade"} {
		t.Run(stage, func(t *testing.T) {
			p, dest := etnaFixture()
			caller := &recordingCaller{}
			p.srcCaller = caller
			bridge := &proofCheckingBridge{received: true}
			p.destBridge = bridge
			q := &recordingQueue{}
			p.queue = q
			txManager := &receiptTxManager{receipt: &types.Receipt{Status: types.ReceiptStatusSuccessful}}
			p.txmgr = txManager

			checkpointHeight := testAnchor

			switch stage {
			case "preflight":
				bridge.received = false
			case "estimate":
				dest.estimateErr = errors.New("execution reverted")
			case "receipt":
				txManager.receipt.Status = types.ReceiptStatusFailed
			case "checkpoint upgrade":
				bridge.received = false

				dest.head.ParentBeaconRoot = nil

				p.eventRepo = &mock.EventRepository{
					CheckpointSyncedEventByBlockNumberOrGreaterFunc: func(
						context.Context, uint64, uint64, uint64,
					) (*relayer.Event, error) {
						return &relayer.Event{BlockID: checkpointHeight}, nil
					},
				}
			}

			dest.verify = func(data []byte) error {
				assert.Contains(t, common.Bytes2Hex(data), common.Bytes2Hex(bridge.proof))
				return signalProofRevert("0xf297591c") // SS_CHECKPOINT_NOT_FOUND()
			}

			event := newProcessMessageEvent(0)
			event.Raw.BlockNumber = testAnchor
			body, err := json.Marshal(queue.QueueMessageSentBody{Event: event, ID: 1})
			require.NoError(t, err)

			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()

			msg := queue.Message{Body: body}
			requeue, retries, err := p.processMessage(ctx, msg)
			require.Error(t, err)
			p.handleProcessMessageResult(ctx, msg, requeue, retries, err)
			require.Equal(t, p.queueName()+"-transient", q.publishedQueue)
			assert.Equal(t, 1, q.acked)
			assert.Zero(t, q.nacked)

			expiredProof := bridge.proof

			if stage == "checkpoint upgrade" {
				checkpointHeight++
			} else {
				dest.head.Time += 8191
			}

			bridge.received = true
			dest.estimateErr = nil
			txManager.receipt.Status = types.ReceiptStatusSuccessful

			msg = queue.Message{Body: q.publishedBody}
			requeue, retries, err = p.processMessage(ctx, msg)
			require.NoError(t, err)
			p.handleProcessMessageResult(ctx, msg, requeue, retries, err)
			assert.Equal(t, 2, q.acked)
			assert.NotEqual(t, expiredProof, bridge.proof)
			assert.Len(t, caller.blocks, 2)
		})
	}
}

// Behind a load balancer, a claim can reach a backend that has not imported the head its proof
// uses yet. That backend rejects the proof, and by the time the processor checks it, it verifies.
func TestProcessMessageRetriesAProofALaggingBackendRejected(t *testing.T) {
	for _, stage := range []string{"preflight", "estimate", "send"} {
		t.Run(stage, func(t *testing.T) {
			p, dest := etnaFixture()
			p.srcCaller = &recordingCaller{}
			bridge := &proofCheckingBridge{received: stage != "preflight"}
			p.destBridge = bridge
			q := &recordingQueue{}
			p.queue = q
			txManager := &receiptTxManager{receipt: &types.Receipt{Status: types.ReceiptStatusSuccessful}}
			p.txmgr = txManager
			dest.verify = func([]byte) error { return nil }

			switch stage {
			case "estimate":
				dest.estimateErr = signalProofRevert("0xa2826398") // B_SIGNAL_NOT_RECEIVED()
			case "send":
				// The transaction manager calls the claim again before it signs, as many times as
				// prepare retries, and wraps the last revert.
				txManager.err = fmt.Errorf("failed to create the tx: %w", &retry.ErrFailedPermanently{
					LastErr: fmt.Errorf("failed to call: %w", signalProofRevert("0xa2826398")),
				})
			}

			event := newProcessMessageEvent(0)
			event.Raw.BlockNumber = testAnchor
			body, err := json.Marshal(queue.QueueMessageSentBody{Event: event, ID: 1})
			require.NoError(t, err)

			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()

			msg := queue.Message{Body: body}
			requeue, retries, err := p.processMessage(ctx, msg)
			require.Error(t, err)
			p.handleProcessMessageResult(ctx, msg, requeue, retries, err)
			require.Equal(t, p.queueName()+"-transient", q.publishedQueue)
			assert.Zero(t, q.nacked)

			bridge.received = true
			dest.estimateErr = nil
			txManager.err = nil

			msg = queue.Message{Body: q.publishedBody}
			requeue, retries, err = p.processMessage(ctx, msg)
			require.NoError(t, err)
			p.handleProcessMessageResult(ctx, msg, requeue, retries, err)
			assert.Equal(t, 2, q.acked)
		})
	}
}

type recordingCaller struct {
	mock.Caller
	blocks  []any
	err     error
	storage []proof.StorageResult
}

func (c *recordingCaller) CallContext(ctx context.Context, result any, method string, args ...any) error {
	c.blocks = append(c.blocks, args[2])
	if c.err != nil {
		return c.err
	}

	if c.storage != nil {
		result.(*proof.StorageProof).StorageProof = c.storage
		return nil
	}

	return c.Caller.CallContext(ctx, result, method, args...)
}

func TestEtnaSignalProof(t *testing.T) {
	p, d := etnaFixture()
	caller := &recordingCaller{}
	p.srcCaller = caller
	p.eventRepo = nil // Etna no longer writes checkpoints on L2.
	event := newProcessMessageEvent(0)
	event.Raw.BlockNumber = testAnchor

	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()

	encoded, err := p.generateEncodedSignalProof(ctx, event)
	require.NoError(t, err)

	want, err := encoding.EncodeHopProofs([]encoding.HopProof{{
		BlockID:  d.head.Time,
		ChainID:  p.destChainId.Uint64(),
		RootHash: *d.head.ParentBeaconRoot,
	}})
	require.NoError(t, err)
	assert.Equal(t, want, encoded)

	block, err := p.srcEthClient.BlockByNumber(ctx, new(big.Int).SetUint64(testAnchor))
	require.NoError(t, err)
	assert.Equal(t, []any{rpc.BlockNumberOrHashWithHash(block.Hash(), true)}, caller.blocks)

	caller.err = errors.New("missing trie node")
	_, err = p.generateEncodedSignalProof(ctx, event)
	require.ErrorIs(t, err, proof.ErrProofUnavailable)
	assert.True(t, isTransientProcessMessageError(err))

	// A re-included transaction can move beyond the current anchor.
	caller.err = nil
	for _, storage := range [][]proof.StorageResult{{}, {{Value: proof.Bytes{0}}}} {
		caller.storage = storage
		_, err = p.generateEncodedSignalProof(ctx, event)
		require.ErrorIs(t, err, proof.ErrProofUnavailable)
	}

	// The destination still agrees with its own header after a source reorg.
	caller.storage = nil
	other := common.HexToHash("0xff")
	d.head.ParentBeaconRoot, d.root = &other, other.Bytes()
	_, err = p.generateEncodedSignalProof(ctx, event)
	require.ErrorIs(t, err, proof.ErrProofUnavailable)
	assert.Len(t, caller.blocks, 4)
}

func TestFailedClaimOnlyRetriesStaleRoots(t *testing.T) {
	p, d := etnaFixture()
	for selector, transient := range map[string]bool{"0xf297591c": true, "0x62d16b9d": true, "0xdeadbeef": false} {
		d.verify = func([]byte) error { return signalProofRevert(selector) }
		err := p.checkFailedSignalProof(t.Context(), newProcessMessageEvent(0), []byte{1}, errors.New("claim failed"))
		assert.Equal(t, transient, isTransientProcessMessageError(err))
	}
}

func TestFailedClaimRetriesARejectedProofThatVerifies(t *testing.T) {
	p, d := etnaFixture()
	for _, tc := range []struct {
		claimErr  error
		verifyErr error
		transient bool
	}{
		{errMessageNotReceived, nil, true},
		{signalProofRevert("0xa2826398"), nil, true}, // B_SIGNAL_NOT_RECEIVED()
		{errMessageNotReceived, signalProofRevert("0xdeadbeef"), false},
		{signalProofRevert("0xdeadbeef"), nil, false},
		{errTxReverted, nil, false},
	} {
		d.verify = func([]byte) error { return tc.verifyErr }
		err := p.checkFailedSignalProof(t.Context(), newProcessMessageEvent(0), []byte{1}, tc.claimErr)
		assert.Equal(t, tc.transient, isTransientProcessMessageError(err), "%v after %v", tc.claimErr, tc.verifyErr)
	}
}
