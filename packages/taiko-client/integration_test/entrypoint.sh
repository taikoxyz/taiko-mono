#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${PROJECT_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

source "$PROJECT_ROOT/scripts/common.sh"

check_command "cast"
check_command "forge"
check_command "jq"

# Start Anvil two hours in the past: the tests move L1 to the time at which the preconf operator becomes active
# (ensureActivePreconfOperator), and that time must stay behind the wall clock.
if [ -z "${ANVIL_L1_START_TIMESTAMP:-}" ]; then
  NOW=$(date -u +%s)
  export ANVIL_L1_START_TIMESTAMP=$((NOW - 7200))
fi

# Start the devnet, and remove it on exit
trap 'docker_compose down -v l1_node "$L2_NODE"' EXIT
compose_up l1_node "$L2_NODE"

"$SCRIPT_DIR/deploy_l1_contract.sh"

source "$SCRIPT_DIR/test_env.sh"

echo "ANVIL_L1_START_TIMESTAMP=$ANVIL_L1_START_TIMESTAMP"

PACKAGE=${PACKAGE:-...}

go test -v -p=1 ./"$PACKAGE" -coverprofile=coverage.out -covermode=atomic -timeout=700s
