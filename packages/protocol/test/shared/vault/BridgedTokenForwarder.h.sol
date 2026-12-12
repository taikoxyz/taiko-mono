// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    BeaconNamingAnyImplementation,
    BridgedERC1155,
    BridgedERC1155BeaconTestBase,
    BridgedERC1155_VersionedAs,
    BridgedERC20,
    BridgedERC20BeaconTestBase,
    BridgedERC20V2,
    BridgedERC20V2_VersionedAs,
    BridgedERC721,
    BridgedERC721BeaconTestBase,
    BridgedERC721_VersionedAs,
    BridgedTokenBeaconTestBase,
    CanonicalERC1155Token,
    CanonicalERC20Token,
    CanonicalERC721Token,
    ERC1967Proxy,
    EssentialContract,
    IBridgedERC1155,
    IBridgedERC1155Initializable,
    IBridgedERC20,
    IBridgedERC20Initializable,
    IBridgedERC20Migratable,
    IBridgedERC721,
    IBridgedERC721Initializable,
    IERC1155,
    IERC20,
    IERC721,
    Vm
} from "./BridgedTokenBeacon.h.sol";
import {
    ERC20Upgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { VmSafe } from "forge-std/src/Vm.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";
import { ERC1155Vault } from "src/shared/vault/ERC1155Vault.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";
import { ERC721Vault } from "src/shared/vault/ERC721Vault.sol";

/// @dev A call somebody makes to a token.
struct TokenCall {
    address caller;
    bytes data;
}

// ---------------------------------------------------------------
// What the forwarder tests share, whatever the kind of bridged token
// ---------------------------------------------------------------

/// @dev The base of the `BridgedTokenForwarder` tests. It deploys the forwarder of the Taiko vault
/// and names what a kind of bridged token has to provide, so that a test written once runs for
/// every kind: a legacy ERC20 at initializer version 1, a legacy ERC20 at version 2, a legacy
/// ERC721 and a legacy ERC1155 (see the kits below).
/// @dev Tokens are deployed, minted and burned by the real vaults for messages delivered through
/// the real bridges, see `BridgedTokenBeaconTestBase`.
abstract contract ForwarderKit is BridgedTokenBeaconTestBase {
    /// @dev The storage slot of OZ `OwnableUpgradeable._owner` in every bridged token, which the
    /// forwarder reads (see the `*_Layout.sol` files).
    bytes32 internal constant OWNER_SLOT = bytes32(uint256(51));

    /// @dev The selectors of `beacon()` and `checkBeacon(address)`, the two functions the forwarder
    /// answers itself that are not UUPS functions.
    bytes4 internal constant BEACON_SELECTOR = bytes4(keccak256("beacon()"));
    bytes4 internal constant CHECK_BEACON_SELECTOR = BridgedTokenForwarder.checkBeacon.selector;

    string internal constant NOT_DELEGATED = "Function must be called through delegatecall";
    string internal constant MUST_NOT_DELEGATE =
        "UUPSUpgradeable: must not be called through delegatecall";
    string internal constant NOT_UUPS = "ERC1967Upgrade: new implementation is not UUPS";
    string internal constant UNSUPPORTED_UUID = "ERC1967Upgrade: unsupported proxiableUUID";
    string internal constant DELEGATECALL_FAILED = "Address: low-level delegate call failed";

    /// @dev The forwarder of the Taiko vault, which every legacy token of that vault shares.
    BridgedTokenForwarder internal forwarder;

    /// @dev Owns the beacons that are not a vault. It owns no token and no vault.
    address internal beaconOwner = Grace;

    /// @dev Deploys the forwarder of the Taiko vault. A kit calls it once its vaults exist.
    function _deployForwarder() internal {
        // Anybody can deploy the forwarder: it has no owner and no state.
        forwarder = new BridgedTokenForwarder(_vault());
    }

    // ---------------------------------------------------------------
    // What a kind of bridged token has to provide
    // ---------------------------------------------------------------

    /// @dev The Taiko vault, which is the beacon of the bridged tokens.
    function _vault() internal view virtual returns (address);

    /// @dev Deploys a bridged token implementation bound to the Taiko vault whose `version()`
    /// returns `_version`.
    function _newImpl(uint256 _version) internal virtual returns (address);

    /// @dev Upgrades the Taiko vault, as its owner, to an implementation that names `_impl`.
    function _upgradeVaultTo(address _impl) internal virtual;

    /// @dev Deploys an implementation for the Taiko vault, the real one of its kind, that names
    /// `_bridgedTokenImpl`, if the vault implementation takes it.
    function _newVaultImpl(address _bridgedTokenImpl) internal virtual returns (address);

    /// @dev The Ethereum vault of the same kind: another vault, with a bridged token
    /// implementation of its own, for which that vault is the one that mints and burns.
    function _otherVault() internal view virtual returns (address);

    /// @dev The address of the canonical token number `_index` (0, 1 or 2) on Ethereum.
    function _canonicalAddress(uint256 _index) internal view virtual returns (address);

    /// @dev Deploys the implementation a legacy token of this kind runs before it moves to the
    /// forwarder.
    function _newLegacyImpl() internal virtual returns (address);

    /// @dev Deploys a bridged token for the canonical token number `_index` the way the vault did
    /// before it became a beacon: as an ERC-1967 proxy over `_newLegacyImpl()`, owned by the vault
    /// owner and registered in the vault. It holds nothing yet.
    function _deployLegacyToken(uint256 _index) internal virtual returns (address);

    /// @dev Bridges the canonical token number `_index` in to Alice and gives the bridged token
    /// balances and approvals. Returns the bridged token the vault minted: the legacy token if one
    /// was deployed for that canonical token, a beacon proxy otherwise. Returns on Taiko.
    function _bridgeInToken(uint256 _index) internal virtual returns (address);

    /// @dev Moves the legacy `_token` to `_forwarder` as `_caller`, with the call this kind of
    /// token uses on mainnet. It makes no call other than that one.
    function _migrateAs(address _caller, address _token, address _forwarder) internal virtual;

    /// @dev The storage slots of the token the migration writes besides the ERC-1967
    /// implementation slot.
    function _migrationWrites() internal pure virtual returns (bytes32[] memory);

    /// @dev The initializer version of a token of this kind once it moved to the forwarder.
    function _initializedVersionOnceMigrated() internal pure virtual returns (uint8);

    /// @dev Everything observable a bridged token holds: metadata, canonical token, owner, pending
    /// owner, pause, holdings and approvals of Alice, Bob and Carol.
    function _state(address _token) internal view virtual returns (bytes memory);

    /// @dev Delivers one message from Ethereum that makes the vault mint `_token` and one message
    /// to Ethereum for which the vault burns it, and asserts both took effect. Returns on Taiko.
    function _mintAndBurnThroughVault(address _token) internal virtual;

    /// @dev A transfer by Alice of something `_bridgeInToken` left her with.
    function _transferCall() internal view virtual returns (TokenCall memory);

    /// @dev Calls of every sort a token of this kind receives, all of which succeed on a token
    /// `_bridgeInToken` set up: a transfer and an approval by a holder, a view, a mint by the
    /// vault and a pause by the owner of `_token`.
    function _calls(address _token) internal view virtual returns (TokenCall[] memory);

    /// @dev A call derived from `_seed` that Alice, Bob, Carol or David makes to `_token`: a
    /// transfer or an approval, valid or not. Two tokens with the same holdings get the same call,
    /// except that a transfer to the token itself, which reverts, names each token.
    function _fuzzedCall(
        address _token,
        uint256 _seed
    )
        internal
        view
        virtual
        returns (TokenCall memory);

    /// @dev What Alice, Bob, Carol and David hold of `_token` and what they approved each other
    /// for.
    function _holdings(address _token) internal view virtual returns (bytes memory);

    /// @dev Interfaces a token of this kind supports according to ERC-165.
    function _interfaceIds() internal pure virtual returns (bytes4[] memory);

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Deploys a legacy token for the canonical token number `_index`, gives it holdings and
    /// approvals and moves it to `forwarder` as its owner. Returns on Taiko.
    function _deployForwardedToken(uint256 _index) internal returns (address token_) {
        token_ = _deployLegacyToken(_index);
        assertEq(_bridgeInToken(_index), token_, "the vault did not mint the legacy token");
        _migrateAs(deployer, token_, address(forwarder));
        _assertIsForwardedBy(token_, forwarder);
    }

    /// @dev Asserts that `_token` is an ERC-1967 proxy whose implementation is `_forwarder` and
    /// that answers `beacon()` with the beacon of that forwarder. It has neither an ERC-1967
    /// beacon nor an admin.
    function _assertIsForwardedBy(
        address _token,
        BridgedTokenForwarder _forwarder
    )
        internal
        view
    {
        assertEq(_token.codehash, keccak256(type(ERC1967Proxy).runtimeCode), "not ERC1967Proxy");
        assertEq(_implementationSlot(_token), address(_forwarder), "wrong implementation slot");
        assertEq(vm.load(_token, BEACON_SLOT), bytes32(0), "beacon slot set");
        assertEq(vm.load(_token, ADMIN_SLOT), bytes32(0), "admin slot set");
        assertEq(EssentialContract(_token).impl(), address(_forwarder), "wrong impl()");
        assertEq(
            BridgedTokenForwarder(payable(_token)).beacon(), _forwarder.beacon(), "wrong beacon()"
        );
    }

    /// @dev Asserts that the storage slots of `_account` written since `vm.record()` are exactly
    /// `_expected`, whatever the order and however often.
    function _assertWrittenSlots(address _account, bytes32[] memory _expected) internal {
        (, bytes32[] memory writes) = vm.accesses(_account);
        for (uint256 i; i < writes.length; ++i) {
            assertTrue(_contains(_expected, writes[i]), "unexpected slot written");
        }
        for (uint256 i; i < _expected.length; ++i) {
            assertTrue(_contains(writes, _expected[i]), "expected slot not written");
        }
    }

    /// @dev Asserts that `_caller` cannot change the implementation of `_token`, neither with
    /// `upgradeTo` nor with `upgradeToAndCall`, and that the attempt leaves the token as it was:
    /// it reverts with `_revertData`, writes no storage slot of the token, emits nothing, and the
    /// ERC-1967 slots and the state of the token are what they were.
    function _assertUpgradeRefused(
        address _token,
        address _caller,
        address _implementation,
        bytes memory _revertData
    )
        internal
    {
        bytes32 implementationSlot = vm.load(_token, IMPLEMENTATION_SLOT);
        bytes memory state = _state(_token);

        vm.recordLogs();
        vm.record();
        _assertReverts(
            _token,
            TokenCall(_caller, abi.encodeCall(UUPSUpgradeable.upgradeTo, (_implementation))),
            _revertData
        );
        _assertReverts(
            _token,
            TokenCall(
                _caller,
                abi.encodeCall(
                    UUPSUpgradeable.upgradeToAndCall,
                    (_implementation, abi.encodeCall(EssentialContract.paused, ()))
                )
            ),
            _revertData
        );

        assertEq(vm.getRecordedLogs().length, 0, "event emitted");
        _assertNoStorageWrites(_token);
        assertEq(vm.load(_token, IMPLEMENTATION_SLOT), implementationSlot, "impl slot changed");
        assertEq(vm.load(_token, BEACON_SLOT), bytes32(0), "beacon slot set");
        assertEq(vm.load(_token, ADMIN_SLOT), bytes32(0), "admin slot set");
        assertEq(_state(_token), state, "state changed");
    }

    /// @dev Makes `_call` to `_token`.
    function _perform(
        address _token,
        TokenCall memory _call
    )
        internal
        returns (bool success_, bytes memory returnData_)
    {
        vm.prank(_call.caller);
        (success_, returnData_) = _token.call(_call.data);
    }

    /// @dev Makes `_call` to `_token` and requires it to succeed.
    function _assertSucceeds(
        address _token,
        TokenCall memory _call
    )
        internal
        returns (bytes memory returnData_)
    {
        bool success;
        (success, returnData_) = _perform(_token, _call);
        assertTrue(success, "call reverted");
    }

    /// @dev Makes `_call` to `_token` and requires it to revert with exactly `_revertData`.
    function _assertReverts(
        address _token,
        TokenCall memory _call,
        bytes memory _revertData
    )
        internal
    {
        (bool success, bytes memory returnData) = _perform(_token, _call);
        assertFalse(success, "call did not revert");
        assertEq(returnData, _revertData, "wrong revert data");
    }

    /// @dev Makes `_call` to `_token` and returns what it emitted.
    function _performRecorded(
        address _token,
        TokenCall memory _call
    )
        internal
        returns (bool success_, bytes memory returnData_, Vm.Log[] memory logs_)
    {
        vm.recordLogs();
        (success_, returnData_) = _perform(_token, _call);
        logs_ = vm.getRecordedLogs();
    }

    /// @dev Makes `_callA` to `_tokenA` and `_callB` to `_tokenB` and asserts that the two have
    /// the same outcome: both succeed or both revert, with the same return or revert data, and
    /// each token emits the same events, itself.
    function _assertSameOutcome(
        address _tokenA,
        TokenCall memory _callA,
        address _tokenB,
        TokenCall memory _callB
    )
        internal
    {
        (bool successA, bytes memory returnDataA, Vm.Log[] memory logsA) =
            _performRecorded(_tokenA, _callA);
        (bool successB, bytes memory returnDataB, Vm.Log[] memory logsB) =
            _performRecorded(_tokenB, _callB);

        assertEq(successA, successB, "one call succeeded, the other reverted");
        assertEq(returnDataA, returnDataB, "different return data");
        assertEq(logsA.length, logsB.length, "different number of events");
        for (uint256 i; i < logsA.length; ++i) {
            assertEq(logsA[i].emitter, _tokenA, "event not emitted by the first token");
            assertEq(logsB[i].emitter, _tokenB, "event not emitted by the second token");
            assertEq(logsA[i].topics, logsB[i].topics, "different event topics");
            assertEq(logsA[i].data, logsB[i].data, "different event data");
        }
    }

    /// @dev `_assertSameOutcome` for where a failed assertion would go unnoticed: makes the two
    /// calls and returns whether they had the same outcome.
    function _hasSameOutcome(
        address _tokenA,
        TokenCall memory _callA,
        address _tokenB,
        TokenCall memory _callB
    )
        internal
        returns (bool)
    {
        (bool successA, bytes memory returnDataA, Vm.Log[] memory logsA) =
            _performRecorded(_tokenA, _callA);
        (bool successB, bytes memory returnDataB, Vm.Log[] memory logsB) =
            _performRecorded(_tokenB, _callB);

        if (successA != successB || keccak256(returnDataA) != keccak256(returnDataB)) return false;
        if (logsA.length != logsB.length) return false;
        for (uint256 i; i < logsA.length; ++i) {
            if (logsA[i].emitter != _tokenA || logsB[i].emitter != _tokenB) return false;
            if (keccak256(abi.encode(logsA[i].topics)) != keccak256(abi.encode(logsB[i].topics))) {
                return false;
            }
            if (keccak256(logsA[i].data) != keccak256(logsB[i].data)) return false;
        }
        return true;
    }

    /// @dev The number of delegatecalls to `_target` among `_accesses`, which
    /// `vm.stopAndReturnStateDiff()` returned.
    function _delegatecallsTo(
        Vm.AccountAccess[] memory _accesses,
        address _target
    )
        internal
        pure
        returns (uint256 count_)
    {
        for (uint256 i; i < _accesses.length; ++i) {
            if (
                _accesses[i].kind == VmSafe.AccountAccessKind.DelegateCall
                    && _accesses[i].account == _target
            ) ++count_;
        }
    }

    /// @dev The number of calls of any kind to `_target` among `_accesses`.
    function _callsTo(
        Vm.AccountAccess[] memory _accesses,
        address _target
    )
        internal
        pure
        returns (uint256 count_)
    {
        for (uint256 i; i < _accesses.length; ++i) {
            VmSafe.AccountAccessKind kind = _accesses[i].kind;
            if (
                _accesses[i].account == _target
                    && (kind == VmSafe.AccountAccessKind.Call
                        || kind == VmSafe.AccountAccessKind.StaticCall
                        || kind == VmSafe.AccountAccessKind.DelegateCall
                        || kind == VmSafe.AccountAccessKind.CallCode)
            ) ++count_;
        }
    }

    /// @dev Hands `_token` over to `_newOwner` in the two steps `Ownable2Step` takes.
    function _transferTokenOwnership(address _token, address _newOwner) internal {
        address tokenOwner = BridgedTokenBase(_token).owner();
        vm.prank(tokenOwner);
        BridgedTokenBase(_token).transferOwnership(_newOwner);
        vm.prank(_newOwner);
        BridgedTokenBase(_token).acceptOwnership();
        assertEq(BridgedTokenBase(_token).owner(), _newOwner);
    }

    /// @dev The address in the storage slot the forwarder reads the owner of `_token` from.
    function _ownerSlot(address _token) internal view returns (address) {
        return address(uint160(uint256(vm.load(_token, OWNER_SLOT))));
    }

    /// @dev Deploys an OpenZeppelin `UpgradeableBeacon` over `_impl`, owned by `beaconOwner`.
    function _newBeacon(address _impl) internal returns (UpgradeableBeacon beacon_) {
        vm.prank(beaconOwner);
        beacon_ = new UpgradeableBeacon(_impl);
    }

    /// @dev Deploys a beacon that names `_impl` as its implementation, whatever `_impl` is.
    function _beaconNaming(address _impl) internal returns (address) {
        return address(new BeaconNamingAnyImplementation(_impl));
    }

    /// @dev Alice, Bob, Carol and David.
    function _actors() internal view returns (address[4] memory) {
        return [Alice, Bob, Carol, David];
    }

    /// @dev The revert data of a custom error without arguments.
    function _error(bytes4 _selector) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(_selector);
    }

    /// @dev The revert data of `revert(_reason)` and of a failed `require(..., _reason)`.
    function _reason(string memory _reason_) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", _reason_);
    }

    function _contains(bytes32[] memory _slots, bytes32 _slot) internal pure returns (bool) {
        for (uint256 i; i < _slots.length; ++i) {
            if (_slots[i] == _slot) return true;
        }
        return false;
    }

    /// @dev The selectors of the functions of the contract whose artifact is at `_artifactPath`,
    /// computed from the signatures the compiler wrote down.
    function _selectorsIn(string memory _artifactPath)
        internal
        view
        returns (bytes4[] memory selectors_)
    {
        string memory artifact = vm.readFile(_artifactPath);
        string[] memory signatures = vm.parseJsonKeys(artifact, ".methodIdentifiers");
        selectors_ = new bytes4[](signatures.length);
        for (uint256 i; i < signatures.length; ++i) {
            selectors_[i] = bytes4(keccak256(bytes(signatures[i])));
        }
    }

    /// @dev The selectors of the functions of the contract deployed at `_contract`. Its artifact is
    /// looked up by its code, wherever the profile in use puts artifacts.
    function _selectorsOf(address _contract) internal view returns (bytes4[] memory) {
        return _selectorsIn(vm.getArtifactPathByDeployedCode(_contract.code));
    }

    function _has(bytes4[] memory _selectors, bytes4 _selector) internal pure returns (bool) {
        for (uint256 i; i < _selectors.length; ++i) {
            if (_selectors[i] == _selector) return true;
        }
        return false;
    }
}

