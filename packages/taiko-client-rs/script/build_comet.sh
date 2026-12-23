#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../tools/etna-comet"
export GOTOOLCHAIN=go1.27.2 CGO_ENABLED=0
go build -mod=readonly -trimpath -buildvcs=false -o ../../target/etna-comet/etna-comet .
