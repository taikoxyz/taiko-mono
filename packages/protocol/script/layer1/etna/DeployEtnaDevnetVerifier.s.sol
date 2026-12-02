// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { Script, console2 } from "forge-std/src/Script.sol";
import { SecureSgxVerifier } from "src/layer1/verifiers/SecureSgxVerifier.sol";
import { DevnetAnyVerifier } from "src/layer1/verifiers/compose/DevnetAnyVerifier.sol";

/// @title DeployEtnaDevnetVerifier
/// @notice Deploys a dedicated Etna devnet composition configured with only SecureSgxVerifier.
/// @dev Requires PRIVATE_KEY, CONTRACT_OWNER, L1_CHAIN_ID, L2_CHAIN_ID, DCAP_ATTESTATION,
/// SGX_REGISTRAR and SGX_INSTANCE_VALIDITY_DELAY in seconds. The trusted registrar vouches for
/// quote freshness. The script leaves the enclave trust policy and instance registry at their
/// constructor defaults. Inbox configuration is a separate operation.
/// @custom:security-contact security@taiko.xyz
contract DeployEtnaDevnetVerifier is Script {
    // Matches the SecureSgxVerifier constructor bound, checked before broadcast.
    uint64 private constant MAX_INSTANCE_VALIDITY_DELAY = 90 days;

    /// @notice Settings for the dedicated SGX sub-verifier.
    struct DeploymentConfig {
        uint256 l1ChainId;
        uint256 l2ChainId;
        address owner;
        address dcapAttestation;
        address sgxRegistrar;
        uint256 instanceValidityDelay;
    }

    /// @notice Addresses of the dedicated SGX sub-verifier and its devnet composition.
    struct VerifierAddresses {
        address sgxReth;
        address proofVerifier;
    }

    // ---------------------------------------------------------------
    // External & Public Functions
    // ---------------------------------------------------------------

    /// @notice Deploys an SGX sub-verifier and a devnet composition with only SGX_RETH enabled.
    /// @return verifiers_ The new SGX sub-verifier and composed verifier addresses.
    function run() external returns (VerifierAddresses memory verifiers_) {
        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        DeploymentConfig memory config = DeploymentConfig({
            l1ChainId: vm.envUint("L1_CHAIN_ID"),
            l2ChainId: vm.envUint("L2_CHAIN_ID"),
            owner: vm.envAddress("CONTRACT_OWNER"),
            dcapAttestation: vm.envAddress("DCAP_ATTESTATION"),
            sgxRegistrar: vm.envAddress("SGX_REGISTRAR"),
            instanceValidityDelay: vm.envUint("SGX_INSTANCE_VALIDITY_DELAY")
        });
        verifiers_ = _deploy(config, privateKey);
    }

    // ---------------------------------------------------------------
    // Internal Functions
    // ---------------------------------------------------------------

    /// @dev Validates the deployment configuration before broadcasting the two deployments.
    /// @param _config The connected-chain settings and SGX sub-verifier settings.
    /// @param _privateKey The deployer's signing key.
    /// @return verifiers_ The new SGX sub-verifier and composed verifier addresses.
    function _deploy(
        DeploymentConfig memory _config,
        uint256 _privateKey
    )
        internal
        returns (VerifierAddresses memory verifiers_)
    {
        require(_privateKey != 0, InvalidPrivateKey());
        require(_config.l1ChainId == block.chainid, L1ChainIdMismatch());
        uint64 l2ChainId = SafeCast.toUint64(_config.l2ChainId);
        require(l2ChainId > 1 && l2ChainId != block.chainid, InvalidL2ChainId());
        require(_config.owner != address(0), InvalidOwner());
        require(
            _config.dcapAttestation.code.length != 0,
            DcapAttestationHasNoCode(_config.dcapAttestation)
        );
        require(_config.sgxRegistrar != address(0), InvalidSgxRegistrar());
        require(
            _config.instanceValidityDelay > 0
                && _config.instanceValidityDelay <= MAX_INSTANCE_VALIDITY_DELAY,
            InvalidInstanceValidityDelay()
        );

        vm.startBroadcast(_privateKey);
        verifiers_.sgxReth = address(
            new SecureSgxVerifier(
                l2ChainId,
                _config.owner,
                _config.dcapAttestation,
                _config.sgxRegistrar,
                uint64(_config.instanceValidityDelay)
            )
        );
        verifiers_.proofVerifier = address(
            new DevnetAnyVerifier(
                address(0), address(0), address(0), verifiers_.sgxReth, address(0), address(0)
            )
        );
        vm.stopBroadcast();

        console2.log("CONTRACT_OWNER:", _config.owner);
        console2.log("L1_CHAIN_ID:", _config.l1ChainId);
        console2.log("L2_CHAIN_ID:", l2ChainId);
        console2.log("DCAP_ATTESTATION:", _config.dcapAttestation);
        console2.log("SGX_REGISTRAR:", _config.sgxRegistrar);
        console2.log("SGX_INSTANCE_VALIDITY_DELAY:", _config.instanceValidityDelay);
        console2.log("SGX_VERIFIER_ADDRESS:", verifiers_.sgxReth);
        console2.log("ETNA_PROOF_VERIFIER:", verifiers_.proofVerifier);
    }

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error InvalidPrivateKey();
    error L1ChainIdMismatch();
    error InvalidL2ChainId();
    error InvalidOwner();
    error InvalidSgxRegistrar();
    error InvalidInstanceValidityDelay();
    error DcapAttestationHasNoCode(address dependency);
}
