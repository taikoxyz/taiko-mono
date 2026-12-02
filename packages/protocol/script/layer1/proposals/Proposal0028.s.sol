// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibRisc0Constants } from "src/layer1/verifiers/LibRisc0Constants.sol";
import { LibSGXConstants } from "src/layer1/verifiers/LibSGXConstants.sol";
import { LibSP1Constants } from "src/layer1/verifiers/LibSP1Constants.sol";
import { Risc0Verifier } from "src/layer1/verifiers/Risc0Verifier.sol";
import { SP1Verifier } from "src/layer1/verifiers/SP1Verifier.sol";
import { Controller } from "src/shared/governance/Controller.sol";

// To print the proposal action data: `P=0028 pnpm proposal`
/// @title Proposal0028
/// @notice Rotates Mainnet proof identities from Raiko2 v0.9.0 to v0.10.0 and retires
/// both old SGX instance registrations. No implementation upgrade or L2 action is included.
/// @custom:security-contact security@taiko.xyz
contract Proposal0028 is BuildProposal {
    /// @dev Encodes the complete identity rotation and retirement batch; all values are zero.
    /// @return actions_ The twenty L1 governance actions in execution order.
    function buildL1Actions() internal pure override returns (Controller.Action[] memory actions_) {
        _checkRisc0Constants();
        _checkSP1Constants();
        _checkSgxConstants();

        actions_ = new Controller.Action[](20);

        // 0-3: Rotate trusted RISC0 image IDs from v0.9.0 to v0.10.0.
        actions_[0] = Controller.Action({
            target: L1.RISC0_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                Risc0Verifier.setImageIdTrusted, (LibRisc0Constants.V0_9_0_PROPOSAL_IMAGE_ID, false)
            )
        });
        actions_[1] = Controller.Action({
            target: L1.RISC0_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                Risc0Verifier.setImageIdTrusted,
                (LibRisc0Constants.V0_9_0_AGGREGATION_IMAGE_ID, false)
            )
        });
        actions_[2] = Controller.Action({
            target: L1.RISC0_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                Risc0Verifier.setImageIdTrusted, (LibRisc0Constants.V0_10_0_PROPOSAL_IMAGE_ID, true)
            )
        });
        actions_[3] = Controller.Action({
            target: L1.RISC0_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                Risc0Verifier.setImageIdTrusted,
                (LibRisc0Constants.V0_10_0_AGGREGATION_IMAGE_ID, true)
            )
        });

        // 4-11: Rotate both SP1 key representations for each guest.
        actions_[4] = Controller.Action({
            target: L1.SP1_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                SP1Verifier.setProgramTrusted,
                (LibSP1Constants.V0_9_0_PROPOSAL_PROGRAM_VKEY_BN254, false)
            )
        });
        actions_[5] = Controller.Action({
            target: L1.SP1_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                SP1Verifier.setProgramTrusted,
                (LibSP1Constants.V0_9_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES, false)
            )
        });
        actions_[6] = Controller.Action({
            target: L1.SP1_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                SP1Verifier.setProgramTrusted,
                (LibSP1Constants.V0_9_0_AGGREGATION_PROGRAM_VKEY_BN254, false)
            )
        });
        actions_[7] = Controller.Action({
            target: L1.SP1_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                SP1Verifier.setProgramTrusted,
                (LibSP1Constants.V0_9_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES, false)
            )
        });
        actions_[8] = Controller.Action({
            target: L1.SP1_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                SP1Verifier.setProgramTrusted,
                (LibSP1Constants.V0_10_0_PROPOSAL_PROGRAM_VKEY_BN254, true)
            )
        });
        actions_[9] = Controller.Action({
            target: L1.SP1_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                SP1Verifier.setProgramTrusted,
                (LibSP1Constants.V0_10_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES, true)
            )
        });
        actions_[10] = Controller.Action({
            target: L1.SP1_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                SP1Verifier.setProgramTrusted,
                (LibSP1Constants.V0_10_0_AGGREGATION_PROGRAM_VKEY_BN254, true)
            )
        });
        actions_[11] = Controller.Action({
            target: L1.SP1_RETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(
                SP1Verifier.setProgramTrusted,
                (LibSP1Constants.V0_10_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES, true)
            )
        });

        // 12-17: Rotate the trusted SGX MRENCLAVE values on the reused attester proxies. MRSIGNER
        // and the deployed attribute policy remain unchanged.
        actions_[12] = Controller.Action({
            target: L1.SGXGETH_ATTESTER,
            value: 0,
            data: abi.encodeCall(
                IProposal0028Attestation.setMrEnclave,
                (LibSGXConstants.V0_9_0_SGXGETH_MR_ENCLAVE, false)
            )
        });
        actions_[13] = Controller.Action({
            target: L1.SGXRETH_ATTESTER,
            value: 0,
            data: abi.encodeCall(
                IProposal0028Attestation.setMrEnclave,
                (LibSGXConstants.V0_9_0_SGXRETH_NON_EDMM_MR_ENCLAVE, false)
            )
        });
        actions_[14] = Controller.Action({
            target: L1.SGXRETH_ATTESTER,
            value: 0,
            data: abi.encodeCall(
                IProposal0028Attestation.setMrEnclave,
                (LibSGXConstants.V0_9_0_SGXRETH_EDMM_MR_ENCLAVE, false)
            )
        });
        actions_[15] = Controller.Action({
            target: L1.SGXGETH_ATTESTER,
            value: 0,
            data: abi.encodeCall(
                IProposal0028Attestation.setMrEnclave,
                (LibSGXConstants.V0_10_0_SGXGETH_MR_ENCLAVE, true)
            )
        });
        actions_[16] = Controller.Action({
            target: L1.SGXRETH_ATTESTER,
            value: 0,
            data: abi.encodeCall(
                IProposal0028Attestation.setMrEnclave,
                (LibSGXConstants.V0_10_0_SGXRETH_NON_EDMM_MR_ENCLAVE, true)
            )
        });
        actions_[17] = Controller.Action({
            target: L1.SGXRETH_ATTESTER,
            value: 0,
            data: abi.encodeCall(
                IProposal0028Attestation.setMrEnclave,
                (LibSGXConstants.V0_10_0_SGXRETH_EDMM_MR_ENCLAVE, true)
            )
        });

        // 18-19: Retire both registered v0.9.0 instances. Measurement removal alone does
        // not retire instances on the deployed verifiers. Fresh v0.10.0 registration is separate.
        uint256[] memory instanceIds = new uint256[](1);
        instanceIds[0] = 3;
        actions_[18] = Controller.Action({
            target: L1.SGXGETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(IProposal0028SgxVerifier.deleteInstances, (instanceIds))
        });
        actions_[19] = Controller.Action({
            target: L1.SGXRETH_VERIFIER,
            value: 0,
            data: abi.encodeCall(IProposal0028SgxVerifier.deleteInstances, (instanceIds))
        });
    }

    /// @dev Require both nonzero RISC0 guest identities to change from the live release.
    function _checkRisc0Constants() private pure {
        require(
            LibRisc0Constants.V0_9_0_PROPOSAL_IMAGE_ID != bytes32(0)
                && LibRisc0Constants.V0_9_0_AGGREGATION_IMAGE_ID != bytes32(0)
                && LibRisc0Constants.V0_10_0_PROPOSAL_IMAGE_ID != bytes32(0)
                && LibRisc0Constants.V0_10_0_AGGREGATION_IMAGE_ID != bytes32(0),
            Risc0ImageIdNotSet()
        );
        require(
            LibRisc0Constants.V0_9_0_PROPOSAL_IMAGE_ID
                    != LibRisc0Constants.V0_10_0_PROPOSAL_IMAGE_ID
                && LibRisc0Constants.V0_9_0_AGGREGATION_IMAGE_ID
                    != LibRisc0Constants.V0_10_0_AGGREGATION_IMAGE_ID,
            Risc0ImageIdNotRotated()
        );
    }

    /// @dev Require both nonzero SP1 key representations for each guest to change.
    function _checkSP1Constants() private pure {
        require(
            LibSP1Constants.V0_9_0_PROPOSAL_PROGRAM_VKEY_BN254 != bytes32(0)
                && LibSP1Constants.V0_9_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES != bytes32(0)
                && LibSP1Constants.V0_9_0_AGGREGATION_PROGRAM_VKEY_BN254 != bytes32(0)
                && LibSP1Constants.V0_9_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES != bytes32(0)
                && LibSP1Constants.V0_10_0_PROPOSAL_PROGRAM_VKEY_BN254 != bytes32(0)
                && LibSP1Constants.V0_10_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES != bytes32(0)
                && LibSP1Constants.V0_10_0_AGGREGATION_PROGRAM_VKEY_BN254 != bytes32(0)
                && LibSP1Constants.V0_10_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES != bytes32(0),
            SP1ProgramVKeyNotSet()
        );
        require(
            LibSP1Constants.V0_9_0_PROPOSAL_PROGRAM_VKEY_BN254
                    != LibSP1Constants.V0_10_0_PROPOSAL_PROGRAM_VKEY_BN254
                && LibSP1Constants.V0_9_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES
                    != LibSP1Constants.V0_10_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES
                && LibSP1Constants.V0_9_0_AGGREGATION_PROGRAM_VKEY_BN254
                    != LibSP1Constants.V0_10_0_AGGREGATION_PROGRAM_VKEY_BN254
                && LibSP1Constants.V0_9_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES
                    != LibSP1Constants.V0_10_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES,
            SP1ProgramVKeyNotRotated()
        );
    }

    /// @dev Require each nonzero SGX measurement to change from the live release.
    function _checkSgxConstants() private pure {
        require(
            LibSGXConstants.V0_9_0_SGXGETH_MR_ENCLAVE != bytes32(0)
                && LibSGXConstants.V0_9_0_SGXRETH_NON_EDMM_MR_ENCLAVE != bytes32(0)
                && LibSGXConstants.V0_9_0_SGXRETH_EDMM_MR_ENCLAVE != bytes32(0)
                && LibSGXConstants.V0_10_0_SGXGETH_MR_ENCLAVE != bytes32(0)
                && LibSGXConstants.V0_10_0_SGXRETH_NON_EDMM_MR_ENCLAVE != bytes32(0)
                && LibSGXConstants.V0_10_0_SGXRETH_EDMM_MR_ENCLAVE != bytes32(0),
            SgxMrEnclaveNotSet()
        );
        require(
            LibSGXConstants.V0_9_0_SGXGETH_MR_ENCLAVE != LibSGXConstants.V0_10_0_SGXGETH_MR_ENCLAVE
                && LibSGXConstants.V0_9_0_SGXRETH_NON_EDMM_MR_ENCLAVE
                    != LibSGXConstants.V0_10_0_SGXRETH_NON_EDMM_MR_ENCLAVE
                && LibSGXConstants.V0_9_0_SGXRETH_EDMM_MR_ENCLAVE
                    != LibSGXConstants.V0_10_0_SGXRETH_EDMM_MR_ENCLAVE,
            SgxMrEnclaveNotRotated()
        );
    }

    error Risc0ImageIdNotSet();
    error Risc0ImageIdNotRotated();
    error SP1ProgramVKeyNotSet();
    error SP1ProgramVKeyNotRotated();
    error SgxMrEnclaveNotSet();
    error SgxMrEnclaveNotRotated();
}

interface IProposal0028Attestation {
    /// @notice Updates whether an SGX application MRENCLAVE is trusted for attestation.
    /// @param _mrEnclave The SGX application enclave measurement to update.
    /// @param _trusted True to trust the measurement, false to untrust it.
    function setMrEnclave(bytes32 _mrEnclave, bool _trusted) external;
}

interface IProposal0028SgxVerifier {
    /// @notice Deletes SGX verifier instances by instance ID.
    /// @param _ids The SGX instance IDs to delete.
    function deleteInstances(uint256[] calldata _ids) external;
}
