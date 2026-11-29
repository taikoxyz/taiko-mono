package processor

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"strings"
	"sync/atomic"
	"testing"
	"time"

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
}

func (t *receiptTxManager) Send(ctx context.Context, candidate txmgr.TxCandidate) (*types.Receipt, error) {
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

// A claimed message can also be one whose messageStatus still reads new: the bridge keeps no
// entry for a message it delivered, and only getMessageStatus reports it as done. It is acked the
// same way.
func Test_sendProcessMessageCall_deliveredMessageIsUnprocessableWithoutEstimating(t *testing.T) {
	p := newTestProcessor(false)
	p.destBridge = &mock.Bridge{HasGetMessageStatus: true, GetMessageStatusResult: relayer.EventStatusDone}
	ethClient := &estimateGasEthClient{
		EthClient: &mock.EthClient{},
		err:       errors.New("execution reverted"),
	}
	p.destEthClient = ethClient
	txManager := &candidateTxManager{}
	p.txmgr = txManager

	// The mock bridge's messageStatus reports SuccessMsgHash, which this event carries, as NEW.
	_, err := p.sendProcessMessageCall(context.Background(), 1, newProcessMessageEvent(1_000_000_000), []byte{})

	require.ErrorIs(t, err, errUnprocessable)
	assert.Zero(t, ethClient.estimateCalls)
	assert.Nil(t, txManager.candidate)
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

// claimingTxManager delivers the message on the bridge when the claim is sent, and counts the
// claims. The bridge then reports the message as done through getMessageStatus and gives it no
// messageStatus entry.
type claimingTxManager struct {
	mock.TxManager
	bridge *mock.Bridge
	claims int
}

func (m *claimingTxManager) Send(_ context.Context, _ txmgr.TxCandidate) (*types.Receipt, error) {
	m.claims++
	m.bridge.GetMessageStatusResult = relayer.EventStatusDone

	return &types.Receipt{Status: types.ReceiptStatusSuccessful}, nil
}

// The status stored after a claim is read back from the bridge, where the delivered message has
// no messageStatus entry. Storing what messageStatus says would reset the event to new.
//
// What the event is stored as beforehand does not decide whether it is claimed. A message that
// is queued again once clearProcessedIds has released its ID can still be stored as done, from
// the time a forged message held the ID, and is claimed like any other the bridge reports as new.
func Test_ProcessMessage_storesADeliveredMessageAsDone(t *testing.T) {
	for _, stored := range []relayer.EventStatus{relayer.EventStatusNew, relayer.EventStatusDone} {
		t.Run("stored as "+stored.String(), func(t *testing.T) {
			p := newTestProcessor(false)
			// New until the claim is sent. messageStatus reports this event's SuccessMsgHash as NEW
			// throughout.
			destBridge := &mock.Bridge{HasGetMessageStatus: true}
			p.destBridge = destBridge
			txManager := &claimingTxManager{bridge: destBridge}
			p.txmgr = txManager
			repo := mock.NewEventRepository()
			p.eventRepo = repo

			event := newProcessMessageEvent(1)

			saved, err := repo.Save(context.Background(), &relayer.SaveEventOpts{
				Name:        relayer.EventNameMessageSent,
				Event:       relayer.EventNameMessageSent,
				Data:        "{}",
				ChainID:     mock.MockChainID,
				DestChainID: mock.MockChainID,
				Status:      stored,
				MsgHash:     common.Hash(event.MsgHash).Hex(),
			})
			require.NoError(t, err)

			marshalled, err := json.Marshal(queue.QueueMessageSentBody{Event: event, ID: saved.ID})
			require.NoError(t, err)

			doneBefore := testutil.ToFloat64(relayer.DoneEvents)

			// Internal is set on a message that came off the queue, the only kind whose status is
			// stored.
			shouldRequeue, _, err := p.processMessage(
				context.Background(),
				queue.Message{Body: marshalled, Internal: struct{}{}},
			)

			require.NoError(t, err)
			assert.False(t, shouldRequeue)
			assert.Equal(t, 1, txManager.claims)
			assert.Equal(t, relayer.EventStatusDone, repo.SavedEvents()[0].Status)
			assert.Equal(t, float64(1), testutil.ToFloat64(relayer.DoneEvents)-doneBefore)
		})
	}
}

// The first eligibility check reads getMessageStatus: a delivered message is acked there,
// before confirmations, proof generation or the pre-estimate check.
func Test_ProcessMessage_firstCheckAcksADeliveredMessage(t *testing.T) {
	p := newTestProcessor(false)
	p.destBridge = &mock.Bridge{HasGetMessageStatus: true, GetMessageStatusResult: relayer.EventStatusDone}
	txManager := &candidateTxManager{}
	p.txmgr = txManager

	// The mock bridge's messageStatus reports SuccessMsgHash, which this event carries, as NEW.
	body, err := json.Marshal(queue.QueueMessageSentBody{Event: newProcessMessageEvent(1), ID: 1})
	require.NoError(t, err)

	shouldRequeue, _, err := p.processMessage(context.Background(), queue.Message{Body: body})

	require.NoError(t, err)
	assert.False(t, shouldRequeue)
	assert.Nil(t, txManager.candidate)
}

// updateStatusErrRepo fails every status write.
type updateStatusErrRepo struct {
	*mock.EventRepository
}

func (r *updateStatusErrRepo) UpdateStatus(context.Context, int, relayer.EventStatus) error {
	return errors.New("record not found")
}

// A message acked at the first check leaves the queue for good, so what the bridge said about it
// is stored on the way out. Without that, a row that says new for a delivered message, because
// someone else claimed it or because a crawl queued it on a stale read, keeps saying so.
func Test_ProcessMessage_firstCheckStoresTheStatusOfAMessageItAcks(t *testing.T) {
	tests := []struct {
		name       string
		onBridge   relayer.EventStatus
		internal   interface{}
		failWrites bool
		wantStored relayer.EventStatus
	}{
		{
			name:       "delivered",
			onBridge:   relayer.EventStatusDone,
			internal:   struct{}{},
			wantStored: relayer.EventStatusDone,
		},
		{
			name:       "left retriable",
			onBridge:   relayer.EventStatusRetriable,
			internal:   struct{}{},
			wantStored: relayer.EventStatusRetriable,
		},
		{
			// A transaction targeted by flag carries no row ID, and whatever its body says is one
			// must not be written to.
			name:       "delivered, not from the queue",
			onBridge:   relayer.EventStatusDone,
			internal:   nil,
			wantStored: relayer.EventStatusNew,
		},
		{
			// The message is not claimable whether or not the write succeeds, so it is acked.
			name:       "delivered, the write fails",
			onBridge:   relayer.EventStatusDone,
			internal:   struct{}{},
			failWrites: true,
			wantStored: relayer.EventStatusNew,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			p := newTestProcessor(false)
			p.destBridge = &mock.Bridge{HasGetMessageStatus: true, GetMessageStatusResult: tt.onBridge}
			txManager := &candidateTxManager{}
			p.txmgr = txManager
			repo := mock.NewEventRepository()
			p.eventRepo = repo

			if tt.failWrites {
				p.eventRepo = &updateStatusErrRepo{EventRepository: repo}
			}

			event := newProcessMessageEvent(1)

			saved, err := repo.Save(context.Background(), &relayer.SaveEventOpts{
				Name:        relayer.EventNameMessageSent,
				Event:       relayer.EventNameMessageSent,
				Data:        "{}",
				ChainID:     mock.MockChainID,
				DestChainID: mock.MockChainID,
				Status:      relayer.EventStatusNew,
				MsgHash:     common.Hash(event.MsgHash).Hex(),
			})
			require.NoError(t, err)

			body, err := json.Marshal(queue.QueueMessageSentBody{Event: event, ID: saved.ID})
			require.NoError(t, err)

			shouldRequeue, _, err := p.processMessage(
				context.Background(),
				queue.Message{Body: body, Internal: tt.internal},
			)

			require.NoError(t, err)
			assert.False(t, shouldRequeue)
			assert.Nil(t, txManager.candidate)
			assert.Equal(t, tt.wantStored, repo.SavedEvents()[0].Status)
		})
	}
}

// slowAfterClaimBridge reports the message as new until the claim is sent, and from then on does
// not answer before its caller gives up, or before a wait no bounded read gets to the end of.
type slowAfterClaimBridge struct {
	mock.Bridge
	claimed atomic.Bool
}

func (b *slowAfterClaimBridge) GetMessageStatus(opts *bind.CallOpts, _ bridge.IBridgeMessage) (uint8, error) {
	if !b.claimed.Load() {
		return uint8(relayer.EventStatusNew), nil
	}

	select {
	case <-opts.Context.Done():
		return 0, opts.Context.Err()
	case <-time.After(5 * time.Second):
		return uint8(relayer.EventStatusDone), nil
	}
}

// slowAfterClaimTxManager sends the claim that makes slowAfterClaimBridge slow.
type slowAfterClaimTxManager struct {
	mock.TxManager
	bridge *slowAfterClaimBridge
}

func (m *slowAfterClaimTxManager) Send(context.Context, txmgr.TxCandidate) (*types.Receipt, error) {
	m.bridge.claimed.Store(true)

	return &types.Receipt{Status: types.ReceiptStatusSuccessful}, nil
}

// The status read after the claim is bounded like the reads before it. Its failure is a timeout,
// which keeps the message for another try instead of holding the worker on a node that hangs.
func Test_ProcessMessage_boundsTheStatusReadAfterTheClaim(t *testing.T) {
	p := newTestProcessor(false)
	p.ethClientTimeout = 50 * time.Millisecond
	destBridge := &slowAfterClaimBridge{}
	p.destBridge = destBridge
	p.txmgr = &slowAfterClaimTxManager{bridge: destBridge}

	body, err := json.Marshal(queue.QueueMessageSentBody{Event: newProcessMessageEvent(1), ID: 1})
	require.NoError(t, err)

	_, _, err = p.processMessage(context.Background(), queue.Message{Body: body})

	require.ErrorIs(t, err, context.DeadlineExceeded)
	assert.True(t, isTransientProcessMessageError(err))
}

// The processor keeps one reader for its destination bridge, so what a read has learned about
// the bridge holds for the reads after it: once getMessageStatus has answered, a node that
// answers as if the bridge lacked it is not taken at its word, and the message is retried.
func Test_eventStatusFromMsgHashDoesNotFallBackOnceTheBridgeHasAnswered(t *testing.T) {
	p := newTestProcessor(false)
	destBridge := &mock.Bridge{HasGetMessageStatus: true, GetMessageStatusResult: relayer.EventStatusDone}
	p.destBridge = destBridge

	status, err := p.eventStatusFromMsgHash(context.Background(), newProcessMessageEvent(0))
	require.NoError(t, err)
	require.Equal(t, relayer.EventStatusDone, status)

	// A node behind the bridge upgrade. Its messageStatus has NEW ready for this event.
	destBridge.HasGetMessageStatus = false

	status, err = p.eventStatusFromMsgHash(context.Background(), newProcessMessageEvent(0))

	require.ErrorIs(t, err, relayer.ErrStaleBridgeRead)
	assert.Equal(t, relayer.EventStatus(0), status)
	assert.True(t, isTransientProcessMessageError(err))
}

func TestGenerateEncodedSignalProofUsesDestChainCheckpoint(t *testing.T) {
	const (
		srcChainID  = uint64(1)
		destChainID = uint64(2)
	)

	repo := mock.NewEventRepository()
	repo.LatestCheckpointSyncedEventFunc = func(
		ctx context.Context,
		chainID uint64,
		syncedChainID uint64,
	) (uint64, error) {
		if chainID != destChainID || syncedChainID != srcChainID {
			return 0, errors.New("unexpected chain IDs")
		}

		return 10, nil
	}

	ethClient := &mock.EthClient{}
	prover, err := proof.New(ethClient)
	assert.Nil(t, err)

	p := &Processor{
		eventRepo:               repo,
		srcChainId:              big.NewInt(int64(srcChainID)),
		destChainId:             big.NewInt(int64(destChainID)),
		srcEthClient:            ethClient,
		srcCaller:               &mock.Caller{},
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

// The mock bridge has no getMessageStatus unless a test gives it one: the call reverts, as it
// does on a bridge implementation without the function, and the status comes from messageStatus.
// The relayer has to keep claiming against such a bridge.
func Test_eventStatusFromMsgHash(t *testing.T) {
	p := newTestProcessor(false)

	status, err := p.eventStatusFromMsgHash(context.Background(), newProcessMessageEvent(0))

	require.NoError(t, err)
	assert.Equal(t, relayer.EventStatusNew, status)
}

// The bridge keeps no messageStatus entry for a message processMessage delivered, so the status
// read by hash would call it new and the relayer would claim it again.
func Test_eventStatusFromMsgHashReadsGetMessageStatus(t *testing.T) {
	p := newTestProcessor(false)
	p.destBridge = &mock.Bridge{HasGetMessageStatus: true, GetMessageStatusResult: relayer.EventStatusDone}

	// The mock bridge's messageStatus reports SuccessMsgHash, which this event carries, as NEW.
	status, err := p.eventStatusFromMsgHash(context.Background(), newProcessMessageEvent(0))

	require.NoError(t, err)
	assert.Equal(t, relayer.EventStatusDone, status)
}

func Test_eventStatusFromMsgHashReturnsTheCallError(t *testing.T) {
	p := newTestProcessor(false)
	p.destBridge = &msgStatusErrBridge{err: errors.New("dial tcp: connect: connection refused")}

	// An unreadable status must not read as EventStatusNew, which is the value a zero would give:
	// that would send a claim for a message that may already be processed.
	status, err := p.eventStatusFromMsgHash(context.Background(), newProcessMessageEvent(0))

	require.ErrorContains(t, err, "destBridge.MessageStatus")
	assert.Equal(t, relayer.EventStatus(0), status)
}

func Test_eventStatusFromMsgHashReturnsTheGetMessageStatusCallError(t *testing.T) {
	p := newTestProcessor(false)
	p.destBridge = &mock.Bridge{GetMessageStatusErr: errors.New("dial tcp: connect: connection refused")}

	// Nor may a failed getMessageStatus be made up for with messageStatus, which has NEW ready for
	// this event's SuccessMsgHash: only a revert says the bridge lacks the function.
	status, err := p.eventStatusFromMsgHash(context.Background(), newProcessMessageEvent(0))

	require.ErrorContains(t, err, "destBridge.GetMessageStatus")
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
