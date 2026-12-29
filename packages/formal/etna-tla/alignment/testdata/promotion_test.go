package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	abcicli "github.com/cometbft/cometbft/abci/client"
	abci "github.com/cometbft/cometbft/abci/types"
	"github.com/cometbft/cometbft/crypto/secp256k1eth"
	"github.com/cometbft/cometbft/privval"
	"github.com/stretchr/testify/require"
)

// Adapt the committed KVStore height to the two fields that Etna serves
// on /status. Info reports zero before the first generation commit, while
// /status already reports the height of the installed checkpoint.
type promotionStatus struct {
	abcicli.Client
	t       *testing.T
	head    int64
	phase   string
	queries int
}

func (s *promotionStatus) Query(_ context.Context, req *abci.RequestQuery) (*abci.ResponseQuery, error) {
	s.queries++
	require.Equal(s.t, "/status", req.Path)
	value := fmt.Sprintf("{\"head\":%d,\"trust_phase\":%q}", s.head, s.phase)
	return &abci.ResponseQuery{Value: []byte(value)}, nil
}

func promotionTrace(t *testing.T, initial, target, poll, cut int64) [][]int64 {
	signer := privval.NewFilePV(secp256k1eth.GenPrivKey(), "", "")
	signer.LastSignState.Height = target
	record := filepath.Join(t.TempDir(), "validator-key")
	var rows [][]int64
	// Poll inside the actual write callbacks. Polling at Commit still
	// permits the consensus save to complete before the cold restart.
	persistenceTrace(t, initial, target, cut, func(disk []int64) {
		event, head, block, state := disk[3], disk[4], disk[5], disk[6]
		if head == 0 {
			head = initial - 1
		}
		emit := func(step, gate, result, replayed int64) {
			rows = append(rows, []int64{initial, target, poll, cut, step, head, block, state, gate, result, replayed})
		}
		check := func(step int64) {
			require.NoFileExists(t, record)
			app := &promotionStatus{t: t, head: head, phase: "catching_up"}
			require.NotEmpty(t, keyMustWait(app, signer, record))
			app.phase = "ready"
			var gate int64 = 1
			if keyMustWait(app, signer, record) == "" {
				gate = 2
			}
			require.Equal(t, 2, app.queries)
			emit(step, gate, 0, 0)
		}
		switch event {
		case 1, 2, 3:
			check(event)
		case 4, 5:
			emit(event, 0, 0, 0)
			if event == poll {
				check(6)
			}
		case 6:
			// Fresh open before NewNode, still without the ownership marker.
			check(7)
		case 7:
			// Both promotion cuts follow app Commit. A replay here must
			// use the saved response without invoking the live app.
			require.Equal(t, []int64{0, 0, 0}, disk[10:13], "promotion repeated an app call")
			emit(8, 0, disk[8], disk[9])
		}
	})
	return rows
}

func TestEtnaPromotion(t *testing.T) {
	var cases [][]int64
	if raw := os.Getenv("ETNA_PROMOTION"); raw != "" {
		require.NoError(t, json.Unmarshal([]byte(raw), &cases))
		require.NotEmpty(t, cases)
	} else {
		for _, pair := range [][2]int64{{7, 7}, {7, 12}, {1001, 1001}, {1001, 1006}} {
			for _, times := range [][2]int64{{4, 4}, {4, 5}, {5, 5}} {
				cases = append(cases, []int64{pair[0], pair[1], times[0], times[1]})
			}
		}
	}
	for _, c := range cases {
		require.Len(t, c, 4)
		require.Contains(t, [][2]int64{{7, 7}, {7, 11}, {7, 12}, {1001, 1001}, {1001, 1006}}, [2]int64{c[0], c[1]})
		require.True(t, 4 <= c[2] && c[2] <= c[3] && c[3] <= 5, "invalid timing %v", c[2:])
		t.Run(fmt.Sprint(c), func(t *testing.T) {
			data, err := json.Marshal(promotionTrace(t, c[0], c[1], c[2], c[3]))
			require.NoError(t, err)
			fmt.Println("ETNA " + string(data))
		})
	}
}
