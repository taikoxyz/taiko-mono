// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BridgedTokenBeaconTestBase, IVersioned } from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20Kit,
    ForwarderERC20V1Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit,
    TokenCall
} from "./BridgedTokenForwarder.h.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

/// @dev What the invariant fuzzer calls: it has one function, which hands a step over to the test
/// contract that knows the tokens.
contract ForwardedTokenFuzzer {
    ForwarderDifferentialTests private immutable _tests;

    constructor(ForwarderDifferentialTests _suite) {
        _tests = _suite;
    }

    function step(
        uint256 _choice,
        uint256 _seed,
        address _caller,
        address _target,
        bytes calldata _data
    )
        external
    {
        _tests.step(_choice, _seed, _caller, _target, _data);
    }
}

/// @dev Compares a forwarded token with the two tokens it has to be indistinguishable from, under
/// fuzzed sequences of calls: a beacon proxy token of the same vault, which is what the forwarder
/// makes a legacy token behave like, and a legacy token that did not move, which is what the
/// token was.
/// @dev The three tokens are deployed once, in `setUp`, with the same holdings: `forwarded` for
/// the canonical token number 0, `viaBeacon` for number 1, `legacy` for number 2.
/// @dev The tests are written once, against what the kinds of bridged tokens have in common, and
/// run for each kind by the contracts at the end of this file.
abstract contract ForwarderDifferentialTests is ForwarderKit {
    address internal forwarded;
    address internal viaBeacon;
    address internal legacy;

    /// @dev The first rule a step of the invariant run broke, if any. A step records it instead of
    /// asserting, because a step that reverts is one the fuzzer throws away.
    string internal violation;

    /// @dev The version of the bridged token implementation the vault was last upgraded to by a
    /// step, zero before the first upgrade.
    uint256 internal vaultVersion;

    bytes32 private _forwarderCodehash;

    /// @dev Called at the end of `setUp` by the contracts that run these tests.
    function _setUpTokens() internal {
        forwarded = _deployForwardedToken(0);
        viaBeacon = _bridgeInToken(1);
        _assertIsBeaconProxyOf(viaBeacon, _vault());
        legacy = _deployLegacyToken(2);
        assertEq(_bridgeInToken(2), legacy);
        assertEq(_holdings(forwarded), _holdings(viaBeacon));
        assertEq(_holdings(forwarded), _holdings(legacy));

        _forwarderCodehash = address(forwarder).codehash;
        targetContract(address(new ForwardedTokenFuzzer(this)));
        // The fuzzer takes the senders of its calls from the addresses it has seen, those of the
        // contracts deployed here among them, and with the gas price of foundry.toml it leaves
        // each sender with ether, whatever the call does: sent by the forwarder, a step would
        // leave the forwarder with ether no call gave it. Who sends a step does not matter, its
        // caller is an argument, so one account outside the system sends them all.
        targetSender(makeAddr("sender of steps"));
    }

    // ---------------------------------------------------------------
    // Fuzzed sequences
    // ---------------------------------------------------------------

    /// @dev Transfers and approvals, valid or not, made to both tokens by the same callers: every
    /// one succeeds or reverts on both, with the same return or revert data and the same events,
    /// and leaves both with the same holdings and approvals. Somewhere along the sequence the
    /// vault may be upgraded, which switches both.
    function testFuzz_fallback_BehavesAsBeaconProxyToken(
        uint256[16] memory _seeds,
        uint256 _upgradeAt
    )
        public
    {
        // In one sequence out of three the vault is not upgraded.
        _upgradeAt = bound(_upgradeAt, 0, _seeds.length + _seeds.length / 2);

        for (uint256 i; i < _seeds.length; ++i) {
            if (i == _upgradeAt) {
                _upgradeVaultTo(_newImpl(7));
                assertEq(IVersioned(forwarded).version(), 7);
                assertEq(IVersioned(viaBeacon).version(), 7);
            }
            _assertSameOutcome(
                forwarded,
                _fuzzedCall(forwarded, _seeds[i]),
                viaBeacon,
                _fuzzedCall(viaBeacon, _seeds[i])
            );
            assertEq(_holdings(forwarded), _holdings(viaBeacon), "different holdings");
        }
        _assertIsForwardedBy(forwarded, forwarder);
    }

    /// @dev Moving to the forwarder changes nothing for the holders: the same sequence has the
    /// same outcomes on a token that moved as on a legacy token that still runs the
    /// implementation of its own.
    function testFuzz_fallback_BehavesAsLegacyTokenThatDidNotMove(uint256[16] memory _seeds)
        public
    {
        for (uint256 i; i < _seeds.length; ++i) {
            _assertSameOutcome(
                forwarded, _fuzzedCall(forwarded, _seeds[i]), legacy, _fuzzedCall(legacy, _seeds[i])
            );
            assertEq(_holdings(forwarded), _holdings(legacy), "different holdings");
        }
    }

    /// @dev The same, for a token that moves in the middle of the sequence: what it did before
    /// the move and what it does after are what the token that stayed does.
    function testFuzz_upgradeTo_ChangesNothingForHoldersOfTokenThatMoves(
        uint256[16] memory _seeds,
        uint256 _moveAt
    )
        public
    {
        // The token that moves here is the one `setUp` left a legacy token; the one it is
        // compared with is brought back to a legacy implementation first.
        address moving = legacy;
        address staying = forwarded;
        address legacyImpl = _implementationSlot(moving);
        vm.prank(deployer);
        UUPSUpgradeable(staying).upgradeTo(legacyImpl);
        _moveAt = bound(_moveAt, 0, _seeds.length - 1);

        for (uint256 i; i < _seeds.length; ++i) {
            if (i == _moveAt) {
                _migrateAs(deployer, moving, address(forwarder));
                _assertIsForwardedBy(moving, forwarder);
            }
            _assertSameOutcome(
                moving, _fuzzedCall(moving, _seeds[i]), staying, _fuzzedCall(staying, _seeds[i])
            );
            assertEq(_holdings(moving), _holdings(staying), "different holdings");
        }
    }

    // ---------------------------------------------------------------
    // Invariant run
    // ---------------------------------------------------------------

    /// @dev One step of the invariant run, chosen by `_choice`: most of the time the same call of
    /// a holder to the forwarded token and to the beacon proxy token; sometimes an attempt of
    /// somebody who is not the owner to upgrade the forwarded token, a direct call to the
    /// forwarder, an upgrade of the vault, or a round trip through the vault and the bridges.
    function step(
        uint256 _choice,
        uint256 _seed,
        address _caller,
        address _target,
        bytes calldata _data
    )
        external
    {
        // A step that reverted half way may have left the chain id of the other chain behind.
        vm.chainId(taikoChainId);
        uint256 choice = _choice % 16;

        if (choice == 0) {
            vaultVersion = 1 + _seed % 1000;
            _upgradeVaultTo(_newImpl(vaultVersion));
        } else if (choice == 1) {
            _mintAndBurnThroughVault(forwarded);
            _mintAndBurnThroughVault(viaBeacon);
        } else if (choice < 4) {
            _tryToUpgrade(_caller, _target, _data);
        } else if (choice < 6) {
            _callForwarder(_caller, _data, _seed);
        } else if (!_hasSameOutcome(
                forwarded, _fuzzedCall(forwarded, _seed), viaBeacon, _fuzzedCall(viaBeacon, _seed)
            )) {
            _record("a call had another outcome on the forwarded token");
        }
    }

    /// @dev Whatever holders, strangers and the owner of the vault do, in whatever order: the
    /// forwarded token stays behind its forwarder and with its owner, it holds what the beacon
    /// proxy token holds, both run the implementation the vault names, and the forwarder holds
    /// nothing.
    /// @dev How long the fuzzer goes on is set on each of the contracts that run this, at the end
    /// of this file: forge does not read the configuration of a function a contract inherits.
    function invariant_ForwardedTokenStaysBehindForwarderAndMatchesBeaconProxyToken() public view {
        assertEq(violation, "", "a step broke a rule");

        assertEq(_implementationSlot(forwarded), address(forwarder), "implementation changed");
        assertEq(vm.load(forwarded, BEACON_SLOT), bytes32(0), "beacon slot set");
        assertEq(vm.load(forwarded, ADMIN_SLOT), bytes32(0), "admin slot set");
        assertEq(_ownerSlot(forwarded), deployer, "owner changed");

        assertEq(_holdings(forwarded), _holdings(viaBeacon), "different holdings");
        if (vaultVersion != 0) {
            assertEq(IVersioned(forwarded).version(), vaultVersion, "forwarded token lags");
            assertEq(IVersioned(viaBeacon).version(), vaultVersion, "beacon proxy token lags");
        }

        // The slots a bridged token and a proxy keep their state in are empty in the forwarder.
        bytes32[8] memory slots = [
            bytes32(0),
            bytes32(uint256(1)),
            OWNER_SLOT,
            bytes32(uint256(101)),
            bytes32(uint256(201)),
            IMPLEMENTATION_SLOT,
            BEACON_SLOT,
            ADMIN_SLOT
        ];
        for (uint256 i; i < slots.length; ++i) {
            assertEq(vm.load(address(forwarder), slots[i]), bytes32(0), "forwarder holds state");
        }
        assertEq(address(forwarder).balance, 0, "forwarder holds ether");
        assertEq(address(forwarder).codehash, _forwarderCodehash, "forwarder code changed");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev `_caller`, who is not the owner of the forwarded token, tries to upgrade it to
    /// `_target`, with `_data` if there is an odd number of bytes of it.
    function _tryToUpgrade(address _caller, address _target, bytes calldata _data) private {
        if (_caller == deployer || _isForgeAddress(_caller)) return;

        bytes memory upgrade = _data.length % 2 == 0
            ? abi.encodeCall(UUPSUpgradeable.upgradeTo, (_target))
            : abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (_target, _data));
        (bool success,) = _perform(forwarded, TokenCall(_caller, upgrade));
        if (success) _record("somebody who is not its owner upgraded the forwarded token");
    }

    /// @dev `_caller` calls the forwarder itself with `_data` and some ether.
    function _callForwarder(address _caller, bytes calldata _data, uint256 _value) private {
        if (_caller == address(forwarder) || _isForgeAddress(_caller)) return;

        // The caller may be anybody, a vault or a bridge included: the ether is added to what
        // it has.
        _value = bound(_value, 0, 1 ether);
        vm.deal(_caller, _caller.balance + _value);
        vm.prank(_caller);
        (bool success,) = address(forwarder).call{ value: _value }(_data);
        if (success && _value != 0) _record("the forwarder took ether");
    }

    function _record(string memory _violation) private {
        if (bytes(violation).length == 0) violation = _violation;
    }

    /// @dev The cheatcode address and the console address, which no test should call as.
    function _isForgeAddress(address _account) private pure returns (bool) {
        return _account == address(vm) || _account == 0x000000000000000000636F6e736F6c652e6c6f67;
    }
}

/// @dev `ForwarderDifferentialTests` for a legacy ERC20 at initializer version 1: the legacy token
/// it is compared with runs the plain `BridgedERC20`.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 100
contract TestBridgedTokenForwarder_differential_ERC20V1 is
    ForwarderERC20V1Kit,
    ForwarderDifferentialTests
{
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }

    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderDifferentialTests` for a legacy ERC20 at initializer version 2.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 100
contract TestBridgedTokenForwarder_differential_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderDifferentialTests
{
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }

    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderDifferentialTests` for a legacy ERC721.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 100
contract TestBridgedTokenForwarder_differential_ERC721 is
    ForwarderERC721Kit,
    ForwarderDifferentialTests
{
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }

    function setUpOnEthereum() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderDifferentialTests` for a legacy ERC1155.
/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 100
contract TestBridgedTokenForwarder_differential_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderDifferentialTests
{
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }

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
