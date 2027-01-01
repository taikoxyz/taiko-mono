package testutils

import (
	"os"
	"strings"

	"github.com/ethereum/go-ethereum/log"
	"github.com/joho/godotenv"
)

func LoadEnv() {
	currentPath, _ := os.Getwd()
	root, _, _ := strings.Cut(currentPath, "/taiko-client")
	if err := godotenv.Load(root + "/taiko-client/integration_test/.env"); err != nil {
		log.Debug("Failed to load test env", "current path", currentPath, "error", err)
	}
}
