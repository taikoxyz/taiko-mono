// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/src/Test.sol";
import { DeployEtnaDevnetVerifier } from "script/layer1/etna/DeployEtnaDevnetVerifier.s.sol";
import { DevnetAnyVerifier } from "src/layer1/devnet/DevnetAnyVerifier.sol";
import { LibPublicInput } from "src/layer1/verifiers/LibPublicInput.sol";
import { SecureSgxVerifier } from "src/layer1/verifiers/SecureSgxVerifier.sol";
import { SgxVerifier } from "src/layer1/verifiers/SgxVerifier.sol";
import { ComposeVerifier } from "src/layer1/verifiers/compose/ComposeVerifier.sol";

contract DevnetDcapCodeFixture { }

contract DeployEtnaDevnetVerifierHarness is DeployEtnaDevnetVerifier {
    function deploy(
        DeploymentConfig calldata _config,
        uint256 _privateKey
    )
        external
        returns (VerifierAddresses memory verifiers_)
    {
        verifiers_ = _deploy(_config, _privateKey);
    }
}

contract DeployEtnaDevnetVerifierTest is Test {
    uint256 private constant L1_CHAIN_ID = 31_337;
    uint64 private constant L2_CHAIN_ID = 31_338;
    uint256 private constant VALIDITY_DELAY = 1 hours;
    uint256 private constant DEPLOYER_KEY = 1;
    bytes32 private constant COMMITMENT = keccak256("devnet landing statement");

    DeployEtnaDevnetVerifierHarness private _script;
    DeployEtnaDevnetVerifier.DeploymentConfig private _config;

    function setUp() external {
        vm.chainId(L1_CHAIN_ID);
        _script = new DeployEtnaDevnetVerifierHarness();
        _config = DeployEtnaDevnetVerifier.DeploymentConfig({
            l1ChainId: L1_CHAIN_ID,
            l2ChainId: L2_CHAIN_ID,
            owner: makeAddr("verifier_owner"),
            dcapAttestation: address(new DevnetDcapCodeFixture()),
            sgxRegistrar: makeAddr("trusted_registrar"),
            instanceValidityDelay: VALIDITY_DELAY
        });
    }

    function test_deploy_DeploysDedicatedSgxOnlyVerifier() external {
        DeployEtnaDevnetVerifier.VerifierAddresses memory addresses =
            _script.deploy(_config, DEPLOYER_KEY);
        SecureSgxVerifier sgx = SecureSgxVerifier(addresses.sgxReth);
        DevnetAnyVerifier verifier = DevnetAnyVerifier(addresses.proofVerifier);
        assertEq(sgx.owner(), _config.owner);
        assertEq(sgx.taikoChainId(), L2_CHAIN_ID);
        assertEq(sgx.automataDcapAttestation(), _config.dcapAttestation);
        assertEq(sgx.registrar(), _config.sgxRegistrar);
        assertEq(sgx.instanceValidityDelay(), VALIDITY_DELAY);
        assertTrue(sgx.checkLocalEnclaveReport());
        assertEq(sgx.nextInstanceId(), 0);
        assertEq(verifier.sgxGethVerifier(), address(0));
        assertEq(verifier.tdxGethVerifier(), address(0));
        assertEq(verifier.opVerifier(), address(0));
        assertEq(verifier.sgxRethVerifier(), address(sgx));
        assertEq(verifier.risc0RethVerifier(), address(0));
        assertEq(verifier.sp1RethVerifier(), address(0));
    }

    function test_deploy_SgxProofBindsCommitmentAndSubVerifierDomain() external {
        DeployEtnaDevnetVerifier.VerifierAddresses memory addresses =
            _script.deploy(_config, DEPLOYER_KEY);
        SecureSgxVerifier sgx = SecureSgxVerifier(addresses.sgxReth);
        DevnetAnyVerifier verifier = DevnetAnyVerifier(addresses.proofVerifier);
        (address instance, uint256 key) = makeAddrAndKey("sgx_instance_fixture");

        address[] memory instances = new address[](1);
        instances[0] = instance;
        vm.prank(_config.owner);
        uint32 id = uint32(sgx.addInstances(instances)[0]);

        bytes memory proof = _signProof(key, id, instance, address(sgx));
        verifier.verifyProof(0, COMMITMENT, proof);

        vm.expectRevert(SgxVerifier.SGX_INVALID_PROOF.selector);
        verifier.verifyProof(0, keccak256("changed landing statement"), proof);

        bytes memory wrongDomain = _signProof(key, id, instance, address(verifier));
        vm.expectRevert(SgxVerifier.SGX_INVALID_PROOF.selector);
        verifier.verifyProof(0, COMMITMENT, wrongDomain);
    }

    function test_deploy_AcceptsExactInstanceExpiryAndPreservesGetter() external {
        _config.instanceValidityDelay = _expiry();
        DeployEtnaDevnetVerifier.VerifierAddresses memory addresses =
            _script.deploy(_config, DEPLOYER_KEY);
        SecureSgxVerifier sgx = SecureSgxVerifier(addresses.sgxReth);
        assertEq(sgx.instanceValidityDelay(), sgx.INSTANCE_EXPIRY());
        assertEq(sgx.INSTANCE_EXPIRY(), 90 days);
        (bool ok, bytes memory result) =
            address(sgx).staticcall(abi.encodeWithSignature("INSTANCE_EXPIRY()"));
        assertTrue(ok, "original public constant getter remains callable");
        assertEq(abi.decode(result, (uint64)), _config.instanceValidityDelay);
    }

    /// @dev Every environment input is a fixed synthetic fixture, never a caller's wallet.
    function test_run_ReadsDocumentedEnvironmentAndWiresDedicatedVerifier() external {
        vm.setEnv("PRIVATE_KEY", vm.toString(DEPLOYER_KEY));
        vm.setEnv("L1_CHAIN_ID", vm.toString(_config.l1ChainId));
        vm.setEnv("L2_CHAIN_ID", vm.toString(_config.l2ChainId));
        vm.setEnv("CONTRACT_OWNER", vm.toString(_config.owner));
        vm.setEnv("DCAP_ATTESTATION", vm.toString(_config.dcapAttestation));
        vm.setEnv("SGX_REGISTRAR", vm.toString(_config.sgxRegistrar));
        vm.setEnv("SGX_INSTANCE_VALIDITY_DELAY", vm.toString(VALIDITY_DELAY));
        DeployEtnaDevnetVerifier.VerifierAddresses memory addresses = _script.run();
        SecureSgxVerifier sgx = SecureSgxVerifier(addresses.sgxReth);
        DevnetAnyVerifier verifier = DevnetAnyVerifier(addresses.proofVerifier);
        assertEq(sgx.owner(), _config.owner);
        assertEq(sgx.taikoChainId(), _config.l2ChainId);
        assertEq(sgx.automataDcapAttestation(), _config.dcapAttestation);
        assertEq(sgx.registrar(), _config.sgxRegistrar);
        assertEq(sgx.instanceValidityDelay(), VALIDITY_DELAY);
        assertEq(sgx.nextInstanceId(), 0);
        assertEq(verifier.sgxRethVerifier(), address(sgx));
        assertEq(verifier.sgxGethVerifier(), address(0));
        assertEq(verifier.tdxGethVerifier(), address(0));
        assertEq(verifier.opVerifier(), address(0));
        assertEq(verifier.risc0RethVerifier(), address(0));
        assertEq(verifier.sp1RethVerifier(), address(0));
    }

    /// @dev Reads the verifier's authoritative validity bound.
    /// @return The existing public constant getter value.
    function _expiry() private returns (uint64) {
        SecureSgxVerifier verifier = new SecureSgxVerifier(
            L2_CHAIN_ID,
            _config.owner,
            _config.dcapAttestation,
            _config.sgxRegistrar,
            uint64(VALIDITY_DELAY)
        );
        return verifier.INSTANCE_EXPIRY();
    }

    function test_deploy_RevertWhen_PrivateKeyZero() external {
        vm.expectRevert(DeployEtnaDevnetVerifier.InvalidPrivateKey.selector);
        _script.deploy(_config, 0);
    }

    function test_deploy_RevertWhen_L1ChainMismatch() external {
        _config.l1ChainId = L1_CHAIN_ID + 1;
        vm.expectRevert(DeployEtnaDevnetVerifier.L1ChainIdMismatch.selector);
        _script.deploy(_config, DEPLOYER_KEY);
    }

    function test_deploy_RevertWhen_L2ChainInvalid() external {
        uint256[3] memory invalid = [uint256(0), uint256(1), L1_CHAIN_ID];
        for (uint256 i; i < invalid.length; ++i) {
            _config.l2ChainId = invalid[i];
            vm.expectRevert(DeployEtnaDevnetVerifier.InvalidL2ChainId.selector);
            _script.deploy(_config, DEPLOYER_KEY);
        }
    }

    function test_deploy_RevertWhen_L2ChainIdOverflows() external {
        _config.l2ChainId = uint256(type(uint64).max) + 1;
        vm.expectRevert(bytes("SafeCast: value doesn't fit in 64 bits"));
        _script.deploy(_config, DEPLOYER_KEY);
    }

    function test_deploy_RevertWhen_OwnerZero() external {
        _config.owner = address(0);
        vm.expectRevert(DeployEtnaDevnetVerifier.InvalidOwner.selector);
        _script.deploy(_config, DEPLOYER_KEY);
    }

    function test_deploy_RevertWhen_RegistrarZero() external {
        _config.sgxRegistrar = address(0);
        vm.expectRevert(DeployEtnaDevnetVerifier.InvalidSgxRegistrar.selector);
        _script.deploy(_config, DEPLOYER_KEY);
    }

    function test_deploy_RevertWhen_DcapHasNoCode() external {
        address noCode = makeAddr("no_code");
        _config.dcapAttestation = noCode;
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployEtnaDevnetVerifier.DcapAttestationHasNoCode.selector, noCode
            )
        );
        _script.deploy(_config, DEPLOYER_KEY);
    }

    function test_deploy_RevertWhen_InstanceValidityDelayOutsideBounds() external {
        uint256[3] memory invalid =
            [uint256(0), uint256(_expiry()) + 1, uint256(type(uint64).max) + 1];
        for (uint256 i; i < invalid.length; ++i) {
            _config.instanceValidityDelay = invalid[i];
            vm.expectRevert(DeployEtnaDevnetVerifier.InvalidInstanceValidityDelay.selector);
            _script.deploy(_config, DEPLOYER_KEY);
        }
    }

    function _signProof(
        uint256 _key,
        uint32 _id,
        address _instance,
        address _domain
    )
        private
        pure
        returns (bytes memory proof_)
    {
        bytes32 digest =
            LibPublicInput.hashPublicInputs(COMMITMENT, _domain, _instance, L2_CHAIN_ID);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(_key, digest);
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](1);
        proofs[0] = ComposeVerifier.SubProof({
            verifierId: ComposeVerifier.VerifierType.SGX_RETH,
            proof: abi.encodePacked(_id, _instance, r, s, v)
        });
        proof_ = abi.encode(proofs);
    }
}
