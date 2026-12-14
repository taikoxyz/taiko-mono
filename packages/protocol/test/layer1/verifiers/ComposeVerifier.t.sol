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
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_RETH), _toBytesArray(bytes("sgx"))
        );

        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx")))
        );

        anyVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_anyVerifier_RevertWhen_InvalidVerifierId() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.NONE), _toBytesArray(bytes("bad"))
        );

        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER.selector);
        anyVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_anyVerifier_RevertWhen_TooManyVerifiers() external {
        bytes memory data = _encodeProof(
            _toArray(
                ComposeVerifier.VerifierType.SGX_RETH, ComposeVerifier.VerifierType.RISC0_RETH
            ),
            _toBytesArray(bytes("sgx"), bytes("r0"))
        );

        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx")))
        );
        vm.expectCall(
            address(risc0),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("r0")))
        );

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        anyVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_anyVerifier_RevertWhen_OrderNotIncreasing() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_RETH, ComposeVerifier.VerifierType.SGX_RETH),
            _toBytesArray(bytes("a"), bytes("b"))
        );

        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("a")))
        );

        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER_ORDER.selector);
        anyVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    // ---------------------------------------------------------------
    // ZkRequiredVerifier
    // ---------------------------------------------------------------

    function test_zkRequiredVerifier_AllowsSgxAndRisc0() external {
        bytes memory data = _encodeProof(
            _toArray(
                ComposeVerifier.VerifierType.SGX_RETH, ComposeVerifier.VerifierType.RISC0_RETH
            ),
            _toBytesArray(bytes("sgx"), bytes("r0"))
        );

        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx")))
        );
        vm.expectCall(
            address(risc0),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("r0")))
        );

        zkRequiredVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_zkRequiredVerifier_AllowsSgxGethAndRisc0() external {
        bytes memory data = _encodeProof(
            _toArray(
                ComposeVerifier.VerifierType.SGX_GETH, ComposeVerifier.VerifierType.RISC0_RETH
            ),
            _toBytesArray(bytes("geth"), bytes("r0"))
        );

        vm.expectCall(
            address(sgxGeth),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("geth")))
        );
        vm.expectCall(
            address(risc0),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("r0")))
        );

        zkRequiredVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_zkRequiredVerifier_RevertWhen_TwoSgxNoZk() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_GETH, ComposeVerifier.VerifierType.SGX_RETH),
            _toBytesArray(bytes("geth"), bytes("sgx"))
        );

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        zkRequiredVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_zkRequiredVerifier_RevertWhen_OrderNotIncreasing() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_RETH, ComposeVerifier.VerifierType.SGX_RETH),
            _toBytesArray(bytes("sgx"), bytes("sgx2"))
        );

        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx")))
        );

        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER_ORDER.selector);
        zkRequiredVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    // ---------------------------------------------------------------
    // SgxAndZkVerifier
    // ---------------------------------------------------------------

    function test_sgxAndZkVerifier_AllowsSgxGethAndRisc0() external {
        bytes memory data = _encodeProof(
            _toArray(
                ComposeVerifier.VerifierType.SGX_GETH, ComposeVerifier.VerifierType.RISC0_RETH
            ),
            _toBytesArray(bytes("geth"), bytes("r0"))
        );

        vm.expectCall(
            address(sgxGeth),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("geth")))
        );
        vm.expectCall(
            address(risc0),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("r0")))
        );

        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_AllowsSgxGethAndSp1() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_GETH, ComposeVerifier.VerifierType.SP1_RETH),
            _toBytesArray(bytes("geth"), bytes("sp1"))
        );

        vm.expectCall(
            address(sgxGeth),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("geth")))
        );
        vm.expectCall(
            address(sp1),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sp1")))
        );

        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_AllowsSgxRethAndRisc0() external {
        bytes memory data = _encodeProof(
            _toArray(
                ComposeVerifier.VerifierType.SGX_RETH, ComposeVerifier.VerifierType.RISC0_RETH
            ),
            _toBytesArray(bytes("sgx"), bytes("r0"))
        );

        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx")))
        );
        vm.expectCall(
            address(risc0),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("r0")))
        );

        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_AllowsSgxRethAndSp1() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_RETH, ComposeVerifier.VerifierType.SP1_RETH),
            _toBytesArray(bytes("sgx"), bytes("sp1"))
        );

        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx")))
        );
        vm.expectCall(
            address(sp1),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sp1")))
        );

        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_RevertWhen_TwoZkNoSgx() external {
        bytes memory data = _encodeProof(
            _toArray(
                ComposeVerifier.VerifierType.RISC0_RETH, ComposeVerifier.VerifierType.SP1_RETH
            ),
            _toBytesArray(bytes("r0"), bytes("sp1"))
        );

        vm.expectCall(
            address(risc0),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("r0")))
        );
        vm.expectCall(
            address(sp1),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sp1")))
        );

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_RevertWhen_TwoSgxNoZk() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_GETH, ComposeVerifier.VerifierType.SGX_RETH),
            _toBytesArray(bytes("geth"), bytes("sgx"))
        );

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_RevertWhen_SingleSgxProof() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_RETH), _toBytesArray(bytes("sgx"))
        );

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_sgxAndZkVerifier_RevertWhen_SingleZkProof() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SP1_RETH), _toBytesArray(bytes("sp1"))
        );

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        sgxAndZkVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    // ---------------------------------------------------------------
    // MainnetVerifier
    // ---------------------------------------------------------------

    function test_mainnetVerifier_AllowsSgxGethAndSgxReth() external {
        bytes memory data = _encodeProof(
            _toArray(ComposeVerifier.VerifierType.SGX_GETH, ComposeVerifier.VerifierType.SGX_RETH),
            _toBytesArray(bytes("sgx-geth"), bytes("sgx-reth"))
        );

        vm.expectCall(
            address(sgxGeth),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx-geth")))
        );
        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx-reth")))
        );

        mainnetVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_mainnetVerifier_AllowsSgxRethAndRisc0() external {
        bytes memory data = _encodeProof(
            _toArray(
                ComposeVerifier.VerifierType.SGX_RETH, ComposeVerifier.VerifierType.RISC0_RETH
            ),
            _toBytesArray(bytes("sgx-reth"), bytes("r0"))
        );

        vm.expectCall(
            address(sgx),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sgx-reth")))
        );
        vm.expectCall(
            address(risc0),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("r0")))
        );

        mainnetVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    function test_mainnetVerifier_RevertWhen_FirstVerifierIsNotSgx() external {
        bytes memory data = _encodeProof(
            _toArray(
                ComposeVerifier.VerifierType.RISC0_RETH, ComposeVerifier.VerifierType.SP1_RETH
            ),
            _toBytesArray(bytes("r0"), bytes("sp1"))
        );

        vm.expectCall(
            address(risc0),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("r0")))
        );
        vm.expectCall(
            address(sp1),
            abi.encodeCall(IProofVerifier.verifyProof, (0, TRANSITIONS_HASH, bytes("sp1")))
        );

        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        mainnetVerifier.verifyProof(0, TRANSITIONS_HASH, data);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _encodeProof(
        ComposeVerifier.VerifierType[] memory ids,
        bytes[] memory payloads
    )
        private
        pure
        returns (bytes memory)
    {
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            proofs[i] = ComposeVerifier.SubProof({ verifierId: ids[i], proof: payloads[i] });
        }
        return abi.encode(proofs);
    }

    function _toArray(ComposeVerifier.VerifierType a)
        private
        pure
        returns (ComposeVerifier.VerifierType[] memory arr)
    {
        arr = new ComposeVerifier.VerifierType[](1);
        arr[0] = a;
    }

    function _toArray(
        ComposeVerifier.VerifierType a,
        ComposeVerifier.VerifierType b
    )
        private
        pure
        returns (ComposeVerifier.VerifierType[] memory arr)
    {
        arr = new ComposeVerifier.VerifierType[](2);
        arr[0] = a;
        arr[1] = b;
    }

    function _toBytesArray(bytes memory a) private pure returns (bytes[] memory arr) {
        arr = new bytes[](1);
        arr[0] = a;
    }

    function _toBytesArray(
        bytes memory a,
        bytes memory b
    )
        private
        pure
        returns (bytes[] memory arr)
    {
        arr = new bytes[](2);
        arr[0] = a;
        arr[1] = b;
    }
}
