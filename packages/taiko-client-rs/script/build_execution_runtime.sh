#!/usr/bin/env bash
# Build the production Dockerfile's execution-runtime stage, the pinned alethia-reth, for the Docker
# daemon's architecture. Usage: build_execution_runtime.sh <image tag>
#
# A set CARGO_BUILD_JOBS is passed on; the Dockerfile's release builds default to 2 jobs.
set -euo pipefail
image=${1:?usage: build_execution_runtime.sh <image tag>}
case "$(docker info --format '{{.Architecture}}')" in
  x86_64|amd64) platform=linux/amd64 ;;
  aarch64|arm64) platform=linux/arm64 ;;
  *)
    echo "unsupported Docker daemon architecture" >&2
    exit 1
    ;;
esac
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
context=$(mktemp -d)
trap 'rm -rf "$context"' EXIT
# Only this package is copied by its Dockerfile. Exclude caches, .build and unrelated packages.
# Read current worktree bytes so the image includes uncommitted Dockerfile changes.
git ls-files -z packages/taiko-client-rs | tar --null -T - -cf - | tar -xf - -C "$context"
docker build --platform "$platform" -f "$context/packages/taiko-client-rs/Dockerfile" \
  --target execution-runtime ${CARGO_BUILD_JOBS:+--build-arg "CARGO_BUILD_JOBS=$CARGO_BUILD_JOBS"} \
  -t "$image" "$context"
