#!/bin/bash

# Simple wrapper for ConfigureSgxVerifier.s.sol
#
# Configures the SGX verifier's trusted MRENCLAVE/MRSIGNER allowlist, registers
# SGX instances from raw Intel DCAP quotes, and toggles local-report enforcement.

set -e

usage() {
    cat << 'EOF'
Configure SGX Verifier

Usage:
  PRIVATE_KEY=0x... FORK_URL=https://... ./configure_sgx_verifier.sh [OPTIONS]

Required Environment Variables:
  PRIVATE_KEY           - Private key for signing transactions
  FORK_URL              - RPC URL (e.g., https://ethereum-hoodi-rpc.publicnode.com)
  SGX_VERIFIER_ADDRESS  - SgxVerifier contract address

Options:
  --mrenclave HASH              Trust MRENCLAVE (0x... format)
  --mrsigner HASH               Trust MRSIGNER (0x... format)
  --unset-mrenclave HASH        Untrust MRENCLAVE
  --unset-mrsigner HASH         Untrust MRSIGNER
  --quote HEX                   Register an SGX instance from a raw Intel DCAP quote
  --toggle-check                Toggle local MRENCLAVE/MRSIGNER allowlist enforcement

Examples:
  # Trust a new MRENCLAVE:
  PRIVATE_KEY=$KEY FORK_URL=$URL \
    SGX_VERIFIER_ADDRESS=0x... \
    ./configure_sgx_verifier.sh --mrenclave 0xdeadbeef...

  # Register an instance from a raw DCAP quote:
  PRIVATE_KEY=$KEY FORK_URL=$URL \
    SGX_VERIFIER_ADDRESS=0x... \
    ./configure_sgx_verifier.sh --quote 0x<rawQuoteHex>

EOF
}

# Parse arguments into the flags that ConfigureSgxVerifier.s.sol reads from the environment
export SET_MRENCLAVE=false
export SET_MRSIGNER=false
export REGISTER_INSTANCE=false
export TOGGLE_CHECK=false
export MRENCLAVE_ENABLE=true
export MRSIGNER_ENABLE=true

while [[ $# -gt 0 ]]; do
    case $1 in
        --help|-h)
            usage
            exit 0
            ;;
        --mrenclave)
            export MRENCLAVE="$2"
            SET_MRENCLAVE=true
            MRENCLAVE_ENABLE=true
            shift 2
            ;;
        --mrsigner)
            export MRSIGNER="$2"
            SET_MRSIGNER=true
            MRSIGNER_ENABLE=true
            shift 2
            ;;
        --unset-mrenclave)
            export MRENCLAVE="$2"
            SET_MRENCLAVE=true
            MRENCLAVE_ENABLE=false
            shift 2
            ;;
        --unset-mrsigner)
            export MRSIGNER="$2"
            SET_MRSIGNER=true
            MRSIGNER_ENABLE=false
            shift 2
            ;;
        --quote)
            export QUOTE_BYTES="$2"
            REGISTER_INSTANCE=true
            shift 2
            ;;
        --toggle-check)
            TOGGLE_CHECK=true
            shift
            ;;
        *)
            echo "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
done

# Validate required variables
[[ -z "$PRIVATE_KEY" ]] && { echo "Error: PRIVATE_KEY not set"; exit 1; }
[[ -z "$FORK_URL" ]] && { echo "Error: FORK_URL not set"; exit 1; }
[[ -z "$SGX_VERIFIER_ADDRESS" ]] && { echo "Error: SGX_VERIFIER_ADDRESS not set"; exit 1; }

echo "=== Configuration ==="
echo "RPC: $FORK_URL"
echo "SGX Verifier: $SGX_VERIFIER_ADDRESS"
[[ "$SET_MRENCLAVE" == "true" ]] && echo "MRENCLAVE: $MRENCLAVE (enable=$MRENCLAVE_ENABLE)"
[[ "$SET_MRSIGNER" == "true" ]] && echo "MRSIGNER: $MRSIGNER (enable=$MRSIGNER_ENABLE)"
[[ "$REGISTER_INSTANCE" == "true" ]] && echo "Register instance: yes (from raw DCAP quote)"
[[ "$TOGGLE_CHECK" == "true" ]] && echo "Toggle local report check: yes"
echo "===================="

# Run forge script
forge script script/layer1/verifiers/ConfigureSgxVerifier.s.sol:ConfigureSgxVerifier \
    --fork-url "$FORK_URL" \
    --broadcast \
    --legacy \
    -vvv

echo "✓ Configuration complete"
