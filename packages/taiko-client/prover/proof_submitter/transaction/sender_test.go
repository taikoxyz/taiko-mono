package transaction

import (
	"os"
	"testing"

	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/suite"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
)

type TransactionTestSuite struct {
	testutils.ClientTestSuite
	builder *ProveBatchesTxBuilder
}

func (s *TransactionTestSuite) SetupTest() {
	s.ClientTestSuite.SetupTest()

	s.builder = NewProveBatchesTxBuilder(
		s.RPCClient,
		common.HexToAddress(os.Getenv("INBOX")),
	)
}

func TestTxSenderTestSuite(t *testing.T) {
	suite.Run(t, new(TransactionTestSuite))
}
