// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { MockHasClaim } from "./MockHasClaim.sol";
import { LibEtnaKeys } from "src/layer2/etna/libs/LibEtnaKeys.sol";
import { CommonTest } from "test/shared/CommonTest.sol";

contract LibEtnaKeysHarness {
    function parsePublicKey(bytes calldata _publicKey) external pure returns (bytes32, bytes8) {
        return LibEtnaKeys.parsePublicKey(_publicKey);
    }

    function requireSigned(
        bytes32 _ckHead,
        bytes8 _ckTail,
        bytes memory _message
    )
        external
        view
    {
        LibEtnaKeys.requireSigned(_ckHead, _ckTail, _message);
    }
}

contract LibEtnaKeysTest is CommonTest {
    /// @dev The key with the bytes 1 to 40.
    bytes32 private constant _HEAD =
        0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20;
    bytes8 private constant _TAIL = 0x2122232425262728;

    /// @dev `signedMessage("etna")`.
    bytes private constant _MESSAGE =
        hex"8192fedfd52be15ad35719af8e8c8945e030e6b7784629e587b577f6c3121f9086f12de671c7c171";

    /// @dev The claim that the key signed `_MESSAGE`, after the leanSPHINCS verifier's address.
    bytes private constant _CLAIM = hex"00000000000000000000000000000000000000000000000000000000000081a3"
        hex"2828"
        hex"0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728"
        hex"8192fedfd52be15ad35719af8e8c8945e030e6b7784629e587b577f6c3121f9086f12de671c7c171";

    LibEtnaKeysHarness internal keys;

    function setUp() public virtual override {
        super.setUp();
        keys = new LibEtnaKeysHarness();
    }

    // ---------------------------------------------------------------
    // parsePublicKey
    // ---------------------------------------------------------------

    function test_parsePublicKey_SplitsAfter32Bytes() external view {
        (bytes32 ckHead, bytes8 ckTail) = keys.parsePublicKey(
            hex"0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f202122232425262728"
        );
        assertEq(ckHead, _HEAD, "head");
        assertEq(bytes32(ckTail), bytes32(_TAIL), "tail");
    }

    function test_parsePublicKey_AcceptsAKeyWithOneNonzeroByte() external view {
        bytes memory publicKey = new bytes(40);
        publicKey[39] = 0x01;
        (bytes32 ckHead, bytes8 ckTail) = keys.parsePublicKey(publicKey);
        assertEq(ckHead, bytes32(0), "last byte: head");
        assertEq(uint64(ckTail), 1, "last byte: tail");

        publicKey = new bytes(40);
        publicKey[0] = 0x01;
        (ckHead, ckTail) = keys.parsePublicKey(publicKey);
        assertEq(uint256(ckHead), 1 << 248, "first byte: head");
        assertEq(uint64(ckTail), 0, "first byte: tail");
    }

    function test_parsePublicKey_RevertWhen_KeyIsZero() external {
        vm.expectRevert(LibEtnaKeys.InvalidPublicKey.selector);
        keys.parsePublicKey(new bytes(40));
    }

    function test_parsePublicKey_RevertWhen_LengthIsNot40() external {
        bytes memory publicKey = bytes.concat(_HEAD, _TAIL);
        bytes[3] memory publicKeys =
            [bytes(""), bytes.concat(_HEAD, bytes7(_TAIL)), bytes.concat(publicKey, hex"29")];
        for (uint256 i; i < publicKeys.length; ++i) {
            vm.expectRevert(LibEtnaKeys.InvalidPublicKey.selector);
            keys.parsePublicKey(publicKeys[i]);
        }
    }

    // ---------------------------------------------------------------
    // ckAddr and signedMessage
    // ---------------------------------------------------------------

    function test_ckAddr_IsTheEndOfTheKeyHash() external pure {
        assertEq(LibEtnaKeys.ckAddr(_HEAD, _TAIL), 0x07138035852be93f533E5c737463cCd67E6FE67E);
    }

    function test_signedMessage_JoinsTwoTaggedHashes() external pure {
        assertEq(
            LibEtnaKeys.signedMessage(""),
            hex"bc36789e7a1e281436464229828f817d6612f7b477d66591ff96a9e064bcc98a5fe7f977e71dba2e",
            "no data"
        );
        assertEq(LibEtnaKeys.signedMessage("etna"), _MESSAGE, "four bytes");
    }

    // ---------------------------------------------------------------
    // requireSigned
    // ---------------------------------------------------------------

    /// @dev The mock proves a claim only for the exact bytes of the call.
    function test_requireSigned_AsksForTheClaimOfTheKeyAndTheMessage() external {
        assertEq(_CLAIM.length, 114, "claim length");
        vm.etch(LibEtnaKeys.HAS_CLAIM, type(MockHasClaim).runtimeCode);
        bytes[] memory claims = new bytes[](1);
        claims[0] = _CLAIM;
        EtnaVoteKeys.prove(claims);

        keys.requireSigned(_HEAD, _TAIL, _MESSAGE);
    }

    function test_requireSigned_RevertWhen_ClaimIsNotProven() external {
        vm.etch(LibEtnaKeys.HAS_CLAIM, type(MockHasClaim).runtimeCode);
        _assertNotProven();
    }

    function test_requireSigned_RevertWhen_HasClaimHasNoCode() external {
        assertEq(LibEtnaKeys.HAS_CLAIM.code.length, 0, "no code");
        _assertNotProven();
    }

    function test_requireSigned_RevertWhen_TheCallFails() external {
        vm.etch(LibEtnaKeys.HAS_CLAIM, hex"fe");
        _assertNotProven();
        // Reverts with the word 1.
        vm.etch(LibEtnaKeys.HAS_CLAIM, hex"60015f5260205ffd");
        _assertNotProven();
    }

    // ---------------------------------------------------------------
    // HAS_CLAIM
    // ---------------------------------------------------------------

    /// @dev The deterministic deployment proxy takes a salt, then the creation code: here, what
    /// solc makes of `HasClaim.yul`. `forge test` compiles no Yul, so `GenerateGenesis.g.sol` checks
    /// that the artifact has this address and this runtime code.
    function test_HAS_CLAIM_IsWhereTheDeploymentProxyPutsHasClaim() external {
        bytes memory creationCode =
            hex"601480600a5f395ff3fe36601f19018060205f375f8035b45f5260205ff3";
        (bool ok, bytes memory deployed) =
            0x4e59b44847b379578588920cA78FbF26c0B4956C.call(bytes.concat(bytes32(0), creationCode));
        assertTrue(ok, "deployed");
        assertEq(deployed, abi.encodePacked(LibEtnaKeys.HAS_CLAIM), "address");
        assertEq(
            LibEtnaKeys.HAS_CLAIM.code,
            hex"36601f19018060205f375f8035b45f5260205ff3",
            "runtime code"
        );
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _assertNotProven() private {
        vm.expectRevert(LibEtnaKeys.SignatureNotProven.selector);
        keys.requireSigned(_HEAD, _TAIL, _MESSAGE);
    }
}
