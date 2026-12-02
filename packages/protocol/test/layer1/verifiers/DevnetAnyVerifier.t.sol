// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { Test } from "forge-std/src/Test.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { ComposeVerifier } from "src/layer1/verifiers/compose/ComposeVerifier.sol";
import { DevnetAnyVerifier } from "src/layer1/verifiers/compose/DevnetAnyVerifier.sol";

contract DevnetArgumentVerifier is IProofVerifier {
    uint256 private immutable _id;
    uint256 private immutable _age;
    bytes32 private immutable _commitment;

    constructor(uint256 _verifierId, uint256 _proposalAge, bytes32 _commitmentHash) {
        _id = _verifierId;
        _age = _proposalAge;
        _commitment = _commitmentHash;
    }

    /// @inheritdoc IProofVerifier
    function verifyProof(
        uint256 _proposalAge,
        bytes32 _commitmentHash,
        bytes calldata _proof
    )
        external
        view
    {
        require(
            _proposalAge == _age && _commitmentHash == _commitment
                && keccak256(_proof) == keccak256(abi.encode(_id)),
            UnexpectedInputs()
        );
    }

    error UnexpectedInputs();
}

contract DevnetAnyVerifierTest is Test {
    uint256 private constant PROPOSAL_AGE = 37;
    bytes32 private constant COMMITMENT = keccak256("devnet landing statement");

    struct RawSubProof {
        uint8 verifierId;
        bytes proof;
    }

    DevnetAnyVerifier private _verifier;

    function setUp() external {
        address[6] memory verifiers;
        for (uint256 i; i < verifiers.length; ++i) {
            verifiers[i] = address(new DevnetArgumentVerifier(i + 1, PROPOSAL_AGE, COMMITMENT));
        }
        _verifier = new DevnetAnyVerifier(
            verifiers[0], verifiers[1], verifiers[2], verifiers[3], verifiers[4], verifiers[5]
        );
    }

    function test_verifyProof_AcceptsEachConfiguredTypeIndividually() external view {
        for (uint256 id = 1; id <= uint256(ComposeVerifier.VerifierType.SP1_RETH); ++id) {
            _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, _encodeSingle(id));
        }
    }

    function test_verifyProof_AcceptsCanonicalSetOfConfiguredTypes() external view {
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](6);
        for (uint256 i; i < proofs.length; ++i) {
            proofs[i] = _subProof(i + 1);
        }
        _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, abi.encode(proofs));
    }

    function test_verifyProof_RevertWhen_EmptySet() external {
        bytes memory proof = abi.encode(new ComposeVerifier.SubProof[](0));
        vm.expectRevert(ComposeVerifier.CV_VERIFIERS_INSUFFICIENT.selector);
        _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, proof);
    }

    function test_verifyProof_RevertWhen_MalformedEncoding() external {
        vm.expectRevert();
        _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, hex"01");
    }

    function test_verifyProof_RevertWhen_NoneType() external {
        bytes memory proof = _encodeSingle(uint256(ComposeVerifier.VerifierType.NONE));
        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER.selector);
        _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, proof);
    }

    function test_verifyProof_RevertWhen_TypeOutsideEnum() external {
        RawSubProof[] memory proofs = new RawSubProof[](1);
        proofs[0] = RawSubProof({ verifierId: 7, proof: hex"" });
        bytes memory encoded = abi.encode(proofs);
        vm.expectRevert();
        _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, encoded);
    }

    function test_verifyProof_RevertWhen_DuplicateType() external {
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](2);
        proofs[0] = _subProof(4);
        proofs[1] = _subProof(4);
        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER_ORDER.selector);
        _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, abi.encode(proofs));
    }

    function test_verifyProof_RevertWhen_DescendingTypes() external {
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](2);
        proofs[0] = _subProof(6);
        proofs[1] = _subProof(4);
        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER_ORDER.selector);
        _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, abi.encode(proofs));
    }

    function test_verifyProof_RevertWhen_TypeDisabled() external {
        DevnetAnyVerifier onlySgx = new DevnetAnyVerifier(
            address(0), address(0), address(0), _verifier.sgxRethVerifier(), address(0), address(0)
        );
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](2);
        proofs[0] = _subProof(4);
        proofs[1] = _subProof(5);
        vm.expectRevert(ComposeVerifier.CV_INVALID_SUB_VERIFIER.selector);
        onlySgx.verifyProof(PROPOSAL_AGE, COMMITMENT, abi.encode(proofs));
    }

    function test_verifyProof_RevertWhen_ConfiguredAddressHasNoCode() external {
        DevnetAnyVerifier withEoa = new DevnetAnyVerifier(
            address(0), address(0), address(0), makeAddr("no_code"), address(0), address(0)
        );
        bytes memory proof = _encodeSingle(4);
        vm.expectRevert();
        withEoa.verifyProof(PROPOSAL_AGE, COMMITMENT, proof);
    }

    function test_verifyProof_RevertWhen_SubsequentVerifierRejects() external {
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](2);
        proofs[0] = _subProof(4);
        proofs[1] = _subProof(5);
        proofs[1].proof = abi.encode(uint256(6));
        vm.expectRevert(DevnetArgumentVerifier.UnexpectedInputs.selector);
        _verifier.verifyProof(PROPOSAL_AGE, COMMITMENT, abi.encode(proofs));
    }

    function _subProof(uint256 _id) private pure returns (ComposeVerifier.SubProof memory proof_) {
        proof_ = ComposeVerifier.SubProof({
            verifierId: ComposeVerifier.VerifierType(_id), proof: abi.encode(_id)
        });
    }

    function _encodeSingle(uint256 _id) private pure returns (bytes memory encoded_) {
        ComposeVerifier.SubProof[] memory proofs = new ComposeVerifier.SubProof[](1);
        proofs[0] = _subProof(_id);
        encoded_ = abi.encode(proofs);
    }
}
