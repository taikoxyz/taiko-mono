#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${PROJECT_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

source "$SCRIPT_DIR/l1_env.sh"

PROTOCOL_DIR="${PROTOCOL_DIR:-$PROJECT_ROOT/../protocol}"

cd "${PROTOCOL_DIR}" &&
  FOUNDRY_PROFILE=layer1 PRIVATE_KEY=$PRIVATE_KEY forge script script/layer1/core/DeployProtocolOnL1.s.sol:DeployProtocolOnL1 \
    --fork-url "$L1_HTTP" \
    --broadcast \
    --ffi \
    --private-key "$PRIVATE_KEY" \
    --block-gas-limit 200000000

if [[ "${RUN_TESTS:-false}" == "true" ]]; then
  INBOX=$(jq -r '.shasta_inbox' deployments/deploy_l1.json)
  forge script test/layer1/core/inbox/mocks/EnableForcedInclusion.s.sol:EnableForcedInclusion \
    --sig "run(address)" "$INBOX" --fork-url "$L1_HTTP" --broadcast --private-key "$PRIVATE_KEY"
fi
