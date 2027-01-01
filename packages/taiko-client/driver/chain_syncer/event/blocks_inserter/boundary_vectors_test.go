package blocksinserter

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"testing"

	opeth "github.com/ethereum-optimism/optimism/op-service/eth"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto/kzg4844"
	"github.com/ethereum/go-ethereum/rlp"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/metadata"
	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/driver/chain_syncer/event/derivation"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

type boundaryParent struct {
	Number            uint64 `json:"number"`
	Timestamp         uint64 `json:"timestamp"`
	GasLimit          uint64 `json:"gas_limit"`
	AnchorBlockNumber uint64 `json:"anchor_block_number"`
}

type boundaryBlock struct {
	Number            uint64 `json:"number"`
	Timestamp         uint64 `json:"timestamp"`
	Coinbase          string `json:"coinbase"`
	AnchorBlockNumber uint64 `json:"anchor_block_number"`
	GasLimit          uint64 `json:"gas_limit"`
	TransactionsRLP   string `json:"transactions_rlp_hex"`
	Forced            bool   `json:"is_forced_inclusion"`
}

type boundaryHeader struct {
	GasLimit          uint64 `json:"gas_limit"`
	ExtraData         string `json:"extra_data_hex"`
	AnchorBlockNumber uint64 `json:"anchor_block_number"`
	TransactionsRLP   string `json:"transactions_rlp_hex"`
	AnchorFirst       bool   `json:"anchor_first"`
}

type boundaryOutput struct {
	ExtractedManifests []string         `json:"extracted_manifests_rlp_hex"`
	SourceBlockCounts  []int            `json:"source_block_counts"`
	Blocks             []boundaryBlock  `json:"blocks"`
	Headers            []boundaryHeader `json:"headers"`
	NextParent         boundaryParent   `json:"next_parent"`
}

type boundarySource struct {
	Forced   bool    `json:"is_forced_inclusion"`
	HasBlobs bool    `json:"has_blobs"`
	Offset   uint64  `json:"offset"`
	Payload  *string `json:"payload_hex"`
}

type boundaryCase struct {
	Name     string `json:"name"`
	Category string `json:"category"`
	ChainID  uint64 `json:"chain_id"`
	Proposal struct {
		Timestamp          uint64 `json:"timestamp"`
		OriginBlockNumber  uint64 `json:"origin_block_number"`
		Proposer           string `json:"proposer"`
		ProposalID         uint64 `json:"proposal_id"`
		BasefeeSharingPctg uint8  `json:"basefee_sharing_pctg"`
	} `json:"proposal"`
	Parent   boundaryParent   `json:"parent"`
	Sources  []boundarySource `json:"sources"`
	Expected boundaryOutput   `json:"expected"`
}

func loadBoundaryVectors(t *testing.T) []boundaryCase {
	t.Helper()
	path := "../../../../../../testdata/derivation_vectors/boundary_cases.json"
	if override := os.Getenv("TAIKO_DERIVATION_BOUNDARY_VECTORS"); override != "" {
		path = override
	}
	raw, err := os.ReadFile(path)
	require.NoError(t, err)
	var corpus struct {
		Version int            `json:"schema_version"`
		Cases   []boundaryCase `json:"cases"`
	}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.DisallowUnknownFields()
	require.NoError(t, decoder.Decode(&corpus))
	require.ErrorIs(t, decoder.Decode(new(any)), io.EOF)
	require.Equal(t, 1, corpus.Version)
	require.NotEmpty(t, corpus.Cases)
	return corpus.Cases
}

// boundaryBlobServer only replaces blob availability: Fetch still runs its no-blob/offset
// guards, real KZG verification, real blob decoding and manifestFromBlobBytes.
type boundaryBlobServer struct {
	endpoint *url.URL
	hashes   map[string][][32]byte
}

