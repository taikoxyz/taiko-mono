// Only staged into an isolated six-node devnet. Delay the delivery of a
// single member's precommit while leaving its local signing path intact.
package main

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/cometbft/cometbft/consensus"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/node"
	"github.com/cometbft/cometbft/p2p"
	cmtcons "github.com/cometbft/cometbft/proto/tendermint/consensus"
	cmtproto "github.com/cometbft/cometbft/proto/tendermint/types"
	"github.com/cometbft/cometbft/types"
)

type deliveryQueue struct {
	// Preserve SwitchToConsensus and IngestVerifiedBlock for block sync.
	*consensus.Reactor
	home, chain string
}

func delayAtHandover(home string) node.Option {
	return func(n *node.Node) {
		original := n.ConsensusReactor()
		if original == nil {
			panic("missing consensus reactor")
		}
		queue := &deliveryQueue{original, home, n.GenesisDoc().ChainID}
		node.CustomReactors(map[string]p2p.Reactor{"CONSENSUS": queue})(n)
	}
}

func (q *deliveryQueue) Receive(e p2p.Envelope) {
	msg, ok := e.Message.(*cmtcons.Vote)
	if ok && e.ChannelID == consensus.VoteChannel && msg.Vote != nil &&
		msg.Vote.Type == cmtproto.PrecommitType && (msg.Vote.Height == 138 || msg.Vote.Height == 139 || msg.Vote.Height == 226) &&
		len(msg.Vote.BlockID.Hash) != 0 && q.queue(e, msg.Vote) {
		return
	}
	q.Reactor.Receive(e)
}

func (q *deliveryQueue) queue(e p2p.Envelope, raw *cmtproto.Vote) bool {
	// Each temporary home names one height and a public fixture key.
	prefix := filepath.Join(q.home, fmt.Sprintf("formal-vote-%d", raw.Height))
	keyBytes, err := os.ReadFile(prefix + ".pub")
	if os.IsNotExist(err) {
		return false
	}
	if err != nil || len(keyBytes) != secp256k1eth.PubKeySize {
		panic("bad delivery fixture key")
	}
	key := secp256k1eth.PubKey(keyBytes)
	if !bytes.Equal(key.Address(), raw.ValidatorAddress) {
		return false
	}
	vote, err := types.VoteFromProto(raw)
	if err != nil || vote.Verify(q.chain, key) != nil {
		panic("unverified fixture vote")
	}
	receipt := fmt.Sprintf("%s-%d", prefix, vote.Round)
	hash := hex.EncodeToString(vote.BlockID.Hash)
	publish(receipt+".queued", hash)
	forward := func() {
		// Acknowledgement records handoff to the original reactor.
		// The successor independently establishes inclusion.
		q.Reactor.Receive(e)
		publish(receipt+".sent", hash)
	}
	if _, err := os.Stat(prefix + ".release"); err == nil {
		forward()
		return true
	} else if !os.IsNotExist(err) {
		panic(err)
	}
	go func() {
		tick := time.NewTicker(20 * time.Millisecond)
		defer tick.Stop()
		for {
			select {
			case <-q.Quit():
				return
			case <-tick.C:
				if _, err := os.Stat(prefix + ".release"); os.IsNotExist(err) {
					continue
				} else if err != nil {
					panic(err)
				}
				forward()
				return
			}
		}
	}()
	return true
}

func publish(path, hash string) {
	// Publish atomically so the observer never reads a partial block ID.
	f, err := os.CreateTemp(filepath.Dir(path), ".receipt-*")
	if err != nil {
		panic(err)
	}
	if _, err := f.WriteString(hash); err != nil {
		panic(err)
	}
	if err := f.Close(); err != nil {
		panic(err)
	}
	if err := os.Rename(f.Name(), path); err != nil {
		panic(err)
	}
}
