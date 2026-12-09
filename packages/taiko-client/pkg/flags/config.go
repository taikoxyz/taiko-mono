package flags

import (
	"crypto/ecdsa"
	"fmt"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/cmd/flags"
)

// ReadL1PrivKey reads how one L1 key role signs: with the private key in privKeyFlag, or through the
// remote signer flags. Exactly one of the two must be set. The key is nil when the role signs remotely.
func ReadL1PrivKey(c *cli.Context, privKeyFlag string) (*ecdsa.PrivateKey, error) {
	remote := opsigner.ReadCLIConfig(c)
	if err := remote.Check(); err != nil {
		return nil, err
	}
	key := c.String(privKeyFlag)
	switch {
	case key != "" && remote.Enabled():
		return nil, fmt.Errorf("--%s and --%s cannot both be set", privKeyFlag, opsigner.EndpointFlagName)
	case remote.Enabled():
		if !common.IsHexAddress(remote.Address) {
			return nil, fmt.Errorf("invalid --%s: %s", opsigner.AddressFlagName, remote.Address)
		}
		return nil, nil
	case key == "":
		return nil, fmt.Errorf("either --%s or --%s must be set", privKeyFlag, opsigner.EndpointFlagName)
	case c.String(flags.SignerIDTokenAudienceFlagName) != "":
		return nil, fmt.Errorf("--%s needs --%s", flags.SignerIDTokenAudienceFlagName, opsigner.EndpointFlagName)
	}
	return crypto.ToECDSA(common.FromHex(key))
}

// InitTxmgrConfigsFromCli initializes the transaction manager configs from the command line flags.
func InitTxmgrConfigsFromCli(l1Endpoint string, privateKey *ecdsa.PrivateKey, c *cli.Context) *txmgr.CLIConfig {
	return &txmgr.CLIConfig{
		L1RPCURL:                  l1Endpoint,
		PrivateKey:                common.Bytes2Hex(crypto.FromECDSA(privateKey)),
		NumConfirmations:          c.Uint64(flags.NumConfirmations.Name),
		SafeAbortNonceTooLowCount: c.Uint64(flags.SafeAbortNonceTooLowCount.Name),
		FeeLimitMultiplier:        c.Uint64(flags.FeeLimitMultiplier.Name),
		FeeLimitThresholdGwei:     c.Float64(flags.FeeLimitThreshold.Name),
		MinBaseFeeGwei:            c.Float64(flags.MinBaseFee.Name),
		MinTipCapGwei:             c.Float64(flags.MinTipCap.Name),
		ResubmissionTimeout:       c.Duration(flags.ResubmissionTimeout.Name),
		NetworkTimeout:            c.Duration(flags.RPCTimeout.Name),
		ReceiptQueryInterval:      c.Duration(flags.ReceiptQueryInterval.Name),
		TxSendTimeout:             c.Duration(flags.TxSendTimeout.Name),
		TxNotInMempoolTimeout:     c.Duration(flags.TxNotInMempoolTimeout.Name),
		SignerCLIConfig:           opsigner.ReadCLIConfig(c),
	}
}