func newBoundaryBlobServer(t *testing.T, cases []boundaryCase) *boundaryBlobServer {
	t.Helper()
	fixture := &boundaryBlobServer{hashes: make(map[string][][32]byte)}
	responses := make(map[string]rpc.BlobServerResponse)
	for _, c := range cases {
		for _, source := range c.Sources {
			if !source.HasBlobs {
				continue
			}
			key := boundaryBlobKey(source)
			if _, exists := fixture.hashes[key]; exists {
				continue
			}
			var blobs []*opeth.Blob
			if source.Payload == nil {
				// A committed blob with an invalid encoding, rather than a retriable missing sidecar.
				blob := new(opeth.Blob)
				blob[opeth.VersionOffset] = opeth.EncodingVersion + 1
				blobs = append(blobs, blob)
			} else {
				raw, err := hex.DecodeString(*source.Payload)
				require.NoError(t, err)
				// Offsets at the first-blob boundary can span multiple decoded blobs.
				for len(raw) > 0 || len(blobs) == 0 {
					size := min(len(raw), opeth.MaxBlobDataSize)
					blob := new(opeth.Blob)
					require.NoError(t, blob.FromData(opeth.Data(raw[:size])))
					blobs = append(blobs, blob)
					raw = raw[size:]
				}
			}
			for _, blob := range blobs {
				commitment, err := blob.ComputeKZGCommitment()
				require.NoError(t, err)
				hash := common.Hash(kzg4844.CalcBlobHashV1(sha256.New(), &commitment))
				fixture.hashes[key] = append(fixture.hashes[key], hash)
				responses["/blobs/"+hash.String()] = rpc.BlobServerResponse{
					VersionedHash: hash.String(), Commitment: hex.EncodeToString(commitment[:]), Data: blob.String(),
				}
			}
		}
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		response, ok := responses[r.URL.Path]
		if !ok {
			http.Error(w, "unexpected blob request", http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		if err := json.NewEncoder(w).Encode(response); err != nil {
			t.Errorf("encode blob fixture: %v", err)
		}
	}))
	t.Cleanup(server.Close)
	var err error
	fixture.endpoint, err = url.Parse(server.URL)
	require.NoError(t, err)
	return fixture
}

func boundaryBlobKey(source boundarySource) string {
	if source.Payload == nil {
		return "invalid-blob-encoding"
	}
	return *source.Payload
}

func boundaryMetadata(c boundaryCase, blobs *boundaryBlobServer) *metadata.TaikoProposalMetadataShasta {
	event := &shastaBindings.ShastaInboxClientProposed{
		Id:                 new(big.Int).SetUint64(c.Proposal.ProposalID),
		Proposer:           common.HexToAddress(c.Proposal.Proposer),
		BasefeeSharingPctg: c.Proposal.BasefeeSharingPctg,
		Raw:                types.Log{BlockNumber: c.Proposal.OriginBlockNumber + 1},
	}
	for _, source := range c.Sources {
		var hashes [][32]byte
		if source.HasBlobs {
			hashes = blobs.hashes[boundaryBlobKey(source)]
		}
		event.Sources = append(event.Sources, shastaBindings.IInboxDerivationSource{
			IsForcedInclusion: source.Forced,
			BlobSlice: shastaBindings.LibBlobsBlobSlice{
				BlobHashes: hashes,
				Offset:     new(big.Int).SetUint64(source.Offset),
				Timestamp:  new(big.Int).SetUint64(c.Proposal.Timestamp),
			},
		})
	}
	return metadata.NewTaikoProposalMetadataShasta(event, c.Proposal.Timestamp)
}

func boundaryParentBlock(parent boundaryParent) *types.Block {
	return types.NewBlockWithHeader(&types.Header{
		Number: new(big.Int).SetUint64(parent.Number), Time: parent.Timestamp,
		GasLimit: parent.GasLimit, Difficulty: new(big.Int),
	})
}

