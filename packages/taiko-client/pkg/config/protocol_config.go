package config

import (
	"time"

	"github.com/ethereum/go-ethereum/log"

	shastaBindings "github.com/taikoxyz/taiko-mono/packages/taiko-client/bindings/shasta"
)

func ReportProtocolConfigs(configs *shastaBindings.IInboxConfig) {
	log.Info(
		"Protocol configs",
		"LivenessBond", configs.LivenessBond,
		"MaxProposals", configs.RingBufferSize.Uint64()-1,
		"ProvingWindow", time.Duration(configs.ProvingWindow.Uint64())*time.Second,
	)
}
