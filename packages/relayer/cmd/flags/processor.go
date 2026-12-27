package flags

import (
	"time"

	"github.com/urfave/cli/v2"
)

var (
	ProcessorPrivateKey = &cli.StringFlag{
		Name:     "processorPrivateKey",
		Usage:    "Private key to process messages on the destination chain. Set this or the processorRemoteSigner flags",
		Category: processorCategory,
		EnvVars:  []string{"PROCESSOR_PRIVATE_KEY"},
	}
	ProcessorRemoteSignerEndpoint = &cli.StringFlag{
		Name: "processorRemoteSignerEndpoint",
		Usage: "https JSON-RPC endpoint of a remote signer, such as op-signer, that signs the processor's " +
			"transactions with eth_signTransaction, in place of processorPrivateKey",
		Category: processorCategory,
		EnvVars:  []string{"PROCESSOR_REMOTE_SIGNER_ENDPOINT"},
	}
	ProcessorRemoteSignerAddress = &cli.StringFlag{
		Name:     "processorRemoteSignerAddress",
		Usage:    "Address the remote signer signs the processor's transactions as",
		Category: processorCategory,
		EnvVars:  []string{"PROCESSOR_REMOTE_SIGNER_ADDRESS"},
	}
	ProcessorRemoteSignerTLSCA = &cli.StringFlag{
		Name: "processorRemoteSignerTlsCa",
		Usage: "PEM file of the CA that issued the remote signer's server certificate, the only CA " +
			"trusted for it. It is read once at startup",
		Category: processorCategory,
		EnvVars:  []string{"PROCESSOR_REMOTE_SIGNER_TLS_CA"},
	}
	ProcessorRemoteSignerTLSCert = &cli.StringFlag{
		Name: "processorRemoteSignerTlsCert",
		Usage: "PEM file of the client certificate presented to the remote signer, which identifies the " +
			"processor by its first DNS SAN. It is reloaded a few seconds after it changes",
		Category: processorCategory,
		EnvVars:  []string{"PROCESSOR_REMOTE_SIGNER_TLS_CERT"},
	}
	ProcessorRemoteSignerTLSKey = &cli.StringFlag{
		Name:     "processorRemoteSignerTlsKey",
		Usage:    "PEM file of the private key of processorRemoteSignerTlsCert",
		Category: processorCategory,
		EnvVars:  []string{"PROCESSOR_REMOTE_SIGNER_TLS_KEY"},
	}
	DestTaikoAddress = &cli.StringFlag{
		Name:     "destTaikoAddress",
		Usage:    "Taiko address for the destination chain",
		Required: true,
		Category: processorCategory,
		EnvVars:  []string{"DEST_TAIKO_ADDRESS"},
	}
	DestERC20VaultAddress = &cli.StringFlag{
		Name:     "destERC20VaultAddress",
		Usage:    "ERC20Vault address for the destination chain, only required if you want to process NFTs",
		Category: processorCategory,
		Required: true,
		EnvVars:  []string{"DEST_ERC20_VAULT_ADDRESS"},
	}
	DestERC1155VaultAddress = &cli.StringFlag{
		Name:     "destERC1155Address",
		Usage:    "ERC1155Vault address for the destination chain",
		Category: processorCategory,
		Required: true,
		EnvVars:  []string{"DEST_ERC1155_VAULT_ADDRESS"},
	}
	DestERC721VaultAddress = &cli.StringFlag{
		Name:     "destERC721Address",
		Usage:    "ERC721Vault address for the destination chain",
		Category: processorCategory,
		Required: true,
		EnvVars:  []string{"DEST_ERC721_VAULT_ADDRESS"},
	}
)

