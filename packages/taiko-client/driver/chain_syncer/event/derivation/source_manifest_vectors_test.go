package derivation

import (
	"encoding/hex"
	"encoding/json"
	"math/big"
	"os"
	"testing"

	"github.com/ethereum/go-ethereum/params"
	"github.com/ethereum/go-ethereum/rlp"
	"github.com/stretchr/testify/require"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/manifest"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/pkg/rpc"
)

type manifestVector struct {
	Name     string `json:"name"`
	Payload  string `json:"payload_hex"`
	Offset   int    `json:"offset"`
	Default  bool   `json:"expect_default"`
	Expected string `json:"expected_manifest_rlp_hex"`
}

func loadManifestVectors(t *testing.T) []manifestVector {
	t.Helper()
	raw, err := os.ReadFile("../../../../../../testdata/derivation_vectors/manifest_cases.json")
	require.NoError(t, err)
	var corpus struct {
		Version int              `json:"schema_version"`
		Cases   []manifestVector `json:"cases"`
	}
	require.NoError(t, json.Unmarshal(raw, &corpus))
	require.Equal(t, 1, corpus.Version)
	require.NotEmpty(t, corpus.Cases)
	return corpus.Cases
}

func vectorBytes(t *testing.T, encoded string) []byte {
	t.Helper()
	raw, err := hex.DecodeString(encoded)
	require.NoError(t, err)
	return raw
}

func vectorFetcher() *DerivationSourceFetcher {
	return &DerivationSourceFetcher{cli: &rpc.Client{L2: &rpc.EthClient{ChainID: params.TaikoInternalNetworkID}}}
}

func normalizeSourceRLP(t *testing.T, payload *DerivationSourcePayload) []byte {
	t.Helper()
	m := &manifest.DerivationSourceManifest{}
	if payload.Default {
		m.Blocks = []*manifest.BlockManifest{{}}
	} else {
		for _, block := range payload.BlockPayloads {
			m.Blocks = append(m.Blocks, &block.BlockManifest)
		}
	}
	b, err := rlp.EncodeToBytes(m)
	require.NoError(t, err)
	return b
}

// A lost grammar check must retain the hostile source and fail these expectations.
func TestManifestVectors(t *testing.T) {
	for _, v := range loadManifestVectors(t) {
		t.Run(v.Name, func(t *testing.T) {
			meta := shastaMetaWithTimestamp(1000)
			meta.GetEventData().Sources[0].BlobSlice.Offset = big.NewInt(int64(v.Offset))
			got, err := vectorFetcher().manifestFromBlobBytes(vectorBytes(t, v.Payload), meta, 0)
			require.NoError(t, err)
			require.Equal(t, v.Default, got.Default)
			require.Equal(t, vectorBytes(t, v.Expected), normalizeSourceRLP(t, got))
		})
	}
}