// ---------------------------------------------------------------
// The kinds of bridged tokens
// ---------------------------------------------------------------

/// @dev `ForwarderKit` for the tokens of the ERC20Vault. What differs between a legacy token at
/// initializer version 1 and one at version 2 is left to `ForwarderERC20V1Kit` and
/// `ForwarderERC20V2Kit`.
abstract contract ForwarderERC20Kit is BridgedERC20BeaconTestBase, ForwarderKit {
    function setUpOnEthereum()
        internal
        virtual
        override(BridgedERC20BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC20BeaconTestBase.setUpOnEthereum();
    }

    function setUpOnTaiko()
        internal
        virtual
        override(BridgedERC20BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC20BeaconTestBase.setUpOnTaiko();
        _deployForwarder();
    }

    function _vault() internal view override returns (address) {
        return address(tVault);
    }

    function _newImpl(uint256 _version) internal override returns (address) {
        return address(new BridgedERC20V2_VersionedAs(address(tVault), _version));
    }

    function _upgradeVaultTo(address _impl) internal override {
        _upgradeVault(_impl);
    }

    function _newVaultImpl(address _bridgedTokenImpl) internal override returns (address) {
        return address(new ERC20Vault(address(resolver), address(0), _bridgedTokenImpl));
    }

    function _otherVault() internal view override returns (address) {
        return address(eVault);
    }

    function _canonicalAddress(uint256 _index) internal view override returns (address) {
        return address(_canonicalToken(_index));
    }

    function _deployLegacyToken(uint256 _index) internal override returns (address) {
        return _deployLegacyBridgedToken(_canonicalToken(_index), _newLegacyImpl());
    }

    /// @dev Alice ends up with 75 ether, Bob with 25 ether and an allowance of 10 ether from
    /// Alice, Carol with an allowance of 3 ether from Alice.
    function _bridgeInToken(uint256 _index) internal virtual override returns (address token_) {
        token_ = _bridgeIn(_canonicalToken(_index), Alice, Alice, 100 ether);

        vm.prank(Alice);
        assertTrue(IERC20(token_).transfer(Bob, 25 ether));
        vm.prank(Alice);
        IERC20(token_).approve(Bob, 10 ether);
        vm.prank(Alice);
        IERC20(token_).approve(Carol, 3 ether);
    }

    /// @dev Limited to what the plain `BridgedERC20` has as well.
    function _state(address _token) internal view virtual override returns (bytes memory) {
        BridgedERC20 token = BridgedERC20(_token);
        (address srcToken, uint256 srcChainId) = token.canonical();
        return bytes.concat(
            abi.encode(token.name(), token.symbol(), token.decimals(), srcToken, srcChainId),
            abi.encode(token.owner(), token.pendingOwner(), token.paused()),
            abi.encode(
                token.totalSupply(),
                token.balanceOf(Alice),
                token.balanceOf(Bob),
                token.balanceOf(Carol)
            ),
            abi.encode(token.allowance(Alice, Bob), token.allowance(Alice, Carol)),
            abi.encode(token.migratingAddress(), token.migratingInbound(), token.isMigratingOut())
        );
    }

    function _mintAndBurnThroughVault(address _token) internal override {
        BridgedERC20 token = BridgedERC20(_token);
        CanonicalERC20Token canonicalToken = CanonicalERC20Token(token.srcToken());
        uint256 supply = token.totalSupply();
        uint256 balance = token.balanceOf(Alice);
        uint256 released = canonicalToken.balanceOf(David);

        assertEq(_bridgeIn(canonicalToken, Alice, Alice, 5 ether), _token);
        assertEq(token.balanceOf(Alice), balance + 5 ether);

        _deliver(_sendToEthereum(_token, Alice, David, 2 ether));
        assertEq(canonicalToken.balanceOf(David), released + 2 ether);
        vm.chainId(taikoChainId);
        assertEq(token.balanceOf(Alice), balance + 3 ether);
        assertEq(token.totalSupply(), supply + 3 ether);
    }

    function _transferCall() internal view override returns (TokenCall memory) {
        return TokenCall(Alice, abi.encodeCall(IERC20.transfer, (Bob, 1 ether)));
    }

    function _calls(address _token) internal view override returns (TokenCall[] memory calls_) {
        calls_ = new TokenCall[](5);
        calls_[0] = _transferCall();
        calls_[1] = TokenCall(Alice, abi.encodeCall(IERC20.approve, (David, 1 ether)));
        calls_[2] = TokenCall(Emma, abi.encodeCall(IERC20.balanceOf, (Alice)));
        calls_[3] = TokenCall(address(tVault), abi.encodeCall(IBridgedERC20.mint, (Bob, 1 ether)));
        calls_[4] = TokenCall(_ownerSlot(_token), abi.encodeCall(EssentialContract.pause, ()));
    }

    function _fuzzedCall(
        address _token,
        uint256 _seed
    )
        internal
        view
        override
        returns (TokenCall memory call_)
    {
        address[4] memory actors = _actors();
        IERC20 token = IERC20(_token);
        call_.caller = actors[_seed % 4];
        address other = actors[(_seed >> 8) % 4];
        // One call in eight names the token itself, which no bridged token accepts as a recipient.
        address to = (_seed >> 16) % 8 == 7 ? _token : actors[(_seed >> 16) % 4];
        uint256 kind = (_seed >> 24) % 6;
        // Three calls in four are for an amount the caller can move, the others for any amount.
        bool affordable = (_seed >> 32) % 4 != 0;
        uint256 amount = _seed >> 40;

        if (kind == 0) {
            if (affordable) amount = bound(amount, 0, token.balanceOf(call_.caller));
            call_.data = abi.encodeCall(IERC20.transfer, (to, amount));
        } else if (kind == 1) {
            call_.data = abi.encodeCall(IERC20.approve, (other, amount));
        } else if (kind == 2) {
            if (affordable) {
                uint256 balance = token.balanceOf(other);
                uint256 allowance = token.allowance(other, call_.caller);
                amount = bound(amount, 0, balance < allowance ? balance : allowance);
            }
            call_.data = abi.encodeCall(IERC20.transferFrom, (other, to, amount));
        } else if (kind == 3) {
            amount = bound(amount, 0, 1000 ether);
            call_.data = abi.encodeCall(ERC20Upgradeable.increaseAllowance, (other, amount));
        } else if (kind == 4) {
            if (affordable) amount = bound(amount, 0, token.allowance(call_.caller, other));
            call_.data = abi.encodeCall(ERC20Upgradeable.decreaseAllowance, (other, amount));
        } else {
            // Not for a holder to call: only the vault and the owner of the token burn and mint.
            call_.data = (_seed >> 33) % 2 == 0
                ? abi.encodeCall(IBridgedERC20.burn, (amount))
                : abi.encodeCall(IBridgedERC20.mint, (to, amount));
        }
    }

    function _holdings(address _token) internal view override returns (bytes memory) {
        address[4] memory actors = _actors();
        IERC20 token = IERC20(_token);
        uint256[4] memory balances;
        uint256[4][4] memory allowances;
        for (uint256 i; i < 4; ++i) {
            balances[i] = token.balanceOf(actors[i]);
            for (uint256 j; j < 4; ++j) {
                allowances[i][j] = token.allowance(actors[i], actors[j]);
            }
        }
        return abi.encode(token.totalSupply(), balances, allowances);
    }

    function _interfaceIds() internal pure override returns (bytes4[] memory ids_) {
        ids_ = new bytes4[](5);
        ids_[0] = type(IERC165).interfaceId;
        ids_[1] = type(IERC20).interfaceId;
        ids_[2] = type(IBridgedERC20).interfaceId;
        ids_[3] = type(IBridgedERC20Initializable).interfaceId;
        ids_[4] = type(IBridgedERC20Migratable).interfaceId;
    }

    function _canonicalToken(uint256 _index) internal view returns (CanonicalERC20Token) {
        return _index == 0 ? eTokenA : _index == 1 ? eTokenB : eTokenC;
    }
}

