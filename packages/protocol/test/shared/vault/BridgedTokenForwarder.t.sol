// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BridgedERC1155,
    BridgedERC20,
    BridgedERC20V2,
    BridgedERC721,
    EssentialContract,
    IBridgedERC1155,
    IBridgedERC1155Initializable,
    IBridgedERC20,
    IBridgedERC20Initializable,
    IBridgedERC721Initializable,
    IERC1155,
    IERC20,
    IERC721
} from "./BridgedTokenBeacon.h.sol";
import { ForwarderERC20V2Kit, TokenCall } from "./BridgedTokenForwarder.h.sol";
import {
    Ownable2StepUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @dev Covers the `BridgedTokenForwarder` contract itself, called directly instead of through a
/// token: its deployment, the five functions it answers and that it refuses to forward. It also
/// guards the one thing a forwarder takes away from the implementations behind it, the selectors
/// of its own functions.
/// @dev What a token does once it runs through the forwarder is covered by the other
/// `BridgedTokenForwarder_*.t.sol` files.
contract TestBridgedTokenForwarder is ForwarderERC20V2Kit {
    // ---------------------------------------------------------------
    // constructor
    // ---------------------------------------------------------------

    function test_constructor_RevertWhen_BeaconHasNoCode() public {
        vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_BEACON.selector);
        new BridgedTokenForwarder(address(0));

        // An address nothing was ever deployed at.
        address noCode = makeAddr("no code");
        assertEq(noCode.code.length, 0);
        vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_BEACON.selector);
        new BridgedTokenForwarder(noCode);

        // An account that holds ether is no contract either.
        address funded = makeAddr("funded account");
        vm.deal(funded, 1 ether);
        vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_BEACON.selector);
        new BridgedTokenForwarder(funded);
    }

    function test_constructor_SetsBeaconAndWritesNoStorage() public {
        vm.record();
        BridgedTokenForwarder deployed = new BridgedTokenForwarder(address(tVault));

        assertEq(deployed.beacon(), address(tVault));
        // The forwarder keeps the beacon in its code: it has no storage of its own that could
        // collide with the storage of a token.
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(deployed));
        assertEq(reads.length, 0, "storage read");
        assertEq(writes.length, 0, "storage written");
    }

    /// @dev Pins the limit of the constructor check: it tells a contract from an address without
    /// code, not a beacon from another contract. A forwarder bound to a contract that does not
    /// answer `implementation()` deploys, see `BridgedTokenForwarder_beaconFailure.t.sol` for what
    /// becomes of a token that moves to it.
    function test_constructor_AcceptsContractThatIsNotBeacon() public {
        address[3] memory notBeacons = [address(resolver), address(tBridge), address(eTokenA)];
        for (uint256 i; i < notBeacons.length; ++i) {
            assertEq(new BridgedTokenForwarder(notBeacons[i]).beacon(), notBeacons[i]);
        }
    }

    // ---------------------------------------------------------------
    // beacon / proxiableUUID
    // ---------------------------------------------------------------

    function test_beacon_ReturnsVault() public {
        assertEq(forwarder.beacon(), address(tVault));

        // And so does every token that runs through the forwarder.
        address token = _deployForwardedToken(0);
        assertEq(BridgedTokenForwarder(payable(token)).beacon(), address(tVault));

        // The beacon is the vault proxy: what it names changes with the vault.
        assertEq(IBeacon(forwarder.beacon()).implementation(), tVault.implementation());
    }

    function test_proxiableUUID_ReturnsImplementationSlotWhenCalledDirectly() public view {
        assertEq(forwarder.proxiableUUID(), IMPLEMENTATION_SLOT);
        assertEq(
            forwarder.proxiableUUID(),
            bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)
        );
    }

    /// @dev A token is a proxy, not a logic contract: it must not pass for something another
    /// proxy can be upgraded to.
    function test_proxiableUUID_RevertWhen_CalledThroughForwardedToken() public {
        address token = _deployForwardedToken(0);

        vm.expectRevert(bytes(MUST_NOT_DELEGATE));
        UUPSUpgradeable(token).proxiableUUID();
    }

    // ---------------------------------------------------------------
    // checkBeacon
    // ---------------------------------------------------------------

    function test_checkBeacon_PassesForVaultOfForwarder() public {
        // Called on the forwarder itself, by anybody. It reads and writes no storage.
        vm.record();
        vm.prank(Emma);
        forwarder.checkBeacon(address(tVault));
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(forwarder));
        assertEq(reads.length, 0, "storage read");
        assertEq(writes.length, 0, "storage written");

        // Called through a token, it is answered by the forwarder: no implementation has it.
        address token = _deployForwardedToken(0);
        vm.record();
        vm.prank(Emma);
        BridgedTokenForwarder(payable(token)).checkBeacon(address(tVault));
        _assertNoStorageWrites(token);

        // It is a view and returns nothing.
        bytes memory checkBeacon =
            abi.encodeCall(BridgedTokenForwarder.checkBeacon, (address(tVault)));
        (bool success, bytes memory returnData) = address(forwarder).staticcall(checkBeacon);
        assertTrue(success, "reverted under staticcall");
        assertEq(returnData.length, 0);
        (success, returnData) = token.staticcall(checkBeacon);
        assertTrue(success, "reverted under staticcall through the token");
        assertEq(returnData.length, 0);

        // It asks the vault for its implementation, as a forwarded call does.
        vm.expectCall(address(tVault), abi.encodeCall(IBeacon.implementation, ()), 1);
        forwarder.checkBeacon(address(tVault));
    }

    function test_checkBeacon_PassesWhateverImplementationVaultNames() public {
        address token = _deployForwardedToken(0);

        // The check is about the vault naming a contract, not about which one.
        _upgradeVault(_newImpl(7));
        forwarder.checkBeacon(address(tVault));
        BridgedTokenForwarder(payable(token)).checkBeacon(address(tVault));

        // A forwarder of another beacon passes for that beacon.
        address otherBeacon = address(_newBeacon(_newImpl(8)));
        BridgedTokenForwarder other = new BridgedTokenForwarder(otherBeacon);
        other.checkBeacon(otherBeacon);
    }

    function test_checkBeacon_RevertWhen_BeaconMismatch() public {
        address token = _deployForwardedToken(0);
        address otherBeacon = address(_newBeacon(tVault.implementation()));

        // The vault of the other chain, a beacon that names the very same implementation, no
        // address, the forwarder itself, the implementation of the vault, the implementation the
        // vault names, and a token.
        address[7] memory others = [
            address(eVault),
            otherBeacon,
            address(0),
            address(forwarder),
            tVault.impl(),
            tVault.implementation(),
            token
        ];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
            forwarder.checkBeacon(others[i]);

            vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
            BridgedTokenForwarder(payable(token)).checkBeacon(others[i]);
        }

        // The mismatch is found without asking anybody anything.
        vm.expectCall(address(eVault), abi.encodeCall(IBeacon.implementation, ()), 0);
        vm.expectCall(address(tVault), abi.encodeCall(IBeacon.implementation, ()), 0);
        vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
        forwarder.checkBeacon(address(eVault));
    }

    function testFuzz_checkBeacon_RevertWhen_BeaconMismatch(
        address _beacon,
        address _caller
    )
        public
    {
        vm.assume(_beacon != address(tVault));
        assumeNotForgeAddress(_caller);

        vm.prank(_caller);
        vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
        forwarder.checkBeacon(_beacon);
    }

    /// @dev The case the check exists for: a vault that is not a beacon yet. `DefaultResolver`
    /// stands for the implementation such a vault runs: a UUPS logic contract the vault proxy can
    /// be upgraded to and back from, which has no `implementation()`.
    function test_checkBeacon_RevertWhen_BeaconDoesNotAnswerImplementation() public {
        address token = _deployForwardedToken(0);
        address vaultImpl = tVault.impl();
        address notBeaconImpl = resolver.impl();
        TokenCall memory checkBeacon =
            TokenCall(Emma, abi.encodeCall(BridgedTokenForwarder.checkBeacon, (address(tVault))));
        _assertSucceeds(address(forwarder), checkBeacon);

        vm.prank(deployer);
        tVault.upgradeTo(notBeaconImpl);

        // The call to the vault reverts without data, and so does the check, on the forwarder and
        // through a token.
        _assertReverts(address(forwarder), checkBeacon, "");
        _assertReverts(token, checkBeacon, "");

        // The forwarder was right about its beacon all along: it passes once the vault names an
        // implementation again.
        vm.prank(deployer);
        tVault.upgradeTo(vaultImpl);
        _assertSucceeds(address(forwarder), checkBeacon);
        _assertSucceeds(token, checkBeacon);

        // A forwarder bound to a contract that never was a beacon.
        address[3] memory notBeacons = [address(resolver), address(tBridge), address(eTokenA)];
        for (uint256 i; i < notBeacons.length; ++i) {
            BridgedTokenForwarder other = new BridgedTokenForwarder(notBeacons[i]);
            _assertReverts(
                address(other),
                TokenCall(Emma, abi.encodeCall(BridgedTokenForwarder.checkBeacon, (notBeacons[i]))),
                ""
            );
        }
    }

    function test_checkBeacon_RevertWhen_BeaconNamesImplementationWithoutCode() public {
        // An account without code, and no address at all.
        address[2] memory implementations = [makeAddr("no code"), address(0)];
        for (uint256 i; i < implementations.length; ++i) {
            address namingNothing = _beaconNaming(implementations[i]);
            BridgedTokenForwarder other = new BridgedTokenForwarder(namingNothing);

            vm.expectRevert(BridgedTokenForwarder.BTF_INVALID_IMPL.selector);
            other.checkBeacon(namingNothing);

            // Which beacon it is comes first.
            vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
            other.checkBeacon(address(tVault));
        }
    }

    function test_checkBeacon_RevertWhen_EtherIsSent() public {
        vm.deal(Emma, 1 ether);
        vm.prank(Emma);
        (bool success, bytes memory returnData) = address(forwarder)
        .call{
            value: 1 ether
        }(abi.encodeCall(BridgedTokenForwarder.checkBeacon, (address(tVault))));

        assertFalse(success, "ether taken");
        assertEq(returnData, "");
        assertEq(address(forwarder).balance, 0);
        assertEq(Emma.balance, 1 ether);
    }

    // ---------------------------------------------------------------
    // upgradeTo / upgradeToAndCall, called directly
    // ---------------------------------------------------------------

    function test_upgradeTo_RevertWhen_CalledDirectly() public {
        address impl = tVault.implementation();

        // The vault owner, the vault, the deployer of the forwarder and a stranger.
        address[4] memory callers = [deployer, address(tVault), address(this), Emma];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_DELEGATED));
            forwarder.upgradeTo(impl);
        }
        assertEq(_implementationSlot(address(forwarder)), address(0));
    }

    function test_upgradeToAndCall_RevertWhen_CalledDirectly() public {
        address impl = tVault.implementation();
        bytes memory init2 = abi.encodeCall(BridgedERC20V2.init2, ());

        address[4] memory callers = [deployer, address(tVault), address(this), Emma];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_DELEGATED));
            forwarder.upgradeToAndCall(impl, "");

            vm.prank(callers[i]);
            vm.expectRevert(bytes(NOT_DELEGATED));
            forwarder.upgradeToAndCall(impl, init2);
        }

        // `upgradeToAndCall` is payable. The ether of a refused call stays with its sender.
        vm.deal(Emma, 1 ether);
        vm.prank(Emma);
        vm.expectRevert(bytes(NOT_DELEGATED));
        forwarder.upgradeToAndCall{ value: 1 ether }(impl, init2);
        assertEq(address(forwarder).balance, 0);
        assertEq(_implementationSlot(address(forwarder)), address(0));
    }

    // ---------------------------------------------------------------
    // fallback / receive, called directly
    // ---------------------------------------------------------------

    function test_fallback_RevertWhen_CalledDirectly() public {
        bytes[7] memory calls = [
            abi.encodeCall(IERC20.transfer, (Bob, 1 ether)),
            abi.encodeCall(IERC20.balanceOf, (Alice)),
            abi.encodeCall(IBridgedERC20.mint, (Emma, 1 ether)),
            abi.encodeCall(EssentialContract.pause, ()),
            abi.encodeCall(EssentialContract.impl, ()),
            // A selector no bridged token has, and calldata too short to hold a selector.
            hex"deadbeef",
            hex"01"
        ];

        // The vault owner, the vault and a stranger.
        address[3] memory callers = [deployer, address(tVault), Emma];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                _assertNotForwarded(callers[j], calls[i], 0);
            }
        }
    }

    /// @dev Forwarded, these calls would run the initializer of the vault's implementation on the
    /// storage of the forwarder, and whoever came first would own it.
    function test_fallback_RevertWhen_InitializerIsCalledDirectly() public {
        bytes[4] memory calls = [
            abi.encodeCall(
                IBridgedERC20Initializable.init,
                (Emma, address(eTokenA), ethereumChainId, 18, "TKA", "Token A")
            ),
            abi.encodeCall(BridgedERC20V2.init2, ()),
            abi.encodeCall(
                IBridgedERC721Initializable.init,
                (Emma, address(eTokenA), ethereumChainId, "TKA", "Token A")
            ),
            abi.encodeCall(
                IBridgedERC1155Initializable.init,
                (Emma, address(eTokenA), ethereumChainId, "TKA", "Token A")
            )
        ];

        address[3] memory callers = [deployer, address(tVault), Emma];
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                _assertNotForwarded(callers[j], calls[i], 0);
            }
        }

        // The slots a bridged token keeps its initializer version and its owner in are empty.
        assertEq(vm.load(address(forwarder), bytes32(0)), bytes32(0));
        assertEq(vm.load(address(forwarder), OWNER_SLOT), bytes32(0));
    }

    function test_receive_RevertWhen_CalledDirectly() public {
        // Empty calldata, without and with ether.
        _assertNotForwarded(Emma, "", 0);
        _assertNotForwarded(Emma, "", 1 ether);

        // A call with ether.
        _assertNotForwarded(Emma, abi.encodeCall(IERC20.transfer, (Bob, 1 ether)), 1 ether);
    }

    function testFuzz_fallback_RevertWhen_CalledDirectly(
        address _caller,
        bytes memory _data,
        uint256 _value
    )
        public
    {
        vm.assume(_caller != address(forwarder));
        assumeNotForgeAddress(_caller);
        // Calldata that selects none of the functions the forwarder answers itself.
        vm.assume(_data.length < 4 || !_isForwarderSelector(bytes4(_data)));

        _assertNotForwarded(_caller, _data, bound(_value, 0, 100 ether));
    }

    /// @dev Whoever calls the forwarder, with whatever calldata and ether, the forwarder ends up
    /// without storage and without ether: there is nothing in it to take over.
    function testFuzz_forwarder_HoldsNoStateWhateverIsCalledDirectly(
        address _caller,
        uint256 _selector,
        bytes memory _arguments,
        uint256 _value
    )
        public
    {
        vm.assume(_caller != address(forwarder));
        assumeNotForgeAddress(_caller);
        bytes4[5] memory selectors = _forwarderSelectors();
        bytes4 selector = selectors[_selector % selectors.length];
        _value = bound(_value, 0, 100 ether);
        vm.deal(_caller, _value);

        vm.record();
        vm.prank(_caller);
        (bool success, bytes memory returnData) =
            address(forwarder).call{ value: _value }(bytes.concat(selector, _arguments));

        (, bytes32[] memory writes) = vm.accesses(address(forwarder));
        assertEq(writes.length, 0, "storage written");
        assertEq(address(forwarder).balance, 0, "ether kept");
        // Only the three views succeed, and only without ether.
        if (success) {
            assertEq(_value, 0);
            if (selector == BEACON_SELECTOR) {
                assertEq(returnData, abi.encode(address(tVault)));
            } else if (selector == CHECK_BEACON_SELECTOR) {
                assertEq(abi.decode(_arguments, (address)), address(tVault));
                assertEq(returnData.length, 0);
            } else {
                assertEq(selector, UUPSUpgradeable.proxiableUUID.selector);
                assertEq(returnData, abi.encode(IMPLEMENTATION_SLOT));
            }
        }
    }

    // ---------------------------------------------------------------
    // Selectors
    // ---------------------------------------------------------------

    /// @dev A function of the vault's implementation whose selector is one of the forwarder's
    /// cannot be reached through a forwarded token. This reads the selectors the compiler wrote
    /// down for each contract: the forwarder has exactly five functions, the bridged token
    /// implementations have the three UUPS ones among them, which is the point of the forwarder,
    /// and none has a `beacon()` or a `checkBeacon(address)`.
    /// @dev A new implementation with a function that collides with one of the five makes this
    /// test fail, provided it is added to the list.
    function test_selectors_ForwarderShadowsOnlyUUPSFunctionsOfImplementations() public view {
        // The selectors are what anybody computes from the signatures.
        assertEq(BEACON_SELECTOR, bytes4(0x59659e90));
        assertEq(CHECK_BEACON_SELECTOR, bytes4(keccak256("checkBeacon(address)")));
        assertEq(CHECK_BEACON_SELECTOR, bytes4(0x26a2541a));

        bytes4[5] memory own = _forwarderSelectors();
        bytes4[] memory compiled = _compiledSelectors(type(BridgedTokenForwarder).creationCode);
        assertEq(compiled.length, own.length, "the forwarder has another function");
        for (uint256 i; i < own.length; ++i) {
            assertTrue(_has(compiled, own[i]), "the forwarder lacks a function");
        }

        string[4] memory names =
            ["BridgedERC20", "BridgedERC20V2", "BridgedERC721", "BridgedERC1155"];
        bytes4[][4] memory implementations = [
            _compiledSelectors(type(BridgedERC20).creationCode),
            _compiledSelectors(type(BridgedERC20V2).creationCode),
            _compiledSelectors(type(BridgedERC721).creationCode),
            _compiledSelectors(type(BridgedERC1155).creationCode)
        ];

        // What was read is the list of functions of the contract it is taken for: the functions
        // each kind of bridged token is known by are in it, those of another kind are not.
        bytes4[8] memory common = [
            OwnableUpgradeable.owner.selector,
            OwnableUpgradeable.transferOwnership.selector,
            Ownable2StepUpgradeable.acceptOwnership.selector,
            EssentialContract.pause.selector,
            EssentialContract.unpause.selector,
            EssentialContract.impl.selector,
            BridgedTokenBase.upgradeBeaconTo.selector,
            IERC165.supportsInterface.selector
        ];
        for (uint256 i; i < implementations.length; ++i) {
            for (uint256 j; j < common.length; ++j) {
                assertTrue(_has(implementations[i], common[j]), names[i]);
            }
        }
        bytes4[5] memory erc20 = [
            IERC20.transfer.selector,
            IERC20.transferFrom.selector,
            IBridgedERC20.mint.selector,
            IBridgedERC20.burn.selector,
            IBridgedERC20Initializable.init.selector
        ];
        for (uint256 i; i < erc20.length; ++i) {
            assertTrue(_has(implementations[0], erc20[i]), names[0]);
            assertTrue(_has(implementations[1], erc20[i]), names[1]);
            assertFalse(_has(implementations[3], erc20[i]), names[3]);
        }
        assertFalse(_has(implementations[0], BridgedERC20V2.init2.selector), names[0]);
        assertFalse(_has(implementations[0], BridgedERC20V2.permit.selector), names[0]);
        assertTrue(_has(implementations[1], BridgedERC20V2.init2.selector), names[1]);
        assertTrue(_has(implementations[1], BridgedERC20V2.permit.selector), names[1]);
        assertTrue(_has(implementations[2], IERC721.ownerOf.selector), names[2]);
        assertTrue(_has(implementations[2], IBridgedERC721Initializable.init.selector), names[2]);
        assertFalse(_has(implementations[2], IERC1155.safeBatchTransferFrom.selector), names[2]);
        assertTrue(_has(implementations[3], IERC1155.safeBatchTransferFrom.selector), names[3]);
        assertTrue(_has(implementations[3], IBridgedERC1155.mintBatch.selector), names[3]);
        assertFalse(_has(implementations[3], IERC721.ownerOf.selector), names[3]);

        for (uint256 i; i < implementations.length; ++i) {
            bytes4[] memory selectors = implementations[i];
            assertTrue(_has(selectors, UUPSUpgradeable.upgradeTo.selector), names[i]);
            assertTrue(_has(selectors, UUPSUpgradeable.upgradeToAndCall.selector), names[i]);
            assertTrue(_has(selectors, UUPSUpgradeable.proxiableUUID.selector), names[i]);
            assertFalse(_has(selectors, BEACON_SELECTOR), names[i]);
            assertFalse(_has(selectors, CHECK_BEACON_SELECTOR), names[i]);

            // Nothing else is shared.
            uint256 shared;
            for (uint256 j; j < selectors.length; ++j) {
                if (_isForwarderSelector(selectors[j])) ++shared;
            }
            assertEq(shared, 3, names[i]);
        }
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Asserts that the forwarder, called directly by `_caller` with `_data` and `_value`,
    /// reverts with `BTF_NOT_DELEGATED`, writes no storage and keeps no ether.
    function _assertNotForwarded(
        address _caller,
        bytes memory _data,
        uint256 _value
    )
        private
    {
        vm.deal(_caller, _value);

        vm.record();
        vm.prank(_caller);
        (bool success, bytes memory returnData) = address(forwarder).call{ value: _value }(_data);

        assertFalse(success, "call did not revert");
        assertEq(returnData, _error(BridgedTokenForwarder.BTF_NOT_DELEGATED.selector));
        _assertNoStorageWrites(address(forwarder));
        assertEq(address(forwarder).balance, 0, "ether kept");
        assertEq(_caller.balance, _value, "ether not returned");
    }

    /// @dev The selectors of the five functions the forwarder answers itself.
    function _forwarderSelectors() private pure returns (bytes4[5] memory) {
        return [
            UUPSUpgradeable.upgradeTo.selector,
            UUPSUpgradeable.upgradeToAndCall.selector,
            UUPSUpgradeable.proxiableUUID.selector,
            BEACON_SELECTOR,
            CHECK_BEACON_SELECTOR
        ];
    }

    function _isForwarderSelector(bytes4 _selector) private pure returns (bool) {
        bytes4[5] memory selectors = _forwarderSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            if (selectors[i] == _selector) return true;
        }
        return false;
    }

    /// @dev The selectors of every external and public function of the contract with the creation
    /// code `_creationCode`, read from the artifact the compiler wrote for it. The artifact is
    /// looked up by that code, wherever the profile in use puts its artifacts.
    function _compiledSelectors(bytes memory _creationCode)
        private
        view
        returns (bytes4[] memory selectors_)
    {
        string memory artifact = vm.readFile(vm.getArtifactPathByCode(_creationCode));
        string[] memory signatures = vm.parseJsonKeys(artifact, ".methodIdentifiers");
        selectors_ = new bytes4[](signatures.length);
        for (uint256 i; i < signatures.length; ++i) {
            selectors_[i] = bytes4(keccak256(bytes(signatures[i])));
        }
    }

    function _has(bytes4[] memory _selectors, bytes4 _selector) private pure returns (bool) {
        for (uint256 i; i < _selectors.length; ++i) {
            if (_selectors[i] == _selector) return true;
        }
        return false;
    }
}
