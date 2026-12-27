package consensus

import (
	"testing"

	dbm "github.com/cometbft/cometbft-db"
	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	cfg "github.com/cometbft/cometbft/config"
	cstypes "github.com/cometbft/cometbft/consensus/types"
	"github.com/cometbft/cometbft/libs/log"
	"github.com/cometbft/cometbft/mempool"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/proxy"
	sm "github.com/cometbft/cometbft/state"
	"github.com/cometbft/cometbft/store"
	"github.com/cometbft/cometbft/types"
	"github.com/stretchr/testify/require"
)

// A refusal at the signer boundary still consumes the round step.
type refusingValidator struct {
	types.PrivValidator
	requests int
}

func (v *refusingValidator) SignVote(string, *cmtproto.Vote) error {
	v.requests++
	return types.ErroringMockPVErr
}

// CheckPrevote drives the first round synchronously, without starting a reactor or timers.
// Both local states receive the proposal signed by the full replay proposer.
func CheckPrevote(t *testing.T, st sm.State, stateStore sm.Store, seen *types.Commit,
	block *types.Block, keys map[string]types.PrivValidator, wantProposal bool,
) {
	t.Helper()
	blocks := store.NewBlockStore(dbm.NewMemDB())
	defer blocks.Close()
	require.NoError(t, blocks.SaveSeenCommit(st.LastBlockHeight, seen))
	app := proxy.NewAppConnConsensus(abcicli.NewLocalClient(nil, &abci.BaseApplication{}), proxy.NopMetrics())
	pool, evidence := &mempool.NopMempool{}, sm.EmptyEvidencePool{}
	executor := sm.NewBlockExecutor(stateStore, log.NewNopLogger(), app, pool, evidence, blocks)
	bus := types.NewEventBus()
	require.NoError(t, bus.Start())
	defer bus.Stop()

	parts, err := block.MakePartSet(types.BlockPartSizeBytes)
	require.NoError(t, err)
	id := types.BlockID{Hash: block.Hash(), PartSetHeader: parts.Header()}
	proposal := types.NewProposal(block.Height, 0, -1, id)
	proposal.Timestamp = block.Time // Identical signed proposal across all runs.
	pb := proposal.ToProto()
	proposer := keys[block.ProposerAddress.String()]
	require.NotNil(t, proposer)
	require.NoError(t, proposer.SignProposal(st.ChainID, pb))
	proposal.Signature = pb.Signature
	require.NoError(t, proposal.ValidateBasic())
	_, author := st.Validators.GetByAddress(block.ProposerAddress)
	require.NotNil(t, author)
	require.True(t, author.PubKey.VerifySignature(types.ProposalSignBytes(st.ChainID, pb), proposal.Signature))

	voter := st.Validators.Validators[1]
	require.NotEqual(t, voter.Address, block.ProposerAddress)
	require.NotEqual(t, voter.Address, st.Validators.GetProposer().Address)
	key := keys[voter.Address.String()]
	require.NotNil(t, key)
	closed := &refusingValidator{PrivValidator: key}
	for _, signer := range []types.PrivValidator{closed, key} {
		cs := NewState(cfg.DefaultConsensusConfig(), st, executor, blocks, pool, evidence)
		cs.SetEventBus(bus)
		cs.SetPrivValidator(signer)
		cs.updateRoundStep(0, cstypes.RoundStepPropose)
		err := cs.defaultSetProposal(proposal)
		if wantProposal {
			require.NoError(t, err)
			for i := 0; i < int(parts.Total()); i++ {
				added, err := cs.addProposalBlockPart(&BlockPartMessage{Height: block.Height, Part: parts.GetPart(i)}, "")
				require.NoError(t, err)
				require.True(t, added)
			}
			cs.handleCompleteProposal(block.Height)
		} else {
			require.ErrorIs(t, err, ErrInvalidProposalSignature)
			require.Nil(t, cs.Proposal)
			cs.handleTimeout(timeoutInfo{Height: block.Height, Step: cstypes.RoundStepPropose}, cs.RoundState)
		}
		require.Equal(t, cstypes.RoundStepPrevote, cs.Step)
		if signer == closed {
			require.Equal(t, 1, closed.requests)
			require.Empty(t, cs.internalMsgQueue)
			continue
		}
		require.Len(t, cs.internalMsgQueue, 1)
		vote := (<-cs.internalMsgQueue).Msg.(*VoteMessage).Vote
		require.Equal(t, cmtproto.PrevoteType, vote.Type)
		require.Equal(t, block.Height, vote.Height)
		require.Zero(t, vote.Round)
		require.Equal(t, int32(1), vote.ValidatorIndex)
		require.NoError(t, vote.Verify(st.ChainID, voter.PubKey))
		if wantProposal {
			require.True(t, vote.BlockID.Equals(id))
			t.Logf("height %d accepted proposal, signed block prevote", block.Height)
		} else {
			require.True(t, vote.BlockID.IsZero())
			t.Logf("height %d rejected proposal, signed nil prevote on timeout", block.Height)
		}
	}
}