/// @dev A legacy ERC20 at initializer version 1: it runs the plain `BridgedERC20`, which has no
/// EIP-712 domain, and moves to the forwarder with `upgradeToAndCall(forwarder, init2())`.
abstract contract ForwarderERC20V1Kit is ForwarderERC20Kit {
    function _newLegacyImpl() internal override returns (address) {
        return address(new BridgedERC20(address(tVault)));
    }

    function _migrateAs(
        address _caller,
        address _token,
        address _forwarder
    )
        internal
        override
    {
        vm.prank(_caller);
        BridgedERC20(_token).upgradeToAndCall(_forwarder, abi.encodeCall(BridgedERC20V2.init2, ()));
    }

    /// @dev `init2()` writes OZ `Initializable._initialized` (slot 0) and the four slots of OZ
    /// `EIP712Upgradeable` (see `BridgedERC20V2_Layout.sol`). The names used here fit in one slot.
    function _migrationWrites() internal pure override returns (bytes32[] memory slots_) {
        slots_ = new bytes32[](5);
        slots_[0] = bytes32(0);
        for (uint256 i; i < 4; ++i) {
            slots_[1 + i] = bytes32(351 + i);
        }
    }

    function _initializedVersionOnceMigrated() internal pure override returns (uint8) {
        return 2;
    }
}

