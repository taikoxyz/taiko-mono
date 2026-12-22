#!/bin/bash
#
# Runs the selected ignored ABCI, lander, and CLI integration scenarios. Most
# scenarios boot their own devnet through the Docker CLI
# (`crates/test-harness`: anvil as L1, alethia-reth, CometBFT) and remove it
# afterwards, so this script only checks docker, prepares every image and native
# helper, whatever is selected, and runs the scenarios one at a time. Extra
# arguments are forwarded to `cargo nextest run`,
# e.g. `just test --no-capture` or `just test restart` (a test-name filter).
#
# Environment:
#   ANVIL_IMAGE, LANDER_ANVIL_IMAGE, ALETHIA_RETH_IMAGE override the images.
#                        Without ALETHIA_RETH_IMAGE the pinned EL source is built once into a
#                        local image, which is reused and never pulled.
#   PULL_POLICY=missing  reuse images already present on the daemon instead of
#                        pulling them on every run.
#   TAIKO_CLIENT_RS_TEST_LANE=native|devnet  run one of CI's two lanes within the selected
#                        tier. `native` runs governance_recovery and staking. `devnet` runs
#                        the remaining scenarios. Unset runs both.

set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Run from the package root so the nextest config and the workspace resolve
# regardless of the caller's working directory.
cd "$DIR/.."

# Internal selector used by the fixed `just test-full` recipe. Shift only
# this leading flag so all remaining arguments retain their nextest meaning. By default one slow
# scenario is left to the full run (main, manual dispatch, `just verify`). The L1 finality stall
# needs about 1,150 L2 blocks to age past the 1152 s anchor floor; unit tests cover its
# halt-and-resume rule.
filter='kind(test) & !test(=stale_l1_finality_pauses_and_resumes_l2)'
if [[ "${1:-}" == "--full" ]]; then
    shift
    filter='kind(test)'
fi
# Group the union so nextest applies the tier and the devnet exclusion to both binaries.
native_lane='(binary_id(taiko-client::governance_recovery) | binary_id(abci::staking))'
case "${TAIKO_CLIENT_RS_TEST_LANE:-}" in
    '') ;;
    native) filter="($filter) & $native_lane" ;;
    devnet) filter="($filter) & !$native_lane" ;;
    *)
        echo "ERROR: TAIKO_CLIENT_RS_TEST_LANE must be native or devnet, not '$TAIKO_CLIENT_RS_TEST_LANE'" >&2
        exit 2
        ;;
esac

run_args=(-p abci -p lander -p taiko-client -p test-harness --all-features --profile integration
          --run-ignored only -E "$filter")
for arg in "$@"; do
    case "$arg" in
        --) break ;;
        # These run no scenario, so they need no docker.
        --help|-h|--no-run) exec cargo nextest run "${run_args[@]}" "$@" ;;
    esac
done

if ! command -v docker > /dev/null 2>&1; then
    echo "ERROR: required command 'docker' not found in PATH"
    exit 1
fi
if ! docker info > /dev/null 2>&1; then
    echo "ERROR: the docker daemon is not reachable"
    exit 1
fi

# Every harness child inherits this label. Cleanup stays scoped to this invocation, including
# lander fixtures, even when cancellation bypasses the harness's normal Drop cleanup.
export TAIKO_CLIENT_RS_TEST_RUN=${TAIKO_CLIENT_RS_TEST_RUN:-local-$$-$RANDOM}
cleanup_devnets() {
    local status=$?
    trap - EXIT INT TERM
    local failed=0
    local containers networks
    containers=$(docker ps -aq --filter "label=taiko-client-rs.test-run=$TAIKO_CLIENT_RS_TEST_RUN") || failed=1
    networks=$(docker network ls -q --filter "label=taiko-client-rs.test-run=$TAIKO_CLIENT_RS_TEST_RUN") || failed=1
    if [[ -n "$containers" ]]; then
        # Docker IDs contain no shell whitespace; xargs handles Linux and macOS empty input.
        printf '%s\n' "$containers" | xargs docker rm -f -v || failed=1
    fi
    if [[ -n "$networks" ]]; then
        printf '%s\n' "$networks" | xargs docker network rm || failed=1
    fi
    if [[ "$status" == 0 && "$failed" != 0 ]]; then status=1; fi
    exit "$status"
}
terminate_tree() {
    local process=$1 child
    for child in $(pgrep -P "$process" || true); do
        terminate_tree "$child"
    done
    kill -TERM "$process" 2>/dev/null || true
}
stop_scenarios() {
    local status=$1
    trap - INT TERM
    if [[ -n "${scenario_pid:-}" ]]; then
        terminate_tree "$scenario_pid"
        wait "$scenario_pid" || true
    fi
    exit "$status"
}
run_child() {
    local status=0
    "$@" &
    scenario_pid=$!
    wait "$scenario_pid" || status=$?
    scenario_pid=''
    return "$status"
}
trap cleanup_devnets EXIT
trap 'stop_scenarios 130' INT
trap 'stop_scenarios 143' TERM

# Prepare the images before the scenarios so downloads stay outside their readiness deadlines.
prepare_image() {
    local image=$1
    if [[ "${PULL_POLICY:-always}" == "missing" ]] && docker image inspect "$image" > /dev/null 2>&1; then
        echo "Using local image $image"
    else
        echo "Pulling $image"
        run_child docker pull --quiet "$image"
    fi
}

export ANVIL_IMAGE=${ANVIL_IMAGE:-ghcr.io/foundry-rs/foundry:v1.5.1}
prepare_image "$ANVIL_IMAGE"
# Contract fixtures require canonical zero-storage proofs and modern EIP-7594 wrappers.
export LANDER_ANVIL_IMAGE=${LANDER_ANVIL_IMAGE:-ghcr.io/foundry-rs/foundry:v1.8.5}
prepare_image "$LANDER_ANVIL_IMAGE"
default_el_image=alethia-reth:etna-f022efafb2517716c692f7c052f17d7e30f7d215
export ALETHIA_RETH_IMAGE=${ALETHIA_RETH_IMAGE:-$default_el_image}
if [[ "$ALETHIA_RETH_IMAGE" != "$default_el_image" ]]; then
    prepare_image "$ALETHIA_RETH_IMAGE"
elif docker image inspect "$ALETHIA_RETH_IMAGE" > /dev/null 2>&1; then
    echo "Using local image $ALETHIA_RETH_IMAGE"
else
    run_child bash ./script/build_execution_runtime.sh "$ALETHIA_RETH_IMAGE"
fi

run_child bash ./script/build_comet.sh

echo "Running the ABCI, lander, and CLI docker scenarios"
run_child cargo nextest run "${run_args[@]}" "$@"
