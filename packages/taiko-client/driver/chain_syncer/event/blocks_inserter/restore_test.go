package blocksinserter

import (
	"context"
	"errors"
	"math/big"
	"testing"

	"github.com/ethereum/go-ethereum/beacon/engine"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/rawdb"
	"github.com/ethereum/go-ethereum/core/types"
	gethrpc "github.com/ethereum/go-ethereum/rpc"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

// restoreTestEngine serves the engine API calls made while restoring the head.
type restoreTestEngine struct {
	head   common.Hash
	status string
}

func (e *restoreTestEngine) ForkchoiceUpdatedV2(
	fc engine.ForkchoiceStateV1,
	_ *engine.PayloadAttributes,
) (engine.ForkChoiceResponse, error) {
	e.head = fc.HeadBlockHash
	return engine.ForkChoiceResponse{PayloadStatus: engine.PayloadStatusV1{Status: e.status}}, nil
}

// restoreTestTaikoAuth serves the L1 origin write made while restoring the L1 origin.
type restoreTestTaikoAuth struct {
	err      error
	l1Origin *rawdb.L1Origin
}

func (a *restoreTestTaikoAuth) UpdateL1Origin(l1Origin *rawdb.L1Origin) (*rawdb.L1Origin, error) {
	if a.err != nil {
		return nil, a.err
	}
	a.l1Origin = l1Origin
	return l1Origin, nil
}

func newRestoreTestClient(t *testing.T, eng *restoreTestEngine, auth *restoreTestTaikoAuth) *rpc.Client {
	server := gethrpc.NewServer()
	t.Cleanup(server.Stop)
	require.NoError(t, server.RegisterName("engine", eng))
	require.NoError(t, server.RegisterName("taikoAuth", auth))

	client := gethrpc.DialInProc(server)
	t.Cleanup(client.Close)

	return &rpc.Client{L2Engine: &rpc.EngineClient{Client: client}}
}

func TestRestoreHeadAndL1Origin(t *testing.T) {
	head := &types.Header{Number: big.NewInt(7)}
	l1Origin := &rawdb.L1Origin{BlockID: big.NewInt(8), L2BlockHash: common.Hash{8}}

	eng := &restoreTestEngine{status: engine.VALID}
	auth := &restoreTestTaikoAuth{}
	require.NoError(t, restoreHeadAndL1Origin(
		context.Background(),
		newRestoreTestClient(t, eng, auth),
		head,
		l1Origin,
	))
	require.Equal(t, head.Hash(), eng.head)
	require.Equal(t, l1Origin.L2BlockHash, auth.l1Origin.L2BlockHash)
}

func TestRestoreHeadAndL1OriginRestoresHeadWhenL1OriginFails(t *testing.T) {
	head := &types.Header{Number: big.NewInt(7)}

	eng := &restoreTestEngine{status: engine.VALID}
	err := restoreHeadAndL1Origin(
		context.Background(),
		newRestoreTestClient(t, eng, &restoreTestTaikoAuth{err: errors.New("write failed")}),
		head,
		&rawdb.L1Origin{BlockID: big.NewInt(8)},
	)
	require.ErrorContains(t, err, "failed to restore L1Origin 8")
	require.Equal(t, head.Hash(), eng.head)
}

func TestRestoreHeadAndL1OriginReportsBothFailures(t *testing.T) {
	err := restoreHeadAndL1Origin(
		context.Background(),
		newRestoreTestClient(
			t,
			&restoreTestEngine{status: engine.INVALID},
			&restoreTestTaikoAuth{err: errors.New("write failed")},
		),
		&types.Header{Number: big.NewInt(7)},
		&rawdb.L1Origin{BlockID: big.NewInt(8)},
	)
	require.ErrorContains(t, err, "failed to restore L1Origin 8")
	require.ErrorContains(t, err, "when restoring head")
}