/// @dev A legacy ERC20 at initializer version 2: it runs `BridgedERC20V2` and moves to the
/// forwarder with `upgradeTo(forwarder)`. Being a `BridgedERC20V2` from the start, it has an
/// EIP-712 domain and permit nonces before it moves.
abstract contract ForwarderERC20V2Kit is ForwarderERC20Kit {
    function _newLegacyImpl() internal override returns (address) {
        return address(new BridgedERC20V2(address(tVault)));
    }

    function _migrateAs(
        address _caller,
        address _token,
        address _forwarder
    )
        internal
        override
    {
        vm.prank(_caller);
        BridgedERC20V2(_token).upgradeTo(_forwarder);
    }

    function _migrationWrites() internal pure override returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    function _initializedVersionOnceMigrated() internal pure override returns (uint8) {
        return 2;
    }

    /// @dev On top of the balances and allowances, David gets an allowance of 4 ether from Alice
    /// through a permit, which uses the first permit nonce of Alice.
    function _bridgeInToken(uint256 _index) internal virtual override returns (address token_) {
        token_ = super._bridgeInToken(_index);
        BridgedERC20V2 token = BridgedERC20V2(token_);

        uint256 deadline = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signPermit(
            AlicePK, token.DOMAIN_SEPARATOR(), David, 4 ether, token.nonces(Alice), deadline
        );
        token.permit(Alice, David, 4 ether, deadline, v, r, s);
    }

    function _state(address _token) internal view virtual override returns (bytes memory) {
        BridgedERC20V2 token = BridgedERC20V2(_token);
        return bytes.concat(
            super._state(_token),
            abi.encode(
                token.nonces(Alice),
                token.DOMAIN_SEPARATOR(),
                token.allowance(Alice, David),
                _initializedVersion(_token)
            )
        );
    }
}

