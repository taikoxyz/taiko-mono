// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0028Harness } from "./Proposal0028Harness.sol";
import { Test } from "forge-std/src/Test.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @dev Literal expectations are pinned to finalized mainnet state and published v0.10.0 assets,
/// independently of the proposal's constant libraries.
abstract contract Proposal0028Assertions is Test {
    address internal constant DAO_CONTROLLER = 0x75Ba76403b13b26AD1beC70D6eE937314eeaCD0a;
    string internal constant ACTION_FILE = "script/layer1/proposals/Proposal0028.action.md";

    /// @dev Returns the complete expected zero-value L1 payload in execution order.
    function _expectedActions() internal pure returns (Controller.Action[] memory actions_) {
        actions_ = new Controller.Action[](20);
        actions_[0] = Controller.Action(
            0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b,
            0,
            abi.encodeWithSignature(
                "setImageIdTrusted(bytes32,bool)",
                bytes32(0x88712dad7dc78126ee7bb592282d3102569c706f1b9db80580a582e5ffd1dfb0),
                false
            )
        );
        actions_[1] = Controller.Action(
            0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b,
            0,
            abi.encodeWithSignature(
                "setImageIdTrusted(bytes32,bool)",
                bytes32(0x04480b22e244d60165f3d0898bc61ea084d9c76221464a8a3c3343c74889040a),
                false
            )
        );
        actions_[2] = Controller.Action(
            0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b,
            0,
            abi.encodeWithSignature(
                "setImageIdTrusted(bytes32,bool)",
                bytes32(0xbdef9b67c00d367ba001fc32a2f6a24bd6d500ff865307bd8be843d51e3b19b9),
                true
            )
        );
        actions_[3] = Controller.Action(
            0x059dAF31F571da48Ab4e74Ae12F64f907681Cd8b,
            0,
            abi.encodeWithSignature(
                "setImageIdTrusted(bytes32,bool)",
                bytes32(0x5fee817e954089c6123ff7356f448031fd5d28628463bfba09d3572951d48efa),
                true
            )
        );
        actions_[4] = Controller.Action(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0,
            abi.encodeWithSignature(
                "setProgramTrusted(bytes32,bool)",
                bytes32(0x0012b97234e59f2319d44202c7b093fed9c9a51b2068e38d26625c139d668c97),
                false
            )
        );
        actions_[5] = Controller.Action(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0,
            abi.encodeWithSignature(
                "setProgramTrusted(bytes32,bool)",
                bytes32(0x095cb91a3967c8c63a8840587b093fed4e4d28d901a38e344cc4b8271d668c97),
                false
            )
        );
        actions_[6] = Controller.Action(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0,
            abi.encodeWithSignature(
                "setProgramTrusted(bytes32,bool)",
                bytes32(0x0017912dfd72308e2e2cd4211b05ed73a97eb7f576816adec2606a37507de51e),
                false
            )
        );
        actions_[7] = Controller.Action(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0,
            abi.encodeWithSignature(
                "setProgramTrusted(bytes32,bool)",
                bytes32(0x0bc896fe5c8c238b459a8423305ed73a4bf5bfab5a05ab7b04c0d46e507de51e),
                false
            )
        );
        actions_[8] = Controller.Action(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0,
            abi.encodeWithSignature(
                "setProgramTrusted(bytes32,bool)",
                bytes32(0x00c97a2da9129fdef9b18fae12db4aea5fb02dd90fa5a8999bee3b945d6c9aca),
                true
            )
        );
        actions_[9] = Controller.Action(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0,
            abi.encodeWithSignature(
                "setProgramTrusted(bytes32,bool)",
                bytes32(0x64bd16d444a7f7be3631f5c22db4aea57d816ec83e96a26637dc77285d6c9aca),
                true
            )
        );
        actions_[10] = Controller.Action(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0,
            abi.encodeWithSignature(
                "setProgramTrusted(bytes32,bool)",
                bytes32(0x0071ddf506df20dbdca08715774787e8736d01b20f40165be5097af5ce45300f),
                true
            )
        );
        actions_[11] = Controller.Action(
            0x73A0Db393ef87ce781ac7957bE10D6628432100F,
            0,
            abi.encodeWithSignature(
                "setProgramTrusted(bytes32,bool)",
                bytes32(0x38eefa8337c836f71410e2ae74787e871b680d903d00596f4a12f5eb4e45300f),
                true
            )
        );
        actions_[12] = Controller.Action(
            0x0ffa4A625ED9DB32B70F99180FD00759fc3e9261,
            0,
            abi.encodeWithSignature(
                "setMrEnclave(bytes32,bool)",
                bytes32(0x8c23c79045b9b6bb827eab208e0fe58d7446a57a55f3dfc825c90e904953105b),
                false
            )
        );
        actions_[13] = Controller.Action(
            0x8d7C954960a36a7596d7eA4945dDf891967ca8A3,
            0,
            abi.encodeWithSignature(
                "setMrEnclave(bytes32,bool)",
                bytes32(0xfeabd725eb5bb621b5c6a5071d1702bcbe06a643b42a0db8f381d5bc07dd81bf),
                false
            )
        );
        actions_[14] = Controller.Action(
            0x8d7C954960a36a7596d7eA4945dDf891967ca8A3,
            0,
            abi.encodeWithSignature(
                "setMrEnclave(bytes32,bool)",
                bytes32(0x6f3c8c55ec62fe48b83e57463e8717aa9f8594418203c9520f0f80e6f4fc4d87),
                false
            )
        );
        actions_[15] = Controller.Action(
            0x0ffa4A625ED9DB32B70F99180FD00759fc3e9261,
            0,
            abi.encodeWithSignature(
                "setMrEnclave(bytes32,bool)",
                bytes32(0x73d600c3adbc208e86c69b0cef95fd5083b958cc839edd5eb141042134d37a71),
                true
            )
        );
        actions_[16] = Controller.Action(
            0x8d7C954960a36a7596d7eA4945dDf891967ca8A3,
            0,
            abi.encodeWithSignature(
                "setMrEnclave(bytes32,bool)",
                bytes32(0x523012e6db12da04c57f16b0541473097ba0cfd326b9df57b8a6889b5a8cada1),
                true
            )
        );
        actions_[17] = Controller.Action(
            0x8d7C954960a36a7596d7eA4945dDf891967ca8A3,
            0,
            abi.encodeWithSignature(
                "setMrEnclave(bytes32,bool)",
                bytes32(0xc4b576e64ffb489bb402c8823171496557e0d766b8b445619473c6eaba882cbb),
                true
            )
        );
        uint256[] memory ids = new uint256[](1);
        ids[0] = 3;
        actions_[18] = Controller.Action(
            0x41e79EB4F03aBB5DF8716B759528dc5d8f6a84Ee,
            0,
            abi.encodeWithSignature("deleteInstances(uint256[])", ids)
        );
        actions_[19] = Controller.Action(
            0x9D3C595BFf6Ff7D2b2CbdEcF94aD917eB2fCFFd8,
            0,
            abi.encodeWithSignature("deleteInstances(uint256[])", ids)
        );
    }

    /// @dev Reads the actual generated DAO payload; malformed or missing files fail.
    function _committedActions() internal view returns (Controller.Action[] memory actions_) {
        return abi.decode(_parseFile(vm.readFile(ACTION_FILE)), (Controller.Action[]));
    }

    error MalformedActionFile();
    error NoncanonicalCalldata();

    /// @dev Parses the file used for human review and DAO submission.
    function _parseFile(string memory _file) internal pure returns (bytes memory raw_) {
        string[] memory parts = vm.split(_file, "- Calldata: `");
        require(parts.length == 2, MalformedActionFile());
        string[] memory targetParts = vm.split(_file, "\n- To (DAO Controller): `");
        require(targetParts.length == 2, MalformedActionFile());
        string memory targetLine = vm.split(targetParts[1], "\n")[0];
        string[] memory targetField = vm.split(targetLine, "`");
        require(
            targetField.length == 2 && bytes(targetField[0]).length == 42
                && bytes(targetField[1]).length == 0,
            MalformedActionFile()
        );
        require(vm.parseAddress(targetField[0]) == DAO_CONTROLLER, MalformedActionFile());
        raw_ = vm.parseBytes(vm.split(parts[1], "`")[0]);
        require(
            keccak256(raw_) == keccak256(abi.encode(_expectedActions())), NoncanonicalCalldata()
        );
    }
}

