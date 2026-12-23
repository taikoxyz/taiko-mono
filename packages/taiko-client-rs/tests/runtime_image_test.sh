#!/usr/bin/env bash
set -euo pipefail
platform=${ETNA_EXPECTED_PLATFORM:?}

# QEMU also runs a foreign executable, so compare the ELF machine field: 0x3e x86-64, 0xb7 AArch64.
case "$platform" in
  linux/amd64) machine=3e ;;
  linux/arm64) machine=b7 ;;
esac
for binary in /app/etna-comet /app/taiko-client; do
  # The runtime-tools stage holds no client.
  [[ "$binary" != /app/taiko-client || -e "$binary" ]] || continue
  test "$(od -An -tx1 -j18 -N1 "$binary" | tr -d ' ')" = "$machine" || { echo "$binary is not a $platform executable"; exit 1; }
done

cd "$(mktemp -d)"
/app/etna-comet init --home home > /dev/null
/app/etna-comet keygen --priv-key key.json > /dev/null
