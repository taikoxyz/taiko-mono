// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IVersioned } from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit,
    TokenCall
} from "./BridgedTokenForwarder.h.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

/// @dev Covers how a call travels through a forwarded token, whatever the kind of the token: the
/// token (an ERC-1967 proxy) delegates to the forwarder, which asks the vault for the
/// implementation and delegates on to it. The caller, the storage, the events, the return data
/// and the revert data are those of a call to a token that a vault deployed as a beacon proxy.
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

    function test_fallback_RevertWhen_EtherIsSent() public {
        address forwarded = _deployForwardedToken(0);
        address viaBeacon = _bridgeInToken(1);
        TokenCall memory transfer = _transferCall();
        vm.deal(transfer.caller, 10 ether);

        // Ether alone, nothing at all, and ether along with a call. No bridged token takes any
        // of them, and the revert carries no data, as that of a beacon proxy token.
        bytes[3] memory payloads = [bytes(""), bytes(""), transfer.data];
        uint256[3] memory values = [uint256(1 ether), 0, 1 ether];
        for (uint256 i; i < payloads.length; ++i) {
            vm.prank(transfer.caller);
            (bool success, bytes memory returnData) =
                forwarded.call{ value: values[i] }(payloads[i]);
            assertFalse(success, "forwarded token took the call");
            assertEq(returnData, "");

            vm.prank(transfer.caller);
            (success, returnData) = viaBeacon.call{ value: values[i] }(payloads[i]);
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
        bytes[4] memory payloads =
            [bytes(hex"deadbeef"), abi.encodeCall(IVersioned.version, ()), hex"01", hex"a9059c"];
        for (uint256 i; i < payloads.length; ++i) {
            _assertReverts(forwarded, TokenCall(Alice, payloads[i]), "");
            _assertReverts(viaBeacon, TokenCall(Alice, payloads[i]), "");
        }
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
        bytes4[2] memory unsupported = [bytes4(0xffffffff), bytes4(keccak256("no interface"))];
        for (uint256 i; i < unsupported.length; ++i) {
            assertFalse(IERC165(forwarded).supportsInterface(unsupported[i]));
            assertFalse(IERC165(viaBeacon).supportsInterface(unsupported[i]));
        }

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
}

/// @dev `ForwarderForwardingTests` for a legacy ERC20. Which initializer version it was at makes no
/// difference once it has moved, so one of the two is run.
contract TestBridgedTokenForwarder_forwarding_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderForwardingTests
{ }

/// @dev `ForwarderForwardingTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_forwarding_ERC721 is
    ForwarderERC721Kit,
    ForwarderForwardingTests
{ }

/// @dev `ForwarderForwardingTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_forwarding_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderForwardingTests
{ }
