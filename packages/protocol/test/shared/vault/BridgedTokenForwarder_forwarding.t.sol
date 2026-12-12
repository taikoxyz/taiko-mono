// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BridgedTokenBeaconTestBase,
    EssentialContract,
    IVersioned
} from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20Kit,
    ForwarderERC20V1Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit,
    TokenCall
} from "./BridgedTokenForwarder.h.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @dev Covers how a call travels through a forwarded token, whatever the kind of the token: the
/// token (an ERC-1967 proxy) delegates to the forwarder, which asks the vault for the
/// implementation and delegates on to it. The caller, the storage, the events, the return data
/// and the revert data are those of a call to a token that a vault deployed as a beacon proxy.
/// @dev What the tokens of one standard do with such a call is covered by
/// `BridgedTokenForwarder_erc20.t.sol`, `_erc721.t.sol` and `_erc1155.t.sol`.
abstract contract ForwarderForwardingTests is ForwarderKit {
    function test_fallback_AsksBeaconForImplementationOnEveryCall() public {
        address token = _deployForwardedToken(0);
        TokenCall[] memory calls = _calls(token);

        // One question per call: the forwarder keeps nothing between two calls.
        vm.expectCall(_vault(), abi.encodeCall(IBeacon.implementation, ()), uint64(calls.length));
        for (uint256 i; i < calls.length; ++i) {
            _assertSucceeds(token, calls[i]);
        }
    }

    function test_fallback_RunsImplementationOnStorageOfTokenOnly() public {
        address token = _deployForwardedToken(0);
        address vaultTokenImpl = IBeacon(_vault()).implementation();
        TokenCall[] memory calls = _calls(token);

        vm.record();
        for (uint256 i; i < calls.length; ++i) {
            _assertSucceeds(token, calls[i]);
        }

        // The calls changed the token and nothing else: neither the forwarder, nor the
        // implementation, nor the vault hold anything of a token.
        (, bytes32[] memory writes) = vm.accesses(token);
        assertGt(writes.length, 0, "token not written");
        _assertNoStorageWrites(address(forwarder));
        _assertNoStorageWrites(vaultTokenImpl);
        _assertNoStorageWrites(_vault());
    }

    /// @dev The caller the implementation sees is the caller of the token, not the token or the
    /// forwarder, and what it emits is emitted by the token.
    function test_fallback_PreservesCallerAndEmitter() public {
        address token = _deployForwardedToken(0);
        _transferTokenOwnership(token, Emma);

        // The previous owner, the vault, the forwarder and the token itself are not the owner.
        address[4] memory callers = [deployer, _vault(), address(forwarder), token];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_OWNER));
            BridgedTokenBase(token).pause();
        }

        vm.expectEmit(token);
        emit EssentialContract.Paused(Emma);
        vm.prank(Emma);
        BridgedTokenBase(token).pause();
        assertTrue(BridgedTokenBase(token).paused());

        vm.expectEmit(token);
        emit EssentialContract.Unpaused(Emma);
        vm.prank(Emma);
        BridgedTokenBase(token).unpause();
    }

    function test_fallback_AnswersViewsUnderStaticcall() public {
        address token = _deployForwardedToken(0);
        TokenCall[] memory calls = _calls(token);

        // A view of the implementation.
        (bool success, bytes memory viewed) = token.staticcall(calls[2].data);
        assertTrue(success, "view reverted");
        assertEq(viewed, _assertSucceeds(token, calls[2]));
        (success, viewed) = token.staticcall(abi.encodeCall(OwnableUpgradeable.owner, ()));
        assertTrue(success, "owner() reverted");
        assertEq(viewed, abi.encode(deployer));

        // What the forwarder answers itself.
        (success, viewed) = token.staticcall(abi.encodeWithSelector(BEACON_SELECTOR));
        assertTrue(success, "beacon() reverted");
        assertEq(viewed, abi.encode(_vault()));
        (success, viewed) =
            token.staticcall(abi.encodeCall(BridgedTokenForwarder.checkBeacon, (_vault())));
        assertTrue(success, "checkBeacon() reverted");
        assertEq(viewed, "");

        // A call that changes the token does not get through a staticcall. The attempt burns
        // the gas it is given.
        bytes memory state = _state(token);
        vm.prank(calls[0].caller);
        (success,) = token.staticcall{ gas: 200_000 }(calls[0].data);
        assertFalse(success, "transfer under staticcall");
        assertEq(_state(token), state);
    }

    function test_fallback_RevertWhen_EtherIsSent() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        TokenCall memory transfer = _transferCall();
        vm.deal(transfer.caller, 10 ether);

        // Ether alone, nothing at all, and ether along with a call. No bridged token takes any
        // of them, and the revert carries no data, as that of a beacon proxy token.
        bytes[3] memory datas = [bytes(""), bytes(""), transfer.data];
        uint256[3] memory values = [uint256(1 ether), 0, 1 ether];
        for (uint256 i; i < datas.length; ++i) {
            vm.prank(transfer.caller);
            (bool success, bytes memory returnData) =
                forwarded.call{ value: values[i] }(datas[i]);
            assertFalse(success, "forwarded token took the call");
            assertEq(returnData, "");

            vm.prank(transfer.caller);
            (success, returnData) = viaBeacon.call{ value: values[i] }(datas[i]);
            assertFalse(success, "beacon proxy token took the call");
            assertEq(returnData, "");
        }

        assertEq(forwarded.balance, 0);
        assertEq(address(forwarder).balance, 0);
        assertEq(transfer.caller.balance, 10 ether);

        // The same call without ether goes through.
        _assertSucceeds(forwarded, transfer);
    }

    function test_fallback_RevertWhen_SelectorIsUnknown() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);

        // A selector no implementation has, a function the vault's implementation does not have
        // yet, and calldata too short to hold a selector.
        bytes[4] memory datas = [
            bytes(hex"deadbeef"),
            abi.encodeCall(IVersioned.version, ()),
            hex"01",
            hex"a9059c"
        ];
        for (uint256 i; i < datas.length; ++i) {
            _assertReverts(forwarded, TokenCall(Alice, datas[i]), "");
            _assertReverts(viaBeacon, TokenCall(Alice, datas[i]), "");
        }
    }

    /// @dev A custom error and a revert string of the implementation reach the caller of the token
    /// as they are.
    function test_fallback_ReturnsRevertDataOfImplementation() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        vm.startPrank(deployer);
        BridgedTokenBase(forwarded).pause();
        BridgedTokenBase(viaBeacon).pause();
        vm.stopPrank();

        bytes memory invalidPause = _error(EssentialContract.INVALID_PAUSE_STATUS.selector);
        _assertReverts(forwarded, _transferCall(), invalidPause);
        _assertReverts(viaBeacon, _transferCall(), invalidPause);

        TokenCall memory unpause = TokenCall(Emma, abi.encodeCall(EssentialContract.unpause, ()));
        _assertReverts(forwarded, unpause, _reason(NOT_OWNER));
        _assertReverts(viaBeacon, unpause, _reason(NOT_OWNER));
    }

    /// @dev Every sort of call a token receives has the same outcome on a forwarded token as on a
    /// beacon proxy token of the same vault with the same holdings: success or revert, return
    /// data, events and resulting holdings. `BridgedTokenForwarder_differential.t.sol` fuzzes it.
    function test_fallback_HasSameOutcomeAsBeaconProxyToken() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        assertEq(_holdings(forwarded), _holdings(viaBeacon));

        // Both run the implementation the vault provides and claim the same interfaces.
        bytes4[] memory interfaceIds = _interfaceIds();
        for (uint256 i; i < interfaceIds.length; ++i) {
            assertTrue(IERC165(forwarded).supportsInterface(interfaceIds[i]));
            assertTrue(IERC165(viaBeacon).supportsInterface(interfaceIds[i]));
        }
        assertFalse(IERC165(forwarded).supportsInterface(0xffffffff));
        assertFalse(IERC165(viaBeacon).supportsInterface(0xffffffff));

        TokenCall[] memory forwardedCalls = _calls(forwarded);
        TokenCall[] memory beaconCalls = _calls(viaBeacon);
        for (uint256 i; i < forwardedCalls.length; ++i) {
            _assertSameOutcome(forwarded, forwardedCalls[i], viaBeacon, beaconCalls[i]);
            assertEq(_holdings(forwarded), _holdings(viaBeacon));
        }

        // The last of the calls paused the tokens: now the same calls fail the same way.
        for (uint256 i; i < forwardedCalls.length; ++i) {
            _assertSameOutcome(forwarded, forwardedCalls[i], viaBeacon, beaconCalls[i]);
        }
        assertEq(_holdings(forwarded), _holdings(viaBeacon));
    }

    /// @dev Pins the differences between a forwarded token and a beacon proxy token of the same
    /// vault. All of them are about how the token finds its implementation and who can change
    /// that, none about the token itself.
    function test_fallback_DiffersFromBeaconProxyTokenOnlyInProxyFunctions() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        _assertIsBeaconProxyOf(viaBeacon, _vault());
        address newImpl = _newImpl(5);
        address otherBeacon = address(_newBeacon(newImpl));
        bytes memory upgradeTo = abi.encodeCall(UUPSUpgradeable.upgradeTo, (newImpl));
        bytes memory upgradeBeaconTo =
            abi.encodeCall(BridgedTokenBase.upgradeBeaconTo, (otherBeacon));

        // 1. `impl()`: the forwarder for the one, nothing for the other.
        assertEq(EssentialContract(forwarded).impl(), address(forwarder));
        assertEq(EssentialContract(viaBeacon).impl(), address(0));

        // 2. `beacon()` and `checkBeacon(address)`: the forwarder answers them, no implementation
        // does.
        TokenCall memory checkBeacon =
            TokenCall(Emma, abi.encodeCall(BridgedTokenForwarder.checkBeacon, (_vault())));
        assertEq(BridgedTokenForwarder(payable(forwarded)).beacon(), _vault());
        _assertReverts(viaBeacon, TokenCall(Emma, abi.encodeWithSelector(BEACON_SELECTOR)), "");
        assertEq(_assertSucceeds(forwarded, checkBeacon), "");
        _assertReverts(viaBeacon, checkBeacon, "");

        // 3. `upgradeTo`: refused to anybody but the owner on the one, to everybody on the other.
        _assertReverts(
            forwarded,
            TokenCall(Emma, upgradeTo),
            _error(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector)
        );
        _assertReverts(viaBeacon, TokenCall(Emma, upgradeTo), _reason(NOT_ACTIVE_PROXY));
        _assertReverts(viaBeacon, TokenCall(deployer, upgradeTo), _reason(NOT_ACTIVE_PROXY));

        // 4. `upgradeBeaconTo`: refused to everybody on the one, to anybody but the owner on the
        // other.
        _assertReverts(
            forwarded,
            TokenCall(deployer, upgradeBeaconTo),
            _error(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector)
        );
        _assertReverts(forwarded, TokenCall(Emma, upgradeBeaconTo), _reason(NOT_OWNER));
        _assertReverts(viaBeacon, TokenCall(Emma, upgradeBeaconTo), _reason(NOT_OWNER));

        // `proxiableUUID()` is the same: neither token is a logic contract.
        TokenCall memory proxiableUUID =
            TokenCall(Emma, abi.encodeCall(UUPSUpgradeable.proxiableUUID, ()));
        _assertReverts(forwarded, proxiableUUID, _reason(MUST_NOT_DELEGATE));
        _assertReverts(viaBeacon, proxiableUUID, _reason(MUST_NOT_DELEGATE));

        // Each owner has one way to give its token an implementation of its own.
        _assertSucceeds(forwarded, TokenCall(deployer, upgradeTo));
        _assertSucceeds(viaBeacon, TokenCall(deployer, upgradeBeaconTo));
        assertEq(IVersioned(forwarded).version(), 5);
        assertEq(IVersioned(viaBeacon).version(), 5);
        assertEq(_holdings(forwarded), _holdings(viaBeacon));
    }
}

/// @dev `ForwarderForwardingTests` for a legacy ERC20 at initializer version 1.
contract TestBridgedTokenForwarder_forwarding_ERC20V1 is
    ForwarderERC20V1Kit,
    ForwarderForwardingTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderForwardingTests` for a legacy ERC20 at initializer version 2.
contract TestBridgedTokenForwarder_forwarding_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderForwardingTests
{
    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderForwardingTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_forwarding_ERC721 is
    ForwarderERC721Kit,
    ForwarderForwardingTests
{
    function setUpOnEthereum() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderForwardingTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_forwarding_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderForwardingTests
{
    function setUpOnEthereum()
        internal
        override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase)
    {
        ForwarderERC1155Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC1155Kit.setUpOnTaiko();
    }
}