// optional
var (
	HeaderSyncInterval = &cli.Uint64Flag{
		Name:     "headerSyncInterval",
		Usage:    "Interval to poll to see if header is synced yet, in seconds",
		Value:    10,
		Category: processorCategory,
		EnvVars:  []string{"HEADER_SYNC_INTERVAL_IN_SECONDS"},
	}
	Confirmations = &cli.Uint64Flag{
		Name:     "confirmations",
		Usage:    "Confirmations to wait for on source chain before processing on destination chain",
		Value:    3,
		Category: processorCategory,
		EnvVars:  []string{"CONFIRMATIONS_BEFORE_PROCESSING"},
	}
	ConfirmationTimeout = &cli.Uint64Flag{
		Name:     "confirmationTimeout",
		Usage:    "Timeout when waiting for a processed message receipt in seconds",
		Value:    360,
		Category: processorCategory,
		EnvVars:  []string{"CONFIRMATIONS_TIMEOUT_IN_SECONDS"},
	}
	ProfitableOnly = &cli.BoolFlag{
		Name:     "profitableOnly",
		Usage:    "Whether to only process transactions that are estimated to be profitable",
		Value:    false,
		Category: processorCategory,
		EnvVars:  []string{"PROFITABLE_ONLY"},
	}
	QueuePrefetchCount = &cli.Uint64Flag{
		Name:     "queue.prefetch",
		Usage:    "How many messages to prefetch",
		Category: processorCategory,
		Value:    1,
		EnvVars:  []string{"QUEUE_PREFETCH_COUNT"},
	}
	EnableTaikoL2 = &cli.BoolFlag{
		Name:     "enableTaikoL2",
		Usage:    "Whether to instantiate a taikoL2 contract based off the config.DestTaikoAddress",
		Value:    false,
		Category: processorCategory,
		EnvVars:  []string{"ENABLE_TAIKO_L2"},
	}
	TargetTxHash = &cli.StringFlag{
		Name:     "targetTxHash",
		Usage:    "Target transaction hash, set to ignore processing from queue and only process this individual transaction",
		Category: processorCategory,
		Required: false,
		EnvVars:  []string{"TARGET_TX_HASH"},
	}
	UnprofitableMessageQueueExpiration = &cli.StringFlag{
		Name: "unprofitableMessageQueueExpiration",
		Usage: "Milliseconds a queue message waits when unprofitable before it is re-routed to be " +
			"checked again. AMQP expirations are milliseconds, whatever this flag once said",
		Category: processorCategory,
		Required: false,
		EnvVars:  []string{"UNPROFITABLE_MESSAGE_QUEUE_EXPIRATION"},
	}
	TransientErrorQueueExpiration = &cli.StringFlag{
		Name: "transientErrorQueueExpiration",
		Usage: "Milliseconds a message waits after a transient processing failure before it is " +
			"offered again. It waits off the main queue, so the replica keeps relaying other " +
			"messages meanwhile",
		Category: processorCategory,
		Required: false,
		Value:    "30000",
		EnvVars:  []string{"TRANSIENT_ERROR_QUEUE_EXPIRATION"},
	}
	MaxMessageRetries = &cli.Uint64Flag{
		Name:     "maxMessageRetries",
		Usage:    "How many times to retry a message due to unprofitability",
		Category: processorCategory,
		Value:    5,
		EnvVars:  []string{"MAX_MESSAGE_RETRIES"},
	}
	SrcERC20VaultAddress = &cli.StringFlag{
		Name:     "srcERC20VaultAddress",
		Usage:    "ERC20Vault address for the source chain, required with destQuotaManagerAddress",
		Category: processorCategory,
		Required: false,
		EnvVars:  []string{"SRC_ERC20_VAULT_ADDRESS"},
	}
	DestQuotaManagerAddress = &cli.StringFlag{
		Name:     "destQuotaManagerAddress",
		Usage:    "QuotaManager address for the destination chain",
		Category: processorCategory,
		Required: false,
		EnvVars:  []string{"DEST_QUOTA_MANAGER_ADDRESS"},
	}
	MinFeeToProcess = &cli.Uint64Flag{
		Name:     "minFeeToProcess",
		Usage:    "Minimum fee to process",
		Category: processorCategory,
		Value:    0,
		EnvVars:  []string{"MIN_FEE_TO_PROCESS"},
	}
	DestPrivateRPCUrls = &cli.StringSliceFlag{
		Name: "destPrivateRpcUrls",
		Usage: "RPC endpoints for the destination chain that hand transactions to block builders " +
			"without broadcasting them to the public mempool, in priority order. Each transaction " +
			"is offered to every endpoint still in rotation, in order, before destRpcUrl is used; " +
			"an endpoint that refuses repeatedly drops out of rotation for privateRpcRetryInterval",
		Category: processorCategory,
		Required: false,
		EnvVars:  []string{"DEST_PRIVATE_RPC_URLS"},
	}
	PrivateRPCRetryInterval = &cli.DurationFlag{
		Name:     "privateRpcRetryInterval",
		Usage:    "How long a private RPC endpoint is taken out of rotation after a send through it fails",
		Category: processorCategory,
		Required: false,
		Value:    5 * time.Minute,
		EnvVars:  []string{"PRIVATE_RPC_RETRY_INTERVAL"},
	}
)

var ProcessorFlags = MergeFlags(CommonFlags, QueueFlags, TxmgrFlags, []cli.Flag{
	DestERC721VaultAddress,
	DestERC1155VaultAddress,
	DestERC20VaultAddress,
	DestTaikoAddress,
	ProcessorPrivateKey,
	ProcessorRemoteSignerEndpoint,
	ProcessorRemoteSignerAddress,
	ProcessorRemoteSignerTLSCA,
	ProcessorRemoteSignerTLSCert,
	ProcessorRemoteSignerTLSKey,
	// optional
	HeaderSyncInterval,
	Confirmations,
	ConfirmationTimeout,
	ProfitableOnly,
	QueuePrefetchCount,
	EnableTaikoL2,
	DestBridgeAddress,
	TargetTxHash,
	UnprofitableMessageQueueExpiration,
	TransientErrorQueueExpiration,
	MaxMessageRetries,
	MinFeeToProcess,
	SrcERC20VaultAddress,
	DestQuotaManagerAddress,
	DestPrivateRPCUrls,
	PrivateRPCRetryInterval,
})
