package flags

import (
	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/urfave/cli/v2"
)

// SignerIDTokenAudienceFlagName names the flag that makes requests to the remote signer carry a
// Google ID token.
const SignerIDTokenAudienceFlagName = "signer.idTokenAudience"

// signerFlags returns the remote signer flags of one L1 key role: op-service's endpoint, address,
// header and TLS flags, plus the Google ID token audience.
func signerFlags(envPrefix string, category string) []cli.Flag {
	return append(opsigner.CLIFlags(envPrefix, category), &cli.StringFlag{
		Name: SignerIDTokenAudienceFlagName,
		Usage: "When set, each request to the remote signer carries a Google ID token for this audience, " +
			"fetched from the GCE metadata server",
		Category: category,
		EnvVars:  []string{envPrefix + "_SIGNER_ID_TOKEN_AUDIENCE"},
	})
}
