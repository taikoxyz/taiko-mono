// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/src/Test.sol";
import { MainnetVerifier } from "src/layer1/mainnet/MainnetVerifier.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { AnyVerifier } from "src/layer1/verifiers/compose/AnyVerifier.sol";
import { ComposeVerifier } from "src/layer1/verifiers/compose/ComposeVerifier.sol";
import { SgxAndZkVerifier } from "src/layer1/verifiers/compose/SgxAndZkVerifier.sol";
import { ZkRequiredVerifier } from "src/layer1/verifiers/compose/ZkRequiredVerifier.sol";

contract StubVerifier is IProofVerifier {
    function verifyProof(uint256, bytes32, bytes calldata) external view { }
}

contract ComposeVerifierTest is Test {
    ComposeVerifier.VerifierType private constant SGX_GETH = ComposeVerifier.VerifierType.SGX_GETH;
    ComposeVerifier.VerifierType private constant SGX_RETH = ComposeVerifier.VerifierType.SGX_RETH;
    ComposeVerifier.VerifierType private constant RISC0_RETH =
    ComposeVerifier.VerifierType.RISC0_RETH;
    ComposeVerifier.VerifierType private constant SP1_RETH = ComposeVerifier.VerifierType.SP1_RETH;

    StubVerifier internal sgxGeth;
    StubVerifier internal sgx;
    StubVerifier internal risc0;
    StubVerifier internal sp1;

    AnyVerifier internal anyVerifier;
    ZkRequiredVerifier internal zkRequiredVerifier;
    SgxAndZkVerifier internal sgxAndZkVerifier;
    MainnetVerifier internal mainnetVerifier;

    bytes32 private constant TRANSITIONS_HASH = bytes32(uint256(0x1234));

    function setUp() external {
        sgxGeth = new StubVerifier();
        sgx = new StubVerifier();
        risc0 = new StubVerifier();
        sp1 = new StubVerifier();

        anyVerifier = new AnyVerifier(address(sgx), address(risc0), address(sp1));
        zkRequiredVerifier =
            new ZkRequiredVerifier(address(sgxGeth), address(sgx), address(risc0), address(sp1));
        sgxAndZkVerifier =
            new SgxAndZkVerifier(address(sgxGeth), address(sgx), address(risc0), address(sp1));
        mainnetVerifier =
            new MainnetVerifier(address(sgxGeth), address(sgx), address(risc0), address(sp1));
    }

    // ---------------------------------------------------------------
    // AnyVerifier
    // ---------------------------------------------------------------

    function test_anyVerifier_AllowsSingleSgxProof() external {
        bytes memory data = _proof(SGX_RETH, "sgx");

        _expectSubProof(sgx, "sgx");

        anyVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_anyVerifier_RevertWhen_InvalidVerifierId() external {
        bytes memory data = _proof(ComposeVerifier.VerifierType.NONE, "bad");

        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER.selector);
        anyVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_anyVerifier_RevertWhen_TooManyVerifiers() external {
        bytes memory data = _proof(SGX_RETH, "sgx", RISC0_RETH, "r0");

        _expectSubProof(sgx, "sgx");
        _expectSubProof(risc0, "r0");

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        anyVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_anyVerifier_RevertWhen_OrderNotIncreasing() external {
        bytes memory data = _proof(SGX_RETH, "a", SGX_RETH, "b");

        _expectSubProof(sgx, "a");

        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER_ORDER.selector);
        anyVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    // ---------------------------------------------------------------
    // ZkRequiredVerifier
    // ---------------------------------------------------------------

    function test_zkRequiredVerifier_AllowsSgxAndRisc0() external {
        bytes memory data = _proof(SGX_RETH, "sgx", RISC0_RETH, "r0");

        _expectSubProof(sgx, "sgx");
        _expectSubProof(risc0, "r0");

        zkRequiredVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_zkRequiredVerifier_AllowsSgxGethAndRisc0() external {
        bytes memory data = _proof(SGX_GETH, "geth", RISC0_RETH, "r0");

        _expectSubProof(sgxGeth, "geth");
        _expectSubProof(risc0, "r0");

        zkRequiredVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_zkRequiredVerifier_RevertWhen_TwoSgxNoZk() external {
        bytes memory data = _proof(SGX_GETH, "geth", SGX_RETH, "sgx");

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        zkRequiredVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_zkRequiredVerifier_RevertWhen_OrderNotIncreasing() external {
        bytes memory data = _proof(SGX_RETH, "sgx", SGX_RETH, "sgx2");

        _expectSubProof(sgx, "sgx");

        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER_ORDER.selector);
        zkRequiredVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    // ---------------------------------------------------------------
    // SgxAndZkVerifier
    // ---------------------------------------------------------------

    function test_sgxAndZkVerifier_AllowsSgxGethAndRisc0() external {
        bytes memory data = _proof(SGX_GETH, "geth", RISC0_RETH, "r0");

        _expectSubProof(sgxGeth, "geth");
        _expectSubProof(risc0, "r0");

        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_AllowsSgxGethAndSp1() external {
        bytes memory data = _proof(SGX_GETH, "geth", SP1_RETH, "sp1");

        _expectSubProof(sgxGeth, "geth");
        _expectSubProof(sp1, "sp1");

        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_AllowsSgxRethAndRisc0() external {
        bytes memory data = _proof(SGX_RETH, "sgx", RISC0_RETH, "r0");

        _expectSubProof(sgx, "sgx");
        _expectSubProof(risc0, "r0");

        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_AllowsSgxRethAndSp1() external {
        bytes memory data = _proof(SGX_RETH, "sgx", SP1_RETH, "sp1");

        _expectSubProof(sgx, "sgx");
        _expectSubProof(sp1, "sp1");

        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_RevertWhen_TwoZkNoSgx() external {
        bytes memory data = _proof(RISC0_RETH, "r0", SP1_RETH, "sp1");

        _expectSubProof(risc0, "r0");
        _expectSubProof(sp1, "sp1");

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_RevertWhen_TwoSgxNoZk() external {
        bytes memory data = _proof(SGX_GETH, "geth", SGX_RETH, "sgx");

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_RevertWhen_SingleSgxProof() external {
        bytes memory data = _proof(SGX_RETH, "sgx");

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_RevertWhen_SingleZkProof() external {
        bytes memory data = _proof(SP1_RETH, "sp1");

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    // ---------------------------------------------------------------
    // MainnetVerifier
    // ---------------------------------------------------------------

    function test_mainnetVerifier_AllowsSgxGethAndSgxReth() external {
        bytes memory data = _proof(SGX_GETH, "sgx-geth", SGX_RETH, "sgx-reth");

        _expectSubProof(sgxGeth, "sgx-geth");
        _expectSubProof(sgx, "sgx-reth");

        mainnetVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_mainnetVerifier_AllowsSgxRethAndRisc0() external {
        bytes memory data = _proof(SGX_RETH, "sgx-reth", RISC0_RETH, "r0");

        _expectSubProof(sgx, "sgx-reth");
        _expectSubProof(risc0, "r0");

        mainnetVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_mainnetVerifier_RevertWhen_FirstVerifierIsNotSgx() external {
        bytes memory data = _proof(RISC0_RETH, "r0", SP1_RETH, "sp1");

        _expectSubProof(risc0, "r0");
        _expectSubProof(sp1, "sp1");

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        mainnetVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _proof(
        ComposeVerifier.VerifierType _id,
        bytes memory _data
    )
        private
        pure
        returns (bytes memory)
    {
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](1);
        proofs[0] = ComposeVerifier.SubProof(_id, _data);
        return abi.encode(proofs);
    }

    function _proof(
        ComposeVerifier.VerifierType _id1,
        bytes memory _data1,
        ComposeVerifier.VerifierType _id2,
        bytes memory _data2
    )
        private
        pure
        returns (bytes memory)
    {
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](2);
        proofs[0] = ComposeVerifier.SubProof(_id1, _data1);
        proofs[1] = ComposeVerifier.SubProof(_id2, _data2);
        return abi.encode(proofs);
    }

    function _expectSubProof(StubVerifier _verifier, bytes memory _data) private {
        vm.expectCall(
            address(_verifier),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, _data))
        );
    }
}
