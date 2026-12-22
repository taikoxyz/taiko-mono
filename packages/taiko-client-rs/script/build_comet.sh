#!/usr/bin/env bash
# Builds target/etna-comet/etna-comet and puts stock CometBFT beside it, for this host.
#
# On linux/amd64 with a Docker daemon of that architecture, CometBFT is the official executable that
# comet-manifest.json pins. Upstream published none for another platform, so elsewhere it is a build of
# the unmodified source, which that manifest refuses and only the tests run.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
output="$PWD/target/etna-comet"
manifest="$PWD/comet-manifest.json"
mkdir -p "$output"
export GOTOOLCHAIN=go1.27.2 CGO_ENABLED=0
cd tools/etna-comet
go build -mod=readonly -trimpath -buildvcs=false -o "$output/etna-comet" .

if [[ "$(uname -s) $(uname -m)" == "Linux x86_64" && "$(docker info --format '{{.Architecture}}' 2> /dev/null)" == x86_64 ]]; then
  read -r image digest < <(python3 -c '
import json, sys
pinned = json.load(open(sys.argv[1]))["platforms"]["linux/amd64"]
print(pinned["artifact"]["image"], pinned["sha256"])' "$manifest")
  container=''
  # Whatever step fails, leave neither a partial binary nor the container. The test-run label lets
  # the entrypoint's cleanup remove the container if this script is killed before its trap runs.
  trap 'rm -f "$output/cometbft.tmp"; if [[ -n "$container" ]]; then docker rm -f "$container" > /dev/null; fi' EXIT
  container=$(docker create --platform linux/amd64 \
    ${TAIKO_CLIENT_RS_TEST_RUN:+--label "taiko-client-rs.test-run=$TAIKO_CLIENT_RS_TEST_RUN"} "$image")
  docker cp "$container:/usr/bin/cometbft" "$output/cometbft.tmp"
  echo "$digest  $output/cometbft.tmp" | sha256sum -c -
  mv -f "$output/cometbft.tmp" "$output/cometbft"
else
  go mod download github.com/cometbft/cometbft
  cd "$(go list -m -f '{{.Dir}}' github.com/cometbft/cometbft)"
  go build -mod=readonly -tags=cometbft -trimpath -buildvcs=false -o "$output/cometbft" ./cmd/cometbft
fi
