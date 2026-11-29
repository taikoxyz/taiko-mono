package indexer

import (
	"context"
	"math/big"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/bindings/bridge"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
)

func Test_eventStatusFromMsgHash(t *testing.T) {
	// The zero mock bridge has no getMessageStatus, and the status comes from messageStatus.
	tests := []struct {
		name       string
		ctx        context.Context
		signal     [32]byte
		destBridge mock.Bridge
		wantErr    error
		wantStatus relayer.EventStatus
	}{
		{
			"eventStatusDone",
			context.Background(),
			[32]byte{},
			mock.Bridge{},
			nil,
			relayer.EventStatusDone,
		},
		{
			"eventStatusFailed",
			context.Background(),
			mock.FailSignal,
			mock.Bridge{},
			nil,
			relayer.EventStatusFailed,
		},
		{
			"eventStatusNew",
			context.Background(),
			mock.SuccessMsgHash,
			mock.Bridge{},
			nil,
			relayer.EventStatusNew,
		},
		{
			// The bridge keeps no messageStatus entry for a message it delivered, so messageStatus
			// reads new for it, as it does for SuccessMsgHash here.
			"eventStatusDoneFromGetMessageStatus",
			context.Background(),
			mock.SuccessMsgHash,
			mock.Bridge{HasGetMessageStatus: true, GetMessageStatusResult: relayer.EventStatusDone},
			nil,
			relayer.EventStatusDone,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			svc, _ := newTestService(Sync, FilterAndSubscribe)
			svc.destBridge = &tt.destBridge

			status, err := svc.eventStatusFromMsgHash(tt.ctx, &bridge.BridgeMessageSent{MsgHash: tt.signal})
			if tt.wantErr != nil {
				assert.EqualError(t, tt.wantErr, err.Error())
			} else {
				assert.Nil(t, err)
			}

			assert.Equal(t, tt.wantStatus, status)
		})
	}
}

// publishCountingQueue counts the messages handed to the processor.
type publishCountingQueue struct {
	mock.Queue
	published int
}

func (q *publishCountingQueue) Publish(
	_ context.Context,
	_ string,
	_ []byte,
	_ map[string]interface{},
	_ *string,
) error {
	q.published++

	return nil
}

// A message the destination bridge has delivered is stored as done and kept off the queue, also
// when the bridge kept no messageStatus entry for it. Queued, it would reach the processor only
// to be found claimed, on every re-index.
func TestHandleMessageSentEventQueuesOnlyAMessageTheBridgeHasNotProcessed(t *testing.T) {
	tests := []struct {
		name          string
		status        relayer.EventStatus
		wantPublished int
	}{
		{"not processed", relayer.EventStatusNew, 1},
		{"delivered", relayer.EventStatusDone, 0},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			svc, _ := newTestService(Sync, Filter)
			svc.destBridge = &mock.Bridge{HasGetMessageStatus: true, GetMessageStatusResult: tt.status}

			repo := mock.NewEventRepository()
			svc.eventRepo = repo

			q := &publishCountingQueue{}
			svc.queue = q

			// The mock bridge's messageStatus reports SuccessMsgHash as NEW in both cases.
			event := &bridge.BridgeMessageSent{
				MsgHash: mock.SuccessMsgHash,
				Message: bridge.IBridgeMessage{
					Id:          1,
					SrcChainId:  mock.MockChainID.Uint64(),
					DestChainId: mock.MockChainID.Uint64(),
					GasLimit:    100_000,
					Value:       big.NewInt(1),
				},
			}

			require.NoError(t, svc.handleMessageSentEvent(context.Background(), mock.MockChainID, event, false))

			saved := repo.SavedEvents()
			require.Len(t, saved, 1)
			assert.Equal(t, tt.status, saved[0].Status)
			assert.Equal(t, tt.wantPublished, q.published)
		})
	}
}