func deriveBoundaryVector(t *testing.T, c boundaryCase, blobs *boundaryBlobServer) boundaryOutput {
	t.Helper()
	ctx := context.Background()
	cli := &rpc.Client{L2: &rpc.EthClient{ChainID: new(big.Int).SetUint64(c.ChainID)}}
	fetcher := derivation.NewDerivationSourceFetcher(cli, rpc.NewBlobDataSource(cli, blobs.endpoint))
	meta := boundaryMetadata(c, blobs)
	parent := boundaryParentBlock(c.Parent)
	anchorState := c.Parent.AnchorBlockNumber
	got := boundaryOutput{
		ExtractedManifests: []string{}, SourceBlockCounts: []int{}, Blocks: []boundaryBlock{}, Headers: []boundaryHeader{},
	}
	// The production anchor signer/RPC boundary is represented by one distinctive input transaction.
	// Its contents are outside the contract; its position and the candidates following it are not.
	anchorTx := types.NewTx(&types.LegacyTx{Nonce: 0xfeed, Gas: 1_000_000, Data: []byte("boundary-anchor")})
	parent, err := derivation.ProcessSources(cli, meta, parent,
		func(index int) (*derivation.DerivationSourcePayload, error) {
			payload, err := fetcher.Fetch(ctx, meta, index)
			if err == nil {
				got.ExtractedManifests = append(got.ExtractedManifests, boundaryManifestRLP(t, payload))
			}
			return payload, err
		},
		func(block *types.Block) (uint64, error) {
			require.Equal(t, parent.Hash(), block.Hash())
			return anchorState, nil
		},
		func(sourceIndex int, payload *derivation.DerivationSourcePayload) (*types.Block, error) {
			require.Equal(t, parent.Hash(), payload.ParentBlock.Hash())
			got.SourceBlockCounts = append(got.SourceBlockCounts, len(payload.BlockPayloads))
			for blockIndex := range payload.BlockPayloads {
				plan, err := assembleShastaBlockPlan(meta, payload, parent.Header(), blockIndex)
				require.NoError(t, err, c.Name)
				candidates, err := rlp.EncodeToBytes(plan.payload.Txs)
				require.NoError(t, err)
				got.Blocks = append(got.Blocks, boundaryBlock{
					Number: plan.payload.BlockID.Uint64(), Timestamp: plan.payload.Timestamp,
					Coinbase:          hex.EncodeToString(plan.payload.SuggestedFeeRecipient[:]),
					AnchorBlockNumber: plan.anchorBlockID.Uint64(),
					GasLimit:          plan.payload.GasLimit, TransactionsRLP: hex.EncodeToString(candidates),
					// This is event classification; forced behavior is checked through prepared fields/candidates.
					Forced: meta.GetEventData().Sources[sourceIndex].IsForcedInclusion,
				})
				txListBytes, err := preparePayloadTransactions(plan.payload, anchorTx)
				require.NoError(t, err)
				var txList types.Transactions
				require.NoError(t, rlp.DecodeBytes(txListBytes, &txList))
				require.NotEmpty(t, txList)
				anchorFirst := txList[0].Hash() == anchorTx.Hash()
				// Normalize the actual assembly result, removing the distinguished first anchor only.
				assembledCandidates, err := rlp.EncodeToBytes(txList[1:])
				require.NoError(t, err)
				got.Headers = append(got.Headers, boundaryHeader{
					GasLimit: plan.payload.GasLimit, ExtraData: hex.EncodeToString(plan.payload.ExtraData),
					AnchorBlockNumber: plan.anchorBlockID.Uint64(),
					TransactionsRLP:   hex.EncodeToString(assembledCandidates), AnchorFirst: anchorFirst,
				})
				parent = types.NewBlockWithHeader(&types.Header{
					Number: plan.payload.BlockID, Time: plan.payload.Timestamp, GasLimit: plan.payload.GasLimit,
					Extra: plan.payload.ExtraData, Coinbase: plan.payload.SuggestedFeeRecipient, Difficulty: new(big.Int),
				})
				// Real Anchor state is trusted at this layer; the modeled state never decreases.
				anchorState = max(anchorState, plan.anchorBlockID.Uint64())
			}
			return parent, nil
		})
	require.NoError(t, err)

	got.NextParent = boundaryParent{
		Number: parent.NumberU64(), Timestamp: parent.Time(), GasLimit: parent.GasLimit(), AnchorBlockNumber: anchorState,
	}
	return got
}

