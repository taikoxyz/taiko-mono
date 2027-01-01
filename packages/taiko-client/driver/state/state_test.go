package state

import (
	"context"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
)

type DriverStateTestSuite struct {
	testutils.ClientTestSuite
	ctx    context.Context
	cancel context.CancelFunc
	s      *State
}

func (s *DriverStateTestSuite) SetupTest() {
	s.ClientTestSuite.SetupTest()
	s.ctx, s.cancel = context.WithCancel(context.Background())
	state, err := New(s.ctx, s.RPCClient)
	s.Nil(err)
	s.s = state
}

func (s *DriverStateTestSuite) TearDownTest() {
	defer s.ClientTestSuite.TearDownTest()
	s.cancel()
}

func (s *DriverStateTestSuite) TestClose() {
	s.cancel()
	s.NotPanics(s.s.Close)
}

func (s *DriverStateTestSuite) TestGetL2Head() {
	s.s.setL2Head(&types.Header{Number: common.Big256})
	s.s.setL2Head(nil)
	s.Equal(common.Big256, s.s.GetL2Head().Number)
}

func (s *DriverStateTestSuite) TestNewDriverContextErr() {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	state, err := New(ctx, s.RPCClient)
	s.Nil(state)
	s.ErrorContains(err, "context canceled")
}

func TestDriverStateTestSuite(t *testing.T) {
	suite.Run(t, new(DriverStateTestSuite))
}
