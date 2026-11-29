// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { TestBridge2BitmapBase } from "./TestBridge2BitmapBase.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { Bridge_PreBitmap } from "test/shared/bridge/helpers/Bridge_PreBitmap.sol";

/// @title BridgeImpl_ReportingVersion
/// @notice A UUPS implementation that reports a chosen `PROCESSED_IDS_VERSION` and does nothing
/// else. It stands in for an implementation of another version, which the bridge itself cannot
/// provide: its version is a constant.
/// @custom:security-contact security@taiko.xyz
contract BridgeImpl_ReportingVersion is UUPSUpgradeable {
    /// @notice The version this implementation reports.
    uint256 public immutable PROCESSED_IDS_VERSION;

    /// @param _version The version to report.
    constructor(uint256 _version) {
        PROCESSED_IDS_VERSION = _version;
    }

    /// @dev Lets anyone upgrade: the stub has no state worth guarding.
    function _authorizeUpgrade(address) internal override { }
}

/// @title BridgeImpl_RevertingOnVersion
/// @notice A UUPS implementation whose `PROCESSED_IDS_VERSION` reverts.
/// @custom:security-contact security@taiko.xyz
contract BridgeImpl_RevertingOnVersion is UUPSUpgradeable {
    /// @notice Always reverts.
    /// @return Nothing.
    function PROCESSED_IDS_VERSION() external pure returns (uint256) {
        revert VERSION_UNAVAILABLE();
    }

    /// @dev Lets anyone upgrade: the stub has no state worth guarding.
    function _authorizeUpgrade(address) internal override { }

    error VERSION_UNAVAILABLE();
}

/// @title BridgeImpl_AnsweringWithRawBytes
/// @notice A UUPS implementation without a `PROCESSED_IDS_VERSION` function whose fallback answers
/// every unknown call, that one included, with a fixed number of bytes: words holding the value 2,
/// cut off at the chosen length.
/// @custom:security-contact security@taiko.xyz
contract BridgeImpl_AnsweringWithRawBytes is UUPSUpgradeable {
    uint256 private immutable _length;

    /// @param _answerLength The number of bytes to answer with, at most 64.
    constructor(uint256 _answerLength) {
        _length = _answerLength;
    }

    /// @notice Answers any unknown call with the configured number of bytes.
    fallback() external {
        uint256 length = _length;
        assembly {
            mstore(0x00, 2)
            mstore(0x20, 2)
            return(0x00, length)
        }
    }

    /// @dev Lets anyone upgrade: the stub has no state worth guarding.
    function _authorizeUpgrade(address) internal override { }
}

