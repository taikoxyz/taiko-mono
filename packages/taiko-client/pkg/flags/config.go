package flags

import (
	"crypto/ecdsa"
	"fmt"
	"net/url"

	opsigner "github.com/ethereum-optimism/optimism/op-service/signer"
	"github.com/ethereum-optimism/optimism/op-service/txmgr"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/urfave/cli/v2"

	"github.com/taikoxyz/taiko-mono/packages/taiko-client/cmd/flags"
)

// ReadSigner reads how one key role signs: with the private key in keyFlag, or through the remote
// signer of the --signer.* flags, which needs an https endpoint, mutual TLS and a nonzero address.
// Setting both is an error. It returns the private key (nil for a remote signer) and the address that
// signs, or a nil key and the zero address when neither is set.
func ReadSigner(c *cli.Context, keyFlag string) (*ecdsa.PrivateKey, common.Address, error) {
	key := c.String(keyFlag)
	remote := opsigner.ReadCLIConfig(c)
	if remote.Endpoint != "" || remote.Address != "" {
		if err := remote.Check(); err != nil {
			return nil, common.Address{}, err
		}
	}
	switch {
	case key != "" && remote.Enabled():
		return nil, common.Address{}, fmt.Errorf("--%s and --%s cannot both be set", keyFlag, opsigner.EndpointFlagName)
	case remote.Enabled():
		address := common.HexToAddress(remote.Address)
		if !common.IsHexAddress(remote.Address) || address == (common.Address{}) {
			return nil, common.Address{}, fmt.Errorf("invalid --%s: %q", opsigner.AddressFlagName, remote.Address)
		}
		endpoint, err := url.Parse(remote.Endpoint)
		if err != nil || endpoint.Scheme != "https" || !remote.TLSConfig.Enabled {
			return nil, common.Address{}, fmt.Errorf(
				"the remote signer needs an https --%s and --signer.tls.enabled", opsigner.EndpointFlagName,
			)
		}
		return nil, address, nil
	case key != "":
		privKey, err := crypto.ToECDSA(common.FromHex(key))
		if err != nil {
			return nil, common.Address{}, err
		}
		return privKey, crypto.PubkeyToAddress(privKey.PublicKey), nil
	}
	return nil, common.Address{}, nil
}

// ReadL1PrivKey is ReadSigner for an L1 key role, which must set one of the two. The key is nil when
// the role signs remotely.
func ReadL1PrivKey(c *cli.Context, privKeyFlag string) (*ecdsa.PrivateKey, error) {
	key, address, err := ReadSigner(c, privKeyFlag)
	if err == nil && address == (common.Address{}) {
		err = fmt.Errorf("either --%s or --%s must be set", privKeyFlag, opsigner.EndpointFlagName)
	}
	return key, err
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