func TestDerivationPrefetchFailure(t *testing.T) {
	c := boundaryCase{}
	c.Sources = make([]boundarySource, 2)
	meta := boundaryMetadata(c, nil)
	want := errors.New("second source unavailable")
	var fetched []int
	_, err := derivation.ProcessSources(nil, meta, nil, func(index int) (*derivation.DerivationSourcePayload, error) {
		fetched = append(fetched, index)
		if index == 1 {
			return nil, want
		}
		return &derivation.DerivationSourcePayload{}, nil
	}, nil, nil)
	require.ErrorIs(t, err, want)
	require.Equal(t, []int{0, 1}, fetched)
}

func TestDerivationBoundaryVectors(t *testing.T) {
	cases := loadBoundaryVectors(t)
	blobs := newBoundaryBlobServer(t, cases)
	for _, c := range cases {
		t.Run(c.Name, func(t *testing.T) {
			require.Equal(t, c.Expected, deriveBoundaryVector(t, c, blobs))
		})
	}
}

// These cases cover both sides of Unzen. The block cap follows the proposal time, not the blob time.
func TestDerivationForkSelectionVectors(t *testing.T) {
	raw, err := os.ReadFile("../../../../../../testdata/derivation_vectors/fork_selection_cases.json")
	require.NoError(t, err)
	var corpus struct {
		Version int `json:"schema_version"`
		Cases   []struct {
			Name              string `json:"name"`
			ChainID           uint64 `json:"chain_id"`
			ProposalTimestamp uint64 `json:"proposal_timestamp"`
			Payload           string `json:"payload_hex"`
			Expected          string `json:"expected_manifest_rlp_hex"`
		} `json:"cases"`
	}
	require.NoError(t, json.Unmarshal(raw, &corpus))
	require.Equal(t, 1, corpus.Version)
	require.Len(t, corpus.Cases, 12)
	for _, v := range corpus.Cases {
		t.Run(v.Name, func(t *testing.T) {
			c := boundaryCase{Sources: []boundarySource{{HasBlobs: true, Payload: &v.Payload}}}
			c.Proposal.Timestamp = v.ProposalTimestamp
			blobs := newBoundaryBlobServer(t, []boundaryCase{c})
			meta := boundaryMetadata(c, blobs)
			meta.GetEventData().Sources[0].BlobSlice.Timestamp = big.NewInt(7)

			cli := &rpc.Client{L2: &rpc.EthClient{ChainID: new(big.Int).SetUint64(v.ChainID)}}
			fetcher := derivation.NewDerivationSourceFetcher(cli, rpc.NewBlobDataSource(cli, blobs.endpoint))
			payload, err := fetcher.Fetch(context.Background(), meta, 0)
			require.NoError(t, err)
			require.Equal(t, v.Expected, boundaryManifestRLP(t, payload))
		})
	}
}

func TestDerivationBoundaryFetchGuards(t *testing.T) {
	cases := loadBoundaryVectors(t)
	blobs := newBoundaryBlobServer(t, cases)
	guards := 0
	for _, c := range cases {
		meta := boundaryMetadata(c, blobs)
		for i, source := range c.Sources {
			if source.HasBlobs && source.Offset <= uint64(manifest.BlobBytes-64) {
				continue
			}
			guards++
			t.Run(fmt.Sprintf("%s/source_%d", c.Name, i), func(t *testing.T) {
				// A nil data source makes crossing either production guard fail immediately.
				payload, err := derivation.NewDerivationSourceFetcher(nil, nil).Fetch(context.Background(), meta, i)
				require.NoError(t, err)
				require.True(t, payload.Default)
			})
		}
	}
	require.Positive(t, guards, "corpus must exercise pre-fetch guards")
}

func boundaryManifestRLP(t *testing.T, payload *derivation.DerivationSourcePayload) string {
	t.Helper()
	extracted := &manifest.DerivationSourceManifest{}
	if payload.Default {
		extracted.Blocks = []*manifest.BlockManifest{{}}
	} else {
		for _, block := range payload.BlockPayloads {
			extracted.Blocks = append(extracted.Blocks, &block.BlockManifest)
		}
	}
	raw, err := rlp.EncodeToBytes(extracted)
	require.NoError(t, err)
	return hex.EncodeToString(raw)
}