/// @title TestBridge2_upgradeFloor
/// @notice The upgrade floor: a proxy that runs the bitmap implementation can only be upgraded to
/// an implementation that reports a `PROCESSED_IDS_VERSION` at least as high as the current one.
/// The pre-bitmap implementation, which would process every bitmap-delivered message a second
/// time, has no such function and is refused.
/// @dev `Bridge_PreBitmap` is a frozen copy of the last implementation without the bitmap. The
/// way from it to the bitmap implementation is covered in `Bridge2_processedBitmapLegacy.t.sol`.
/// @custom:security-contact security@taiko.xyz
contract TestBridge2_upgradeFloor is TestBridge2BitmapBase {
    /// @dev The ID of the message delivered on the bitmap in these tests.
    uint64 private constant _ID = 300;

    /// @dev The ERC-1967 implementation slot of the bridge proxy.
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev The pre-bitmap implementation, with the same settings as the one the proxy runs.
    address private _preBitmapImpl;

    /// @notice Deploys the fixture and the pre-bitmap implementation.
    function setUp() public override {
        super.setUp();
        _preBitmapImpl = address(
            new Bridge_PreBitmap(
                address(resolver),
                address(eSignalService),
                getQuotaManager(),
                getPauser(),
                getRecallEnabled()
            )
        );
    }

    // ---------------------------------------------------------------
    // Refused
    // ---------------------------------------------------------------

    /// @notice The bitmap implementation reports version 1, through the proxy and on its own.
    function test_PROCESSED_IDS_VERSION_IsOne() public view {
        assertEq(eBridge.PROCESSED_IDS_VERSION(), 1);
        assertEq(Bridge(payable(_implementation())).PROCESSED_IDS_VERSION(), 1);
    }

    /// @notice The proxy cannot be rolled back to the pre-bitmap implementation, by `upgradeTo`
    /// or by `upgradeToAndCall`, and a message delivered on the bitmap stays unprocessable.
    function test_upgradeTo_RevertWhen_ImplementationIsThePreBitmapBridge() public {
        IBridge.Message memory delivered = _taikoMessage(_ID, Zachary);
        _process(delivered, Carol);
        address impl = _implementation();

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(deployer);
        eBridge.upgradeTo(_preBitmapImpl);

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(deployer);
        eBridge.upgradeToAndCall(_preBitmapImpl, "");

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(deployer);
        eBridge.upgradeToAndCall(_preBitmapImpl, abi.encodeCall(Bridge.init2, ()));

        assertEq(_implementation(), impl, "implementation");
        _assertRecord(delivered, IBridge.Status.NEW, true);
        _assertNotProcessable(delivered);
        assertEq(Zachary.balance, VALUE);
    }

    /// @notice Any implementation without the version function is refused, also one that is a
    /// valid UUPS implementation in every other respect, like the resolver's.
    function test_upgradeTo_RevertWhen_ImplementationHasNoVersionFunction() public {
        address impl = _implementation();
        address resolverImpl = address(new DefaultResolver());

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(deployer);
        eBridge.upgradeTo(resolverImpl);

        assertEq(_implementation(), impl, "implementation");
    }

    /// @notice An implementation that reports a lower version than the current one is refused.
    function test_upgradeTo_RevertWhen_ImplementationReportsLowerVersion() public {
        address impl = _implementation();
        address lower = address(new BridgeImpl_ReportingVersion(0));

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(deployer);
        eBridge.upgradeTo(lower);

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(deployer);
        eBridge.upgradeToAndCall(lower, "");

        assertEq(_implementation(), impl, "implementation");
    }

    /// @notice An implementation whose version function reverts is refused.
    function test_upgradeTo_RevertWhen_VersionCallReverts() public {
        address impl = _implementation();
        address reverting = address(new BridgeImpl_RevertingOnVersion());

        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(deployer);
        eBridge.upgradeTo(reverting);

        assertEq(_implementation(), impl, "implementation");
    }

    /// @notice An address without code is refused, and so is an implementation that answers the
    /// version call with no data or with less than a word.
    /// @dev These do not fail the floor's own check: the answer cannot be decoded as a version,
    /// which reverts the upgrade outside the bridge's `try`, without `B_INVALID_UPGRADE`.
    function test_upgradeTo_RevertWhen_VersionAnswerCannotBeDecoded() public {
        address impl = _implementation();
        address[3] memory targets = [
            makeAddr("no code"),
            address(new BridgeImpl_AnsweringWithRawBytes(0)),
            address(new BridgeImpl_AnsweringWithRawBytes(31))
        ];
        assertEq(targets[0].code.length, 0);

        for (uint256 i; i < targets.length; ++i) {
            vm.prank(deployer);
            (bool success, bytes memory returnData) =
                address(eBridge).call(abi.encodeCall(UUPSUpgradeable.upgradeTo, (targets[i])));

            assertFalse(success, "upgrade went through");
            assertTrue(
                bytes4(returnData) != Bridge.B_INVALID_UPGRADE.selector, "refused by the floor"
            );
            assertEq(_implementation(), impl, "implementation");
        }
    }

    /// @notice The floor is on top of the owner check, not instead of it: nobody but the owner can
    /// upgrade, not even to an implementation the floor accepts.
    function test_upgradeTo_RevertWhen_CallerIsNotOwner() public {
        address impl = _implementation();
        address valid = _newBridgeImpl();

        address[3] memory callers = [Alice, Carol, address(this)];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert("Ownable: caller is not the owner");
            vm.prank(callers[i]);
            eBridge.upgradeTo(valid);

            vm.expectRevert("Ownable: caller is not the owner");
            vm.prank(callers[i]);
            eBridge.upgradeToAndCall(valid, abi.encodeCall(Bridge.init2, ()));
        }

        assertEq(_implementation(), impl, "implementation");
    }

    // ---------------------------------------------------------------
    // Accepted
    // ---------------------------------------------------------------

    /// @notice Another instance of the bitmap implementation, which reports the same version, is
    /// accepted, by `upgradeTo` and by `upgradeToAndCall`, and the bridge keeps its records.
    function test_upgradeTo_AcceptsImplementationWithTheSameVersion() public {
        IBridge.Message memory delivered = _taikoMessage(_ID, Zachary);
        _process(delivered, Carol);

        address first = _newBridgeImpl();
        vm.prank(deployer);
        eBridge.upgradeTo(first);
        assertEq(_implementation(), first, "implementation");

        // With a call to make on the new implementation: empty calldata would land in the
        // bridge's `receive`, which takes Ether from the pauser only.
        address second = _newBridgeImpl();
        vm.prank(deployer);
        eBridge.upgradeToAndCall(second, abi.encodeCall(Bridge.init2, ()));
        assertEq(_implementation(), second, "implementation");

        assertEq(eBridge.PROCESSED_IDS_VERSION(), 1);
        _assertRecord(delivered, IBridge.Status.NEW, true);
        _assertNotProcessable(delivered);
    }

    /// @notice An implementation that reports the same or a higher version is accepted, whatever
    /// else it is.
    function test_upgradeTo_AcceptsImplementationReportingSameOrHigherVersion() public {
        uint256[3] memory versions = [uint256(1), 2, type(uint256).max];
        for (uint256 i; i < versions.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            address target = address(new BridgeImpl_ReportingVersion(versions[i]));

            vm.prank(deployer);
            eBridge.upgradeTo(target);

            assertEq(_implementation(), target, "implementation");
            assertEq(eBridge.PROCESSED_IDS_VERSION(), versions[i]);
            vm.revertToState(snapshot);
        }
    }

    /// @notice The floor reads one word of the answer and takes it as the version: an
    /// implementation that answers the version call with a word, or more, holding a high enough
    /// number passes, although it has no such function.
    function test_upgradeTo_AcceptsImplementationAnsweringWithAWord() public {
        uint256[2] memory lengths = [uint256(32), 64];
        for (uint256 i; i < lengths.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            address target = address(new BridgeImpl_AnsweringWithRawBytes(lengths[i]));

            vm.prank(deployer);
            eBridge.upgradeTo(target);

            assertEq(_implementation(), target, "implementation");
            vm.revertToState(snapshot);
        }
    }

    // ---------------------------------------------------------------
    // Why the floor exists
    // ---------------------------------------------------------------

    /// @notice HAZARD the floor prevents, pinned so that the floor is not taken for a formality:
    /// on the pre-bitmap implementation a message that was delivered on the bitmap is delivered
    /// a second time.
    /// @dev The upgrade the bridge refuses is forced here by writing the proxy's implementation
    /// slot. A bitmap delivery leaves no `messageStatus` entry, the pre-bitmap implementation
    /// reads nothing else, and the message's signal stays provable, so nothing remembers the
    /// first delivery.
    function test_upgradeTo_Hazard_PreBitmapImplementationWouldDeliverBitmapMessageTwice() public {
        IBridge.Message memory delivered = _taikoMessage(_ID, Zachary);
        assertEq(uint8(_process(delivered, Carol)), uint8(IBridge.Status.DONE));
        _assertRecord(delivered, IBridge.Status.NEW, true);
        _assertNotProcessable(delivered);
        assertEq(Zachary.balance, VALUE);
        uint256 bridgeBalance = address(eBridge).balance;

        // What the floor refuses...
        vm.expectRevert(Bridge.B_INVALID_UPGRADE.selector);
        vm.prank(deployer);
        eBridge.upgradeTo(_preBitmapImpl);

        // ...done behind its back.
        vm.store(address(eBridge), _IMPLEMENTATION_SLOT, bytes32(uint256(uint160(_preBitmapImpl))));
        assertEq(_implementation(), _preBitmapImpl);

        // The bit is still there, and the pre-bitmap implementation does not look at it.
        assertEq(_word(taikoChainId, _ID), _bit(_ID), "bitmap word");
        assertEq(uint8(_process(delivered, Carol)), uint8(IBridge.Status.DONE));
        assertEq(Zachary.balance, 2 * VALUE, "second delivery");
        assertEq(address(eBridge).balance, bridgeBalance - VALUE, "bridge paid twice");
    }

    // ---------------------------------------------------------------
    // Private Functions
    // ---------------------------------------------------------------

    /// @dev Reads the implementation the bridge proxy runs from its ERC-1967 slot.
    /// @return impl_ The implementation.
    function _implementation() private view returns (address impl_) {
        impl_ = address(uint160(uint256(vm.load(address(eBridge), _IMPLEMENTATION_SLOT))));
    }
}
