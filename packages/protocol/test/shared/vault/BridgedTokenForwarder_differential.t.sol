// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { EssentialContract, IVersioned, Vm } from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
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

/// @dev Compares a forwarded token with the two tokens it has to be indistinguishable from, under
/// fuzzed sequences of calls: a beacon proxy token of the same vault, which is what the forwarder
/// makes a legacy token behave like, and a legacy token that did not move, which is what the
/// token was. It also compares the token with itself, function by function of the implementation:
/// behind the forwarder, and running the implementation the vault names without it.
/// @dev The three tokens are deployed once, in `setUp`, with the same holdings: `forwarded` for
/// the canonical token number 0, `viaBeacon` for number 1, `legacy` for number 2.
/// @dev The tests are written once, against what the kinds of bridged tokens have in common, and
/// run for each kind by the contracts at the end of this file.
abstract contract ForwarderDifferentialTests is ForwarderKit {
    address internal forwarded;
    address internal viaBeacon;
    address internal legacy;

    /// @dev The selectors of the functions of the implementation the vault names, less the three
    /// that are not the same behind a forwarder by design: `upgradeTo` and `upgradeToAndCall`,
    /// which the forwarder answers itself, and `impl()`, which tells what the token delegates to.
    bytes4[] internal comparable;

    /// @dev What a call did: whether it succeeded, what it returned or reverted with, what was
    /// emitted, and what was written to the storage of which contract.
    struct Outcome {
        bool success;
        bytes returnData;
        bytes32 logs;
        bytes32 writes;
        uint256 writeCount;
    }

    /// @dev Called at the end of `setUp` by the contracts that run these tests.
    function _setUpTokens() internal {
        forwarded = _deployForwardedToken(0);
        viaBeacon = _bridgeInToken(1);
        _assertIsBeaconProxyOf(viaBeacon, _vault());
        legacy = _deployLegacyToken(2);
        assertEq(_bridgeInToken(2), legacy);
        assertEq(_holdings(forwarded), _holdings(viaBeacon));
        assertEq(_holdings(forwarded), _holdings(legacy));

        bytes4[] memory selectors = _selectorsOf(IBeacon(_vault()).implementation());
        for (uint256 i; i < selectors.length; ++i) {
            if (!_differsByDesign(selectors[i])) comparable.push(selectors[i]);
        }
        assertEq(comparable.length + 3, selectors.length, "not the artifact of an implementation");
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

    /// @dev Moving to the forwarder changes nothing for the holders: whenever in the sequence a
    /// token moves, what it did before the move and what it does after are what a legacy token
    /// that stayed does.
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
    // The same token, with and without the forwarder
    // ---------------------------------------------------------------

    /// @dev Every function of the implementation the vault names, called without arguments by a
    /// holder, by the vault, by the owner of the token and by a stranger: behind the forwarder,
    /// the token does what it does when it runs that implementation directly. The functions are
    /// those the compiler wrote down for the implementation, so one added later is covered.
    function test_fallback_RunsEveryFunctionAsTokenWithoutForwarderDoes() public {
        // The list is that of the implementation: it has what every bridged token has.
        bytes4[] memory selectors = comparable;
        assertTrue(_has(selectors, OwnableUpgradeable.owner.selector));
        assertTrue(_has(selectors, EssentialContract.pause.selector));
        assertTrue(_has(selectors, UUPSUpgradeable.proxiableUUID.selector));
        assertTrue(_has(selectors, bytes4(_transferCall().data)));
        assertFalse(_has(selectors, IVersioned.version.selector));

        address[4] memory callers = [Alice, _vault(), deployer, Emma];
        uint256 succeeded;
        for (uint256 i; i < selectors.length; ++i) {
            for (uint256 j; j < callers.length; ++j) {
                TokenCall memory call = TokenCall(callers[j], abi.encodePacked(selectors[i]));
                if (_assertSameWithAndWithoutForwarder(call).success) ++succeeded;
            }
        }
        // Not every call was refused: the views without arguments answer whoever asks.
        assertGt(succeeded, selectors.length);

        // Calls of every sort that change the token: both ways they succeed, and write the same.
        TokenCall[] memory calls = _calls(forwarded);
        for (uint256 i; i < calls.length; ++i) {
            Outcome memory outcome = _assertSameWithAndWithoutForwarder(calls[i]);
            assertTrue(outcome.success, "call reverted");
            // All but the view write to the token.
            if (i != 2) assertGt(outcome.writeCount, 0, "nothing written");
        }
    }

    /// @dev The same for one function at a time, with arguments made of the words a token is
    /// likely to be given: holders, the vault, the owner, small numbers, amounts and offsets.
    function testFuzz_fallback_RunsFunctionAsTokenWithoutForwarderDoes(
        uint256 _function,
        uint256 _caller,
        uint256[8] memory _words
    )
        public
    {
        address[8] memory callers =
            [Alice, Bob, Carol, David, Emma, _vault(), deployer, _otherVault()];
        bytes memory data = abi.encodePacked(comparable[_function % comparable.length]);
        for (uint256 i; i < _words.length; ++i) {
            data = bytes.concat(data, _argument(_words[i]));
        }

        _assertSameWithAndWithoutForwarder(TokenCall(callers[_caller % callers.length], data));
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _differsByDesign(bytes4 _selector) private pure returns (bool) {
        return _selector == UUPSUpgradeable.upgradeTo.selector
            || _selector == UUPSUpgradeable.upgradeToAndCall.selector
            || _selector == EssentialContract.impl.selector;
    }

    /// @dev Makes `_call` to the forwarded token twice from the same state, once as it is and
    /// once after its owner gave it the implementation the vault names for an implementation of
    /// its own, and asserts that the two have the same outcome. Leaves the state as it found it.
    /// @return with_ The outcome behind the forwarder.
    function _assertSameWithAndWithoutForwarder(TokenCall memory _call)
        private
        returns (Outcome memory with_)
    {
        address impl = IBeacon(_vault()).implementation();
        uint256 snapshot = vm.snapshotState();

        with_ = _outcome(forwarded, _call);
        assertEq(_implementationSlot(forwarded), address(forwarder), "the call moved the token");
        vm.revertToState(snapshot);

        vm.prank(deployer);
        UUPSUpgradeable(forwarded).upgradeTo(impl);
        Outcome memory without = _outcome(forwarded, _call);
        assertEq(_implementationSlot(forwarded), impl);
        vm.revertToStateAndDelete(snapshot);

        assertEq(with_.success, without.success, "one succeeded, one reverted");
        assertEq(with_.returnData, without.returnData, "different return or revert data");
        assertEq(with_.logs, without.logs, "different events");
        assertEq(with_.writes, without.writes, "different storage writes");
    }

    /// @dev Makes `_call` to `_token` and returns what it did.
    function _outcome(
        address _token,
        TokenCall memory _call
    )
        private
        returns (Outcome memory outcome_)
    {
        vm.startStateDiffRecording();
        Vm.Log[] memory logs;
        (outcome_.success, outcome_.returnData, logs) = _performRecorded(_token, _call);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();

        outcome_.logs = keccak256(abi.encode(logs));
        bytes memory writes;
        for (uint256 i; i < accesses.length; ++i) {
            Vm.StorageAccess[] memory slots = accesses[i].storageAccesses;
            for (uint256 j; j < slots.length; ++j) {
                if (!slots[j].isWrite || slots[j].reverted) continue;
                writes = bytes.concat(
                    writes, abi.encode(slots[j].account, slots[j].slot, slots[j].newValue)
                );
                ++outcome_.writeCount;
            }
        }
        outcome_.writes = keccak256(writes);
    }

    /// @dev A word of calldata derived from `_word`: somebody who has to do with the token, a
    /// small number, an amount, an offset into the calldata, or the word itself.
    function _argument(uint256 _word) private view returns (bytes32) {
        uint256 kind = _word % 8;
        uint256 rest = _word >> 8;
        if (kind < 3) return bytes32(uint256(uint160(_actors()[rest % 4])));
        if (kind == 3) {
            address[4] memory others = [_vault(), deployer, forwarded, address(0)];
            return bytes32(uint256(uint160(others[rest % 4])));
        }
        if (kind == 4) return bytes32(rest % 8);
        if (kind == 5) return bytes32(rest % 101 ether);
        if (kind == 6) return bytes32(32 * (rest % 12));
        return bytes32(_word);
    }
}

/// @dev `ForwarderDifferentialTests` for a legacy ERC20 at initializer version 1: the legacy token
/// it is compared with runs the plain `BridgedERC20`.
contract TestBridgedTokenForwarder_differential_ERC20V1 is
    ForwarderERC20V1Kit,
    ForwarderDifferentialTests
{
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }
}

/// @dev `ForwarderDifferentialTests` for a legacy ERC20 at initializer version 2.
contract TestBridgedTokenForwarder_differential_ERC20V2 is
    ForwarderERC20V2Kit,
    ForwarderDifferentialTests
{
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }
}

/// @dev `ForwarderDifferentialTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_differential_ERC721 is
    ForwarderERC721Kit,
    ForwarderDifferentialTests
{
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }
}

/// @dev `ForwarderDifferentialTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_differential_ERC1155 is
    ForwarderERC1155Kit,
    ForwarderDifferentialTests
{
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }
}