contract Proposal0028Test is Proposal0028Assertions {
    /// @notice Pins every target, zero ETH value, selector, argument and action order.
    function test_buildL1Actions_EncodesExactTwentyPublishedIdentityActions() external {
        Proposal0028Harness proposal = new Proposal0028Harness();
        Controller.Action[] memory actual = proposal.exposedBuildL1Actions();
        Controller.Action[] memory expected = _expectedActions();
        assertEq(actual.length, 20);
        for (uint256 i; i < actual.length; ++i) {
            assertEq(actual[i].target, expected[i].target, "target");
            assertEq(actual[i].value, 0, "nonzero ETH");
            assertEq(actual[i].data, expected[i].data, "selector/arguments/order");
            assertTrue(actual[i].target != address(0) && actual[i].target != DAO_CONTROLLER);
        }
    }

    /// @notice The canonical production printer emits precisely the expected L1-only ABI.
    function test_actionFile_MatchesProductionBuilderAndLiteralPayload() external {
        Proposal0028Harness proposal = new Proposal0028Harness();
        bytes memory committed = _parseFile(vm.readFile(ACTION_FILE));
        assertEq(
            committed, abi.encode(proposal.exposedBuildL1Actions()), "stale generated action file"
        );
        assertEq(committed, abi.encode(_expectedActions()), "wrong generated payload");
    }

    /// @notice Test-only access to validate synthetic malformed action files without disk writes.
    function parseFile(string memory _file) external pure returns (bytes memory raw_) {
        return _parseFile(_file);
    }

    /// @notice Trailing ABI words must not be hidden by decode/re-encode normalization.
    function test_actionFile_RevertWhen_TrailingCalldataBytes() external {
        bytes memory raw = abi.encodePacked(abi.encode(_expectedActions()), bytes32(uint256(1)));
        string memory file = string.concat(
            "# Proposal0028\n- To (DAO Controller): `",
            vm.toString(DAO_CONTROLLER),
            "`\n- Calldata: `",
            vm.toString(raw),
            "`\n"
        );
        vm.expectRevert(NoncanonicalCalldata.selector);
        this.parseFile(file);
    }

    /// @notice A correct address in unrelated prose cannot conceal a wrong To field.
    function test_actionFile_RevertWhen_WrongTargetHasCorrectAddressElsewhere() external {
        string memory file = string.concat(
            "# Proposal0028\n- To (DAO Controller): `0x000000000000000000000000000000000000bEEF`\nExpected elsewhere: ",
            vm.toString(DAO_CONTROLLER),
            "\n- Calldata: `",
            vm.toString(abi.encode(_expectedActions())),
            "`\n"
        );
        vm.expectRevert(MalformedActionFile.selector);
        this.parseFile(file);
    }

    /// @notice Address casing does not change the strict anchored DAO target field.
    function test_actionFile_AcceptsLowercaseTargetAddress() external pure {
        string memory file = string.concat(
            "# Proposal0028\n- To (DAO Controller): `0x75ba76403b13b26ad1bec70d6ee937314eeacd0a`\n- Calldata: `",
            vm.toString(abi.encode(_expectedActions())),
            "`\n"
        );
        assertEq(_parseFile(file), abi.encode(_expectedActions()));
    }

    /// @notice No L2 message or execution budget is part of this rotation.
    function test_buildL2Actions_HasNoL2Leg() external {
        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            new Proposal0028Harness().exposedBuildL2Actions();
        assertEq(executionId, 0);
        assertEq(gasLimit, 0);
        assertEq(actions.length, 0);
    }
}
