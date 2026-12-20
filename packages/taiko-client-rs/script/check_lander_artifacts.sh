#!/usr/bin/env bash
# Check that script/gen_lander_artifacts.sh and script/gen_bindings.sh reproduce the committed
# lander fixtures and bindings from this checkout's `packages/protocol` byte for byte.
# Needs pnpm, python3 and the Foundry build whose `Commit SHA:` manifest.json records; release
# channels print different version lines for one commit, so only the commit is compared.
# `pnpm install` needs the network unless PNPM_OFFLINE=1 with a warm pnpm store.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLIENT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(git -C "$CLIENT_DIR" rev-parse --show-toplevel)"
MANIFEST="$CLIENT_DIR/crates/lander/tests/fixtures/contracts/manifest.json"
GENERATED=(
    packages/taiko-client-rs/crates/lander/tests/fixtures/contracts
    packages/taiko-client-rs/crates/bindings
)

expected_forge="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["foundryVersion"][0])' "$MANIFEST")"
actual_forge="$(forge --version | grep '^Commit SHA:' || true)"
if [[ "$actual_forge" != "$expected_forge" ]]; then
    echo "the fixtures were generated with '$expected_forge'; found '$actual_forge'" >&2
    exit 1
fi
if [[ -n "$(git -C "$REPO_ROOT" status --porcelain -- "${GENERATED[@]}")" ]]; then
    echo "commit or discard local changes to the generated files first:" >&2
    git -C "$REPO_ROOT" status --short -- "${GENERATED[@]}" >&2
    exit 1
fi

"$SCRIPT_DIR/gen_lander_artifacts.sh"
"$SCRIPT_DIR/gen_bindings.sh"

if [[ -n "$(git -C "$REPO_ROOT" status --porcelain -- "${GENERATED[@]}")" ]]; then
    echo "the generators do not reproduce the committed files:" >&2
    git -C "$REPO_ROOT" status --short -- "${GENERATED[@]}" >&2
    git -C "$REPO_ROOT" --no-pager diff --stat -- "${GENERATED[@]}" >&2
    exit 1
fi
echo "lander artifacts and bindings reproduce from packages/protocol"
