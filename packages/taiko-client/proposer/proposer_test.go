package proposer

import (
	"context"
	"crypto/ecdsa"
	"maps"
	"math/big"
	"os"
	"testing"
	"time"

	"github.com/ethereum/go-ethereum/accounts/abi/bind"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/log"
	"github.com/ethereum/go-ethereum/miner"
	"github.com/ethereum/go-ethereum/params"
	"github.com/stretchr/testify/suite"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/beaconsync"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/state"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/internal/testutils"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

type ProposerTestSuite struct {
	testutils.ClientTestSuite
	s      *event.Syncer
	p      *Proposer
	cancel context.CancelFunc
}

func (s *ProposerTestSuite) SetupTest() {
	s.ClientTestSuite.SetupTest()

	state2, err := state.New(context.Background(), s.RPCClient)
	s.Nil(err)

	s.s = event.NewSyncer(
		s.RPCClient,
		state2,
		beaconsync.NewSyncProgressTracker(s.RPCClient.L2),
		s.ParseL1HttpURLFromEnv(),
		nil,
	)

	var (
		l1ProposerPrivKey = s.KeyFromEnv("L1_PROPOSER_PRIVATE_KEY")
		p                 = new(Proposer)
	)

	ctx, cancel := context.WithCancel(context.Background())
	log.Info("Proposer address", "address", crypto.PubkeyToAddress(l1ProposerPrivKey.PublicKey).String())

	s.Nil(p.InitFromConfig(ctx, &Config{
		ClientConfig:            s.ClientConfig(),
		L2SuggestedFeeRecipient: common.HexToAddress(os.Getenv("L2_SUGGESTED_FEE_RECIPIENT")),
		MinProposingInternal:    0,
		ProposeInterval:         1024 * time.Hour,
		MaxTxListsPerEpoch:      1,
		ProposeBatchTxGasLimit:  10_000_000,
		TxmgrConfigs:            s.TxMgrConfig(l1ProposerPrivKey),
	}))

	s.p = p
	s.cancel = cancel
}

func (s *ProposerTestSuite) TestTxPoolContentWithMinTip() {
	if os.Getenv("L2_NODE") != "l2_geth" {
		s.T().Skip("This test is only applicable for L2 Geth node")
	}
	var (
		txsCountForEachSender = 300
		sendersCount          = 5
		originalNonceMap      = make(map[common.Address]uint64)
		privateKeys           []*ecdsa.PrivateKey
		testAddresses         []common.Address
	)
	for i := 0; i < sendersCount; i++ {
		key, err := crypto.GenerateKey()
		s.Nil(err)
		privateKeys = append(privateKeys, key)

		address := crypto.PubkeyToAddress(key.PublicKey)
		testAddresses = append(testAddresses, address)
		nonce, err := s.RPCClient.L2.NonceAt(
			context.Background(),
			crypto.PubkeyToAddress(s.KeyFromEnv("L1_CONTRACT_OWNER_PRIVATE_KEY").PublicKey),
			nil,
		)
		s.Nil(err)
		_, err = testutils.AssembleAndSendTestTx(
			s.RPCClient.L2,
			s.KeyFromEnv("L1_CONTRACT_OWNER_PRIVATE_KEY"),
			nonce+uint64(i),
			&address,
			new(big.Int).SetUint64(10*params.Ether),
			nil,
		)
		s.Nil(err)
	}

	l2Head, err := s.RPCClient.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	// Empty mempool at first.
	for {
		poolContent, err := s.RPCClient.GetPoolContent(
			context.Background(),
			s.p.proposerAddress,
			uint32(l2Head.GasLimit),
			10,
			0,
		)
		s.Nil(err)

		if len(poolContent) > 0 {
			s.L1Mine()
			s.Nil(s.p.ProposeOp(context.Background()))
			s.Nil(s.s.ProcessL1Blocks(context.Background()))
			continue
		}
		break
	}

	for _, address := range testAddresses {
		balance, err := s.RPCClient.L2.BalanceAt(context.Background(), address, nil)
		s.Nil(err)
		s.GreaterOrEqual(balance.Uint64(), uint64(10*params.Ether))
	}

	for _, key := range privateKeys {
		transactOpts, err := bind.NewKeyedTransactorWithChainID(key, s.RPCClient.L2.ChainID)
		s.Nil(err)
		nonce, err := s.RPCClient.L2.PendingNonceAt(context.Background(), transactOpts.From)
		s.Nil(err)
		originalNonceMap[transactOpts.From] = nonce
		for i := 0; i < txsCountForEachSender; i++ {
			_, err := testutils.AssembleAndSendTestTx(
				s.RPCClient.L2, key, nonce+uint64(i), &transactOpts.From, common.Big0, nil,
			)
			s.Nil(err)
		}
	}

	l2Head, err = s.RPCClient.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	for _, testCase := range []struct {
		blockMaxGasLimit     uint32
		maxTransactionsLists uint64
	}{
		{
			uint32(l2Head.GasLimit),
			s.p.MaxTxListsPerEpoch,
		},
		{
			uint32(l2Head.GasLimit),
			s.p.MaxTxListsPerEpoch * uint64(len(privateKeys)),
		},
		{
			uint32(l2Head.GasLimit) / 5,
			200,
		},
	} {
		poolContent, err := s.RPCClient.GetPoolContent(
			context.Background(),
			s.p.proposerAddress,
			testCase.blockMaxGasLimit,
			testCase.maxTransactionsLists,
			0,
		)
		s.Nil(err)
		s.NotEmpty(poolContent)

		nonceMap := maps.Clone(originalNonceMap)
		totalTxs := 0
		for _, txList := range poolContent {
			totalTxs += txList.TxList.Len()
			for _, tx := range txList.TxList {
				sender, err := types.Sender(types.LatestSignerForChainID(s.RPCClient.L2.ChainID), tx)
				s.Nil(err)
				s.Equal(nonceMap[sender], tx.Nonce(), "incorrect nonce of %s", sender)
				nonceMap[sender]++
			}
		}

		s.GreaterOrEqual(int(testCase.maxTransactionsLists), len(poolContent))
		s.LessOrEqual(totalTxs, txsCountForEachSender*len(privateKeys))
		for _, txList := range poolContent {
			s.Greater(txList.TxList.Len(), 0)
			s.GreaterOrEqual(uint64(testCase.blockMaxGasLimit), uint64(txList.TxList.Len())*params.TxGas)
			s.GreaterOrEqual(rpc.BlockMaxTxListBytes, txList.BytesLength)
		}
	}

	s.L1Mine()
	s.Nil(s.p.ProposeOp(context.Background()))
	s.Nil(s.s.ProcessL1Blocks(context.Background()))
}

func (s *ProposerTestSuite) TestProposeOpNoEmptyBlock() {
	defer s.Nil(s.s.ProcessL1Blocks(context.Background()))

	var (
		p              = s.p
		batchSize      = 100
		preBuiltTxList []*miner.PreBuiltTxList
		err            error
	)

	for i := 0; i < batchSize; i++ {
		to := common.BytesToAddress(testutils.RandomBytes(32))
		nonce, err := s.RPCClient.L2.PendingNonceAt(context.Background(), s.TestAddr)
		s.Nil(err)
		_, err = testutils.AssembleAndSendTestTx(s.RPCClient.L2, s.TestAddrPrivKey, nonce, &to, nil, nil)
		s.Nil(err)
	}

	l2Head, err := s.RPCClient.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	for i := 0; i < 3 && len(preBuiltTxList) == 0; i++ {
		preBuiltTxList, err = s.RPCClient.GetPoolContent(
			context.Background(),
			p.proposerAddress,
			uint32(l2Head.GasLimit),
			p.MaxTxListsPerEpoch,
			0,
		)
		time.Sleep(time.Second)
	}
	s.Nil(err)
	s.Equal(true, len(preBuiltTxList) > 0)

	p.ProposeInterval = time.Second
	p.MinProposingInternal = time.Minute
	s.Nil(p.ProposeOp(context.Background()))
}

func (s *ProposerTestSuite) TestProposeOp() {
	sink1 := make(chan *shastaBindings.ShastaInboxClientProposed)
	sub1, err := s.RPCClient.ShastaClients.Inbox.WatchProposed(nil, sink1, nil, nil)
	s.Nil(err)

	defer func() {
		sub1.Unsubscribe()
		close(sink1)
	}()

	to := common.BytesToAddress(testutils.RandomBytes(32))
	nonce, err := s.RPCClient.L2.PendingNonceAt(context.Background(), s.TestAddr)
	s.Nil(err)
	_, err = testutils.AssembleAndSendTestTx(s.RPCClient.L2, s.TestAddrPrivKey, nonce, &to, common.Big1, nil)
	s.Nil(err)

	s.Nil(s.p.ProposeOp(context.Background()))

	s.NotNil(<-sink1)
}

func (s *ProposerTestSuite) TestProposeTwiceInOneL1Block() {
	s.Nil(s.p.ProposeTxLists(context.Background(), []types.Transactions{{}}))
	l1Head, err := s.RPCClient.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	// The second proposal waits for this block, then lands in the block after it.
	time.AfterFunc(time.Second, s.L1Mine)
	s.Nil(s.p.ProposeTxLists(context.Background(), []types.Transactions{{}}))

	state, err := s.RPCClient.GetCoreState(nil)
	s.Nil(err)
	s.Equal(l1Head.Number.Uint64()+2, state.LastProposalBlockId.Uint64())
}

func (s *ProposerTestSuite) TestProposeEmptyBlockOp() {
	s.p.MinProposingInternal = 1 * time.Second
	s.p.lastProposedAt = time.Now().Add(-10 * time.Second)
	s.Nil(s.p.ProposeOp(context.Background()))
}

func (s *ProposerTestSuite) TestNextProposingDelay() {
	s.p.ProposeInterval = 1 * time.Hour
	s.Equal(time.Hour, s.p.nextProposingDelay())

	s.p.ProposeInterval = 0
	for i := 0; i < 1000; i++ {
		delay := s.p.nextProposingDelay()
		s.GreaterOrEqual(delay, 12*time.Second)
		s.LessOrEqual(delay, 120*time.Second)
	}
}

func (s *ProposerTestSuite) TestProposeMultiBlobsInOneBatch() {
	l2Head1, err := s.RPCClient.L2.HeaderByNumber(context.Background(), nil)
	s.Nil(err)

	// Propose two transaction lists at once, which become two L2 blocks.
	var (
		batchSize    = 2
		txNumInBatch = 150
		txsBatch     = make([]types.Transactions, batchSize)
	)
	testAddrNonce, err := s.RPCClient.L2.NonceAt(context.Background(), s.TestAddr, l2Head1.Number)
	s.Nil(err)

	for i := 0; i < batchSize; i++ {
		for j := 0; j < txNumInBatch; j++ {
			to := common.BytesToAddress(testutils.RandomBytes(32))

			tx, err := testutils.AssembleTestTx(
				s.RPCClient.L2,
				s.TestAddrPrivKey,
				uint64(i*txNumInBatch+int(testAddrNonce)+j),
				&to,
				common.Big1,
				testutils.RandomBytes(500),
			)
			s.Nil(err)
			txsBatch[i] = append(txsBatch[i], tx)
		}
	}

	l1Head, err := s.RPCClient.L1.HeaderByNumber(context.Background(), nil)
	s.Nil(err)
	s.SetNextBlockTimestamp(l1Head.Time + uint64(batchSize-1))

	s.Nil(s.p.ProposeTxLists(context.Background(), txsBatch))
	s.Nil(s.s.ProcessL1Blocks(context.Background()))

	l2Head2, err := s.RPCClient.L2.BlockByNumber(context.Background(), nil)
	s.Nil(err)
	s.Equal(l2Head1.Number.Uint64()+uint64(batchSize), l2Head2.Number().Uint64())
	s.Equal(txNumInBatch+1, l2Head2.Transactions().Len())

	l2Head3, err := s.RPCClient.L2.BlockByHash(context.Background(), l2Head2.ParentHash())
	s.Nil(err)
	s.Equal(txNumInBatch+1, l2Head3.Transactions().Len())
}

func (s *ProposerTestSuite) TestStartClose() {
	s.p.Start()
	s.cancel()
	s.NotPanics(func() { s.p.Close(s.p.ctx) })
}

func TestProposerTestSuite(t *testing.T) {
	suite.Run(t, new(ProposerTestSuite))
}