/// @dev `ForwarderKit` for the tokens of the ERC721Vault. A legacy ERC721 moves to the forwarder
/// with `upgradeTo(forwarder)`.
abstract contract ForwarderERC721Kit is BridgedERC721BeaconTestBase, ForwarderKit {
    /// @dev The next token id `_mintAndBurnThroughVault` bridges, apart from the ids the tests use.
    uint256 private nextTokenId = 1000;

    function setUpOnEthereum()
        internal
        virtual
        override(BridgedERC721BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC721BeaconTestBase.setUpOnEthereum();
    }

    function setUpOnTaiko()
        internal
        virtual
        override(BridgedERC721BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC721BeaconTestBase.setUpOnTaiko();
        _deployForwarder();
    }

    function _vault() internal view override returns (address) {
        return address(tVault);
    }

    function _newImpl(uint256 _version) internal override returns (address) {
        return address(new BridgedERC721_VersionedAs(address(tVault), _version));
    }

    function _upgradeVaultTo(address _impl) internal override {
        _upgradeVault(_impl);
    }

    function _newVaultImpl(address _bridgedTokenImpl) internal override returns (address) {
        return address(new ERC721Vault(address(resolver), _bridgedTokenImpl));
    }

    function _otherVault() internal view override returns (address) {
        return address(eVault);
    }

    function _canonicalAddress(uint256 _index) internal view override returns (address) {
        return address(_canonicalToken(_index));
    }

    function _newLegacyImpl() internal override returns (address) {
        return address(new BridgedERC721(address(tVault)));
    }

    function _deployLegacyToken(uint256 _index) internal override returns (address) {
        return _deployLegacyBridgedToken(_canonicalToken(_index), _newLegacyImpl());
    }

    /// @dev Alice ends up with the token ids 1 and 2, Bob with 3. Carol is approved for 1 and is
    /// an operator of Bob.
    function _bridgeInToken(uint256 _index) internal override returns (address token_) {
        uint256[] memory tokenIds = new uint256[](3);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        tokenIds[2] = 3;
        token_ = _bridgeIn(_canonicalToken(_index), Alice, Alice, tokenIds);
        IERC721 token = IERC721(token_);

        vm.prank(Alice);
        token.transferFrom(Alice, Bob, 3);
        vm.prank(Alice);
        token.approve(Carol, 1);
        vm.prank(Bob);
        token.setApprovalForAll(Carol, true);
    }

    function _migrateAs(
        address _caller,
        address _token,
        address _forwarder
    )
        internal
        override
    {
        vm.prank(_caller);
        BridgedERC721(_token).upgradeTo(_forwarder);
    }

    function _migrationWrites() internal pure override returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    function _initializedVersionOnceMigrated() internal pure override returns (uint8) {
        return 1;
    }

    function _state(address _token) internal view override returns (bytes memory) {
        BridgedERC721 token = BridgedERC721(_token);
        (address srcToken, uint256 srcChainId) = token.canonical();
        return bytes.concat(
            abi.encode(token.name(), token.symbol(), token.tokenURI(1), srcToken, srcChainId),
            abi.encode(token.owner(), token.pendingOwner(), token.paused()),
            abi.encode(token.ownerOf(1), token.ownerOf(2), token.ownerOf(3)),
            abi.encode(token.balanceOf(Alice), token.balanceOf(Bob), token.balanceOf(Carol)),
            abi.encode(
                token.getApproved(1),
                token.getApproved(3),
                token.isApprovedForAll(Alice, Carol),
                token.isApprovedForAll(Bob, Carol),
                _initializedVersion(_token)
            )
        );
    }

    function _mintAndBurnThroughVault(address _token) internal override {
        BridgedERC721 token = BridgedERC721(_token);
        CanonicalERC721Token canonicalToken = CanonicalERC721Token(token.srcToken());
        uint256 tokenId = nextTokenId++;

        assertEq(_bridgeIn(canonicalToken, Alice, Alice, tokenId), _token);
        assertEq(token.ownerOf(tokenId), Alice);
        assertEq(canonicalToken.ownerOf(tokenId), address(eVault));

        _deliver(_sendToEthereum(_token, Alice, David, tokenId));
        assertEq(canonicalToken.ownerOf(tokenId), David);
        vm.chainId(taikoChainId);
        vm.expectRevert("ERC721: invalid token ID");
        token.ownerOf(tokenId);
    }

    function _transferCall() internal view override returns (TokenCall memory) {
        return TokenCall(Alice, abi.encodeCall(IERC721.transferFrom, (Alice, Bob, 2)));
    }

    function _calls(address _token) internal view override returns (TokenCall[] memory calls_) {
        calls_ = new TokenCall[](5);
        calls_[0] = _transferCall();
        calls_[1] = TokenCall(Alice, abi.encodeCall(IERC721.setApprovalForAll, (David, true)));
        calls_[2] = TokenCall(Emma, abi.encodeCall(IERC721.ownerOf, (1)));
        calls_[3] = TokenCall(address(tVault), abi.encodeCall(IBridgedERC721.mint, (Bob, 77)));
        calls_[4] = TokenCall(_ownerSlot(_token), abi.encodeCall(EssentialContract.pause, ()));
    }

    function _fuzzedCall(
        address _token,
        uint256 _seed
    )
        internal
        view
        override
        returns (TokenCall memory call_)
    {
        address[4] memory actors = _actors();
        call_.caller = actors[_seed % 4];
        address from = actors[(_seed >> 8) % 4];
        // One call in eight names the token itself, which no bridged token accepts as a recipient.
        address to = (_seed >> 16) % 8 == 7 ? _token : actors[(_seed >> 16) % 4];
        // The token id 4 does not exist.
        uint256 tokenId = 1 + (_seed >> 24) % 4;
        uint256 kind = (_seed >> 32) % 6;
        // Three calls in four are made by the owner of the token id, the others by anybody.
        if ((_seed >> 40) % 4 != 0 && tokenId != 4) {
            from = IERC721(_token).ownerOf(tokenId);
            call_.caller = from;
        }

        // Approvals are given to one of the four.
        address approved = actors[(_seed >> 16) % 4];

        if (kind == 0) {
            call_.data = abi.encodeCall(IERC721.transferFrom, (from, to, tokenId));
        } else if (kind == 1) {
            call_.data = abi.encodeCall(IERC721.approve, (approved, tokenId));
        } else if (kind == 2) {
            call_.data =
                abi.encodeCall(IERC721.setApprovalForAll, (approved, (_seed >> 48) % 2 == 0));
        } else if (kind == 3) {
            call_.data = abi.encodeWithSignature(
                "safeTransferFrom(address,address,uint256)", from, to, tokenId
            );
        } else if (kind == 4) {
            call_.data = abi.encodeWithSignature(
                "safeTransferFrom(address,address,uint256,bytes)", from, to, tokenId, "data"
            );
        } else {
            // Not for a holder to call: only the vault burns and mints.
            call_.data = (_seed >> 48) % 2 == 0
                ? abi.encodeCall(IBridgedERC721.burn, (tokenId))
                : abi.encodeCall(IBridgedERC721.mint, (to, tokenId + 10));
        }
    }

    function _holdings(address _token) internal view override returns (bytes memory) {
        address[4] memory actors = _actors();
        IERC721 token = IERC721(_token);
        address[3] memory owners;
        address[3] memory approved;
        uint256[4] memory balances;
        bool[4][4] memory operators;
        for (uint256 i; i < 3; ++i) {
            owners[i] = token.ownerOf(i + 1);
            approved[i] = token.getApproved(i + 1);
        }
        for (uint256 i; i < 4; ++i) {
            balances[i] = token.balanceOf(actors[i]);
            for (uint256 j; j < 4; ++j) {
                operators[i][j] = token.isApprovedForAll(actors[i], actors[j]);
            }
        }
        return abi.encode(owners, approved, balances, operators);
    }

    function _interfaceIds() internal pure override returns (bytes4[] memory ids_) {
        ids_ = new bytes4[](4);
        ids_[0] = type(IERC165).interfaceId;
        ids_[1] = type(IERC721).interfaceId;
        ids_[2] = type(IBridgedERC721).interfaceId;
        ids_[3] = type(IBridgedERC721Initializable).interfaceId;
    }

    function _canonicalToken(uint256 _index) internal view returns (CanonicalERC721Token) {
        return _index == 0 ? eNftA : _index == 1 ? eNftB : eNftC;
    }
}

