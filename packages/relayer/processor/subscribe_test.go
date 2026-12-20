package processor

import (
	"context"
	"errors"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/mock"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/queue"
)

// scriptedQueue answers each Subscribe call with the next scripted result, and with nil, what a
// cancelled context returns, once the script runs out.
type scriptedQueue struct {
	mock.Queue
	results []error
	calls   int
}

func (q *scriptedQueue) Subscribe(context.Context, chan<- queue.Message, *sync.WaitGroup) error {
	q.calls++
	if q.calls > len(q.results) {
		return nil
	}

	return q.results[q.calls-1]
}

func TestSubscribe(t *testing.T) {
	const maxRetries = 3

	errDial := errors.New("dial tcp: connect: connection refused")

	repeat := func(err error, n int) []error { return slices.Repeat([]error{err}, n) }

	tests := []struct {
		name      string
		results   []error
		wantErr   error
		wantCalls int
	}{
		{
			"resubscribes after every drop",
			repeat(queue.ErrClosed, 3*(maxRetries+1)),
			nil,
			3*(maxRetries+1) + 1,
		},
		{
			"gives up after maxRetries+1 failed attempts to subscribe",
			repeat(errDial, maxRetries+2),
			errDial,
			maxRetries + 1,
		},
		{
			"a drop clears earlier failures, and maxRetries failed resubscribes give up",
			slices.Concat(repeat(errDial, maxRetries), []error{queue.ErrClosed}, repeat(errDial, maxRetries+1)),
			errDial,
			2*maxRetries + 1,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			q := &scriptedQueue{results: tt.results}

			p := &Processor{
				queue:                q,
				msgCh:                make(chan queue.Message),
				backOffRetryInterval: time.Millisecond,
				backOffMaxRetries:    maxRetries,
			}

			err := p.subscribe(context.Background())

			if tt.wantErr == nil {
				assert.NoError(t, err)
			} else {
				assert.ErrorIs(t, err, tt.wantErr)
			}

			assert.Equal(t, tt.wantCalls, q.calls)
		})
	}
}
