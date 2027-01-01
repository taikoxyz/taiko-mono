package prover

import (
	"os"
	"testing"
	"time"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/common"
	"github.com/stretchr/testify/require"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/encoding"
	"github.com/taikoxyz/taiko-mono/packages/taiko-client/cmd/flags"
)

var proverKeyArgs = []string{"--" + flags.L1ProverPrivKey.Name, encoding.GoldenTouchPrivKey}

func TestNewConfigFromCliContext(t *testing.T) {
	apiKeyPath := t.TempDir() + "/api-key.txt"
	require.NoError(t, os.WriteFile(apiKeyPath, []byte("  secret-key  \n"), 0o600))

	cfg := newTestConfigFromCLI(
		t,
		"--"+flags.L1BeaconEndpoint.Name, "http://localhost:5052",
		"--"+flags.RPCTimeout.Name, "5s",
		"--"+flags.RaikoApiKeyPath.Name, apiKeyPath,
		"--"+flags.RaikoRequestTimeout.Name, "7s",
	)

	require.Equal(t, "ws://localhost:8546", cfg.L1Endpoint)
	require.Equal(t, "http://localhost:5052", cfg.L1BeaconEndpoint)
	require.Equal(t, "ws://localhost:9546", cfg.L2Endpoint)
	require.Equal(t, "http://localhost:8551", cfg.L2EngineEndpoint)
	require.NotEmpty(t, cfg.JwtSecret)
	require.Equal(t, common.HexToAddress("0xaa"), cfg.InboxAddress)
	require.Equal(t, common.HexToAddress("0xbb"), cfg.TaikoAnchorAddress)
	require.Equal(t, 5*time.Second, cfg.Timeout)
	require.Equal(t, "http://raiko.host", cfg.RaikoHostEndpoint)
	require.Equal(t, "secret-key", cfg.RaikoApiKey)
	require.Equal(t, 7*time.Second, cfg.RaikoRequestTimeout)
}

func TestNewConfigFromCliContextDefaults(t *testing.T) {
	cfg := newTestConfigFromCLI(t)

	require.Zero(t, cfg.MaxRisc0ProofProposalDistance)
	require.False(t, cfg.ForceSP1Proof)
	require.Zero(t, cfg.SP1ProofPercentage)
	require.Equal(t, uint64(1), cfg.ZKVMProofBufferSize)
	require.False(t, cfg.ForceSGXProof)
	require.False(t, cfg.SGXRethCompanionProof)
}

// One run per flag: with all flags in one run, two crossed flags would go unnoticed.
func TestNewConfigFromCliContextProofFlags(t *testing.T) {
	require.Equal(t, uint64(12), newTestConfigFromCLI(
		t, "--"+flags.MaxRisc0ProofProposalDistance.Name, "12",
	).MaxRisc0ProofProposalDistance)
	require.Equal(t, uint64(5), newTestConfigFromCLI(t, "--"+flags.ZKVMBatchSize.Name, "5").ZKVMProofBufferSize)
	require.True(t, newTestConfigFromCLI(t, "--"+flags.ForceSP1Proof.Name).ForceSP1Proof)
	require.True(t, newTestConfigFromCLI(t, "--"+flags.ForceSGXProof.Name).ForceSGXProof)
	require.True(t, newTestConfigFromCLI(t, "--"+flags.SGXRethCompanionProof.Name).SGXRethCompanionProof)
}

func TestNewConfigFromCliContextMaxRisc0ProofProposalDistance(t *testing.T) {
	t.Run("rejects removed legacy flag", func(t *testing.T) {
		err := runTestConfigFromCLI(t, "--prover.maxZKProofProposalDistance", "13")

		require.ErrorContains(t, err, "flag provided but not defined")
	})
}

func TestNewConfigFromCliContextSP1ProofPercentage(t *testing.T) {
	t.Run("accepts the default with any batch size", func(t *testing.T) {
		cfg := newTestConfigFromCLI(t, "--"+flags.ZKVMBatchSize.Name, "3")

		require.Zero(t, cfg.SP1ProofPercentage)
	})

	t.Run("accepts runs that fill whole batches", func(t *testing.T) {
		cfg := newTestConfigFromCLI(
			t,
			"--"+flags.SP1ProofPercentage.Name, "30",
			"--"+flags.ZKVMBatchSize.Name, "5",
		)

		require.Equal(t, uint64(30), cfg.SP1ProofPercentage)
	})

	t.Run("accepts 100 with any batch size", func(t *testing.T) {
		cfg := newTestConfigFromCLI(
			t,
			"--"+flags.SP1ProofPercentage.Name, "100",
			"--"+flags.ZKVMBatchSize.Name, "3",
		)

		require.Equal(t, uint64(100), cfg.SP1ProofPercentage)
	})

	t.Run("rejects values above 100", func(t *testing.T) {
		err := runTestConfigFromCLI(t, "--"+flags.SP1ProofPercentage.Name, "101")

		require.ErrorContains(t, err, "--"+flags.SP1ProofPercentage.Name+" must be at most 100")
	})

	t.Run("rejects an SP1 share that does not fill whole batches", func(t *testing.T) {
		err := runTestConfigFromCLI(
			t,
			"--"+flags.SP1ProofPercentage.Name, "33",
			"--"+flags.ZKVMBatchSize.Name, "5",
		)

		require.ErrorContains(t, err, "must both be multiples of --"+flags.ZKVMBatchSize.Name)
	})

	t.Run("rejects a RISC0 remainder that does not fill whole batches", func(t *testing.T) {
		err := runTestConfigFromCLI(
			t,
			"--"+flags.SP1ProofPercentage.Name, "30",
			"--"+flags.ZKVMBatchSize.Name, "3",
		)

		require.ErrorContains(t, err, "must both be multiples of --"+flags.ZKVMBatchSize.Name)
	})
}

