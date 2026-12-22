#!/usr/bin/env bash
# Runs inside the runtime image, as `just runtime-image-test` and the image workflow start it: the
# executables are native, and `etna-comet start` runs the official CometBFT on the app's genesis.
set -euo pipefail
platform=${ETNA_EXPECTED_PLATFORM:?}

# QEMU also runs a foreign executable, so compare the ELF machine field: 0x3e x86-64, 0xb7 AArch64.
case "$platform" in
  linux/amd64) machine=3e ;;
  linux/arm64) machine=b7 ;;
esac
for binary in /app/etna-comet /usr/bin/cometbft /app/taiko-client; do
  # The runtime-tools stage holds no client.
  [[ "$binary" != /app/taiko-client || -e "$binary" ]] || continue
  test "$(od -An -tx1 -j18 -N1 "$binary" | tr -d ' ')" = "$machine" || { echo "$binary is not a $platform executable"; exit 1; }
done

cd "$(mktemp -d)"
cometbft init --home home > /dev/null
/app/etna-comet keygen --priv-key key.json > /dev/null
mkdir -p app/comet
jq --slurpfile key key.json '
  .chain_id = "etna-image" | .consensus_params.validator.pub_key_types = ["secp256k1eth"] |
  .validators = [$key[0] | {address, pub_key, power: "1", name: ""}]' home/config/genesis.json > app/comet/genesis.json
start=(/app/etna-comet start --home home --app-store app)
export CMT_PROXY_APP=kvstore

if [[ "$platform" == linux/arm64 ]]; then
  # Upstream published no arm64 executable.
  "${start[@]}" 2> refused || true
  grep -q "names no CometBFT executable for linux/arm64" refused || { cat refused; exit 1; }
  exit 0
fi
"${start[@]}" > log 2>&1 &
node=$!
trap 'kill "$node" 2> /dev/null || true' EXIT
for _ in {1..100}; do
  if [[ "$(curl -s 127.0.0.1:26657/status | jq -r .result.node_info.network)" == etna-image ]]; then
    test "$(readlink "/proc/$node/exe")" = /usr/bin/cometbft
    kill "$node"
    wait "$node"
    exit 0
  fi
  sleep .1
done
cat log
exit 1