/// @dev `ForwarderKit` for the tokens of the ERC1155Vault. A legacy ERC1155 moves to the forwarder
/// with `upgradeTo(forwarder)`.
abstract contract ForwarderERC1155Kit is BridgedERC1155BeaconTestBase, ForwarderKit {
    function setUpOnEthereum()
        internal
        virtual
        override(BridgedERC1155BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC1155BeaconTestBase.setUpOnEthereum();
    }

    function setUpOnTaiko()
        internal
        virtual
        override(BridgedERC1155BeaconTestBase, BridgedTokenBeaconTestBase)
    {
        BridgedERC1155BeaconTestBase.setUpOnTaiko();
        _deployForwarder();
    }

    function _vault() internal view override returns (address) {
        return address(tVault);
    }

    function _newImpl(uint256 _version) internal override returns (address) {
        return address(new BridgedERC1155_VersionedAs(address(tVault), _version));
    }

    function _upgradeVaultTo(address _impl) internal override {
        _upgradeVault(_impl);
    }

    function _newVaultImpl(address _bridgedTokenImpl) internal override returns (address) {
        return address(new ERC1155Vault(address(resolver), _bridgedTokenImpl));
    }

    function _otherVault() internal view override returns (address) {
        return address(eVault);
    }

    function _canonicalAddress(uint256 _index) internal view override returns (address) {
        return address(_canonicalToken(_index));
    }

    function _newLegacyImpl() internal override returns (address) {
        return address(new BridgedERC1155(address(tVault)));
    }

    function _deployLegacyToken(uint256 _index) internal override returns (address) {
        return _deployLegacyBridgedToken(_canonicalToken(_index), _newLegacyImpl());
    }

    /// @dev Alice ends up with 70 of the token id 1 and 50 of the token id 2, Bob with 30 of the
    /// token id 1. Carol is an operator of Alice.
    function _bridgeInToken(uint256 _index) internal override returns (address token_) {
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 100;
        amounts[1] = 50;
        token_ = _bridgeIn(_canonicalToken(_index), Alice, Alice, tokenIds, amounts);
        IERC1155 token = IERC1155(token_);

        vm.prank(Alice);
        token.safeTransferFrom(Alice, Bob, 1, 30, "");
        vm.prank(Alice);
        token.setApprovalForAll(Carol, true);
    }

    function _migrateAs(
        address _caller,
        address _token,
        address _forwarder
    )
        internal
        override
    {
        vm.prank(_caller);
        BridgedERC1155(_token).upgradeTo(_forwarder);
    }

    function _migrationWrites() internal pure override returns (bytes32[] memory) {
        return new bytes32[](0);
    }

    function _initializedVersionOnceMigrated() internal pure override returns (uint8) {
        return 1;
    }

    function _state(address _token) internal view override returns (bytes memory) {
        BridgedERC1155 token = BridgedERC1155(_token);
        (address srcToken, uint256 srcChainId) = token.canonical();
        return bytes.concat(
            abi.encode(token.name(), token.symbol(), token.uri(1), srcToken, srcChainId),
            abi.encode(token.owner(), token.pendingOwner(), token.paused()),
            abi.encode(
                token.balanceOf(Alice, 1),
                token.balanceOf(Alice, 2),
                token.balanceOf(Bob, 1),
                token.balanceOf(Bob, 2)
            ),
            abi.encode(
                token.isApprovedForAll(Alice, Carol),
                token.isApprovedForAll(Bob, Carol),
                _initializedVersion(_token)
            )
        );
    }

    function _mintAndBurnThroughVault(address _token) internal override {
        BridgedERC1155 token = BridgedERC1155(_token);
        CanonicalERC1155Token canonicalToken = CanonicalERC1155Token(token.srcToken());
        uint256 balance = token.balanceOf(Alice, 1);
        uint256 released = canonicalToken.balanceOf(David, 1);

        assertEq(_bridgeIn(canonicalToken, Alice, Alice, 1, 5), _token);
        assertEq(token.balanceOf(Alice, 1), balance + 5);

        _deliver(_sendToEthereum(_token, Alice, David, 1, 2));
        assertEq(canonicalToken.balanceOf(David, 1), released + 2);
        vm.chainId(taikoChainId);
        assertEq(token.balanceOf(Alice, 1), balance + 3);
        assertEq(token.balanceOf(address(tVault), 1), 0);
    }

    function _transferCall() internal view override returns (TokenCall memory) {
        return TokenCall(Alice, abi.encodeCall(IERC1155.safeTransferFrom, (Alice, Bob, 1, 1, "")));
    }

    function _calls(address _token) internal view override returns (TokenCall[] memory calls_) {
        calls_ = new TokenCall[](5);
        calls_[0] = _transferCall();
        calls_[1] = TokenCall(Alice, abi.encodeCall(IERC1155.setApprovalForAll, (David, true)));
        calls_[2] = TokenCall(Emma, abi.encodeCall(IERC1155.balanceOf, (Alice, 1)));
        calls_[3] = TokenCall(
            address(tVault),
            abi.encodeCall(IBridgedERC1155.mintBatch, (Bob, _toArray(1), _toArray(1)))
        );
        calls_[4] = TokenCall(_ownerSlot(_token), abi.encodeCall(EssentialContract.pause, ()));
    }

    function _fuzzedCall(
        address _token,
        uint256 _seed
    )
        internal
        view
        override
        returns (TokenCall memory call_)
    {
        address[4] memory actors = _actors();
        IERC1155 token = IERC1155(_token);
        call_.caller = actors[_seed % 4];
        address from = actors[(_seed >> 8) % 4];
        // One call in eight names the token itself, which no bridged token accepts as a recipient.
        address to = (_seed >> 16) % 8 == 7 ? _token : actors[(_seed >> 16) % 4];
        // Nobody holds the token id 3.
        uint256 tokenId = 1 + (_seed >> 24) % 3;
        uint256 kind = (_seed >> 32) % 4;
        uint256 amount = _seed >> 48;
        // Three calls in four are made by a holder for an amount it holds, the others by anybody
        // for any amount.
        bool affordable = (_seed >> 40) % 4 != 0;
        if (affordable) from = call_.caller;

        if (kind == 0) {
            if (affordable) amount = bound(amount, 0, token.balanceOf(from, tokenId));
            call_.data = abi.encodeCall(IERC1155.safeTransferFrom, (from, to, tokenId, amount, ""));
        } else if (kind == 1) {
            // Approvals are given to one of the four.
            call_.data = abi.encodeCall(
                IERC1155.setApprovalForAll, (actors[(_seed >> 16) % 4], (_seed >> 41) % 2 == 0)
            );
        } else if (kind == 2) {
            uint256[] memory tokenIds = new uint256[](2);
            tokenIds[0] = 1;
            tokenIds[1] = 2;
            uint256[] memory amounts = new uint256[](2);
            amounts[0] = affordable ? bound(amount, 0, token.balanceOf(from, 1)) : amount;
            amounts[1] = affordable ? bound(amount >> 8, 0, token.balanceOf(from, 2)) : amount >> 8;
            call_.data =
                abi.encodeCall(IERC1155.safeBatchTransferFrom, (from, to, tokenIds, amounts, ""));
        } else {
            // Not for a holder to call: only the vault burns and mints.
            call_.data = (_seed >> 41) % 2 == 0
                ? abi.encodeCall(IBridgedERC1155.burn, (tokenId, amount))
                : abi.encodeCall(
                    IBridgedERC1155.mintBatch, (to, _toArray(tokenId), _toArray(amount))
                );
        }
    }

    function _holdings(address _token) internal view override returns (bytes memory) {
        address[4] memory actors = _actors();
        IERC1155 token = IERC1155(_token);
        uint256[3][4] memory balances;
        bool[4][4] memory operators;
        for (uint256 i; i < 4; ++i) {
            for (uint256 j; j < 3; ++j) {
                balances[i][j] = token.balanceOf(actors[i], j + 1);
            }
            for (uint256 j; j < 4; ++j) {
                operators[i][j] = token.isApprovedForAll(actors[i], actors[j]);
            }
        }
        return abi.encode(balances, operators);
    }

    function _interfaceIds() internal pure override returns (bytes4[] memory ids_) {
        ids_ = new bytes4[](4);
        ids_[0] = type(IERC165).interfaceId;
        ids_[1] = type(IERC1155).interfaceId;
        ids_[2] = type(IBridgedERC1155).interfaceId;
        ids_[3] = type(IBridgedERC1155Initializable).interfaceId;
    }

    function _canonicalToken(uint256 _index) internal view returns (CanonicalERC1155Token) {
        return _index == 0 ? eNftA : _index == 1 ? eNftB : eNftC;
    }
}