func TestNewConfigFromCliContextZKVMBatchSize(t *testing.T) {
	t.Run("rejects zero", func(t *testing.T) {
		err := runTestConfigFromCLI(t, "--"+flags.ZKVMBatchSize.Name, "0")

		require.ErrorContains(t, err, "--"+flags.ZKVMBatchSize.Name+" must be greater than zero")
	})
}

func TestNewConfigFromCliContextSGXRethCompanionProof(t *testing.T) {
	t.Run("rejects force sgx proof", func(t *testing.T) {
		err := runTestConfigFromCLI(
			t,
			"--"+flags.SGXRethCompanionProof.Name,
			"--"+flags.ForceSGXProof.Name,
		)

		require.ErrorContains(
			t,
			err,
			"--"+flags.SGXRethCompanionProof.Name+" cannot be combined with --"+flags.ForceSGXProof.Name,
		)
	})
}

func TestNewConfigFromCliContextRequiresRaikoHost(t *testing.T) {
	err := runTestConfigFromCLI(t, "--"+flags.RaikoHostEndpoint.Name, "")

	require.ErrorContains(t, err, "--"+flags.RaikoHostEndpoint.Name)
}

func newTestConfigFromCLI(t *testing.T, extraArgs ...string) *Config {
	t.Helper()

	cfg, err := newConfigFromProverFlags(t, append(proverKeyArgs, extraArgs...)...)
	require.NoError(t, err)
	return cfg
}

func runTestConfigFromCLI(t *testing.T, extraArgs ...string) error {
	t.Helper()

	_, err := newConfigFromProverFlags(t, append(proverKeyArgs, extraArgs...)...)
	return err
}

func TestNewConfigFromCliContextL1Signer(t *testing.T) {
	const endpoint = "https://signer.example.com"
	remote := []string{
		"--" + opsigner.EndpointFlagName, endpoint,
		"--" + opsigner.AddressFlagName, "0x00000000000000000000000000000000000000cc",
	}

	t.Run("remote signer", func(t *testing.T) {
		cfg, err := newConfigFromProverFlags(t, remote...)
		require.NoError(t, err)
		for _, txmgrCfg := range []*txmgr.CLIConfig{cfg.TxmgrConfigs, cfg.PrivateTxmgrConfigs} {
			require.Empty(t, txmgrCfg.PrivateKey)
			require.Equal(t, endpoint, txmgrCfg.SignerCLIConfig.Endpoint)
		}
	})

	t.Run("private key and remote signer", func(t *testing.T) {
		_, err := newConfigFromProverFlags(t, append(proverKeyArgs, remote...)...)
		require.ErrorContains(t, err, "cannot both be set")
	})

	t.Run("neither", func(t *testing.T) {
		_, err := newConfigFromProverFlags(t)
		require.ErrorContains(t, err, "must be set")
	})

	t.Run("malformed private key", func(t *testing.T) {
		_, err := newConfigFromProverFlags(t, "--"+flags.L1ProverPrivKey.Name, "0x")
		require.ErrorContains(t, err, "invalid L1 prover private key")
	})

	t.Run("endpoint without address", func(t *testing.T) {
		_, err := newConfigFromProverFlags(t, remote[:2]...)
		require.ErrorContains(t, err, "must both be set")
	})
}

// newConfigFromProverFlags runs NewConfigFromCliContext under the prover's full flag set.
func newConfigFromProverFlags(t *testing.T, signerArgs ...string) (*Config, error) {
	t.Helper()

	jwtSecret := t.TempDir() + "/jwt-secret.txt"
	require.NoError(t, os.WriteFile(
		jwtSecret,
		[]byte("0x1000000000000000000000000000000000000000000000000000000000000000"),
		0o600,
	))

	var cfg *Config
	app := cli.NewApp()
	app.Flags = flags.ProverFlags
	app.Action = func(c *cli.Context) (err error) {
		cfg, err = NewConfigFromCliContext(c)
		return err
	}
	err := app.Run(append([]string{
		"prover",
		"--" + flags.L1WSEndpoint.Name, "ws://localhost:8546",
		"--" + flags.L2WSEndpoint.Name, "ws://localhost:9546",
		"--" + flags.L2AuthEndpoint.Name, "http://localhost:8551",
		"--" + flags.JWTSecret.Name, jwtSecret,
		"--" + flags.InboxAddress.Name, "0x00000000000000000000000000000000000000aa",
		"--" + flags.TaikoAnchorAddress.Name, "0x00000000000000000000000000000000000000bb",
		"--" + flags.RaikoHostEndpoint.Name, "http://raiko.host",
	}, signerArgs...))
	return cfg, err
}
