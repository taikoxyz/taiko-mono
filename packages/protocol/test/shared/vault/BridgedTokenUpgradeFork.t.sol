// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Ownable2StepUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC1155 } from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import {
    IERC1155MetadataURI
} from "@openzeppelin/contracts/token/ERC1155/extensions/IERC1155MetadataURI.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {
    IERC721Metadata
} from "@openzeppelin/contracts/token/ERC721/extensions/IERC721Metadata.sol";
import { Test, console2 } from "forge-std/src/Test.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20 } from "src/shared/vault/BridgedERC20.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";

/// @notice Upgrades every bridged token that exists on Ethereum and on Taiko mainnet, one by one,
/// to the bridged token implementations of this tree, against live state, and checks that nothing
/// a token holds or does is lost.
/// @dev The existing bridged tokens are ERC-1967/UUPS proxies with an implementation of their own;
/// none of them is a beacon proxy. Each is upgraded the way its owner would upgrade it: with
/// `upgradeTo`, or, for an ERC20 that has not run `init2()` yet, with `upgradeToAndCall` and
/// `init2()`. The tokens are listed in `fixtures/bridged_tokens_l1.json` and
/// `fixtures/bridged_tokens_l2.json`, together with sample holders taken from their Transfer logs;
/// everything else is read from the fork.
/// @dev Skipped unless `L1_FORK_URL` / `L2_FORK_URL` are set, because CI configures no RPC
/// endpoints. The forks are taken at the latest block, not at the block the fixtures were written
/// at (their `forkHint`), so that an endpoint without archive state will do. The chain may have
/// moved since: a token that is not in the fixture is not tested, a token whose owner changed
/// fails, and a token that runs another implementation than the fixture says is tested against the
/// one it runs, with a note in the log. Run with:
///
///   L1_FORK_URL=<l1 rpc> L2_FORK_URL=<l2 rpc> \
///     FOUNDRY_PROFILE=shared forge test --match-path test/shared/vault/BridgedTokenUpgradeFork.t.sol -vv
///
/// @dev What is compared before and after the upgrade of a token:
/// - what its view functions answer, including the balances, allowances, permit nonces, token
///   holders and approvals of the sample holders and token ids. This is how the content of its
///   mappings is covered;
/// - the storage slots the layout of the new implementation declares, by their raw content, and
///   the ERC-1967 slots;
/// - for one token per implementation that is live today, every slot below `_FULL_SCAN_SLOTS`,
///   which is also logged. Reading that range for every token would take about 60,000 requests;
///   set `BRIDGED_TOKEN_FORK_FULL_SCAN=all` to do it anyway, or `none` to skip it.
/// On top of that, every storage slot the upgrade transaction writes is recorded, wherever it is,
/// and must be one the upgrade is meant to write. A slot that keeps its content but that the new
/// implementation reads as something else shows in what the view functions answer, and only there.
contract BridgedTokenUpgradeForkTest is Test {
    enum Kind {
        ERC20,
        ERC721,
        ERC1155
    }

    /// @dev How the answer of a view function is compared before and after the upgrade.
    enum Mode {
        // The function must answer before and after, with the same data.
        REQUIRED,
        // If it answered before, it must answer the same after; if it reverted before, it must
        // revert after. For questions about a token id that may have been burned.
        SAME_OUTCOME,
        // If it answered before, it must answer the same after. A revert before means the old
        // implementation does not have the function: then it must answer after, and the run logs
        // which implementation lacks it. What the function reads is still compared, as raw
        // storage.
        EQUAL_IF_ANSWERED
    }

    struct Network {
        string name;
        string envVar;
        string fixture;
        uint256 chainId;
        address erc20Vault;
        address erc721Vault;
        address erc1155Vault;
    }

    /// @dev A bridged token of the fixture. `holders` and `tokenIds` are sample holders (ERC20),
    /// sample token ids (ERC721) or sample pairs of a holder and a token id (ERC1155).
    struct Token {
        Kind kind;
        address btoken;
        address ctoken;
        uint256 srcChainId;
        address impl;
        address owner;
        address[] holders;
        uint256[] tokenIds;
    }

    struct Probe {
        string what;
        bytes callData;
        Mode mode;
    }

    struct Answer {
        bool ok;
        bytes data;
    }

    struct Snapshot {
        Probe[] probes;
        Answer[] answers;
        uint256[] slots;
        bytes32[] values;
        Answer domainSeparator;
        // The implementation the token runs before the upgrade.
        address impl;
    }

    /// @dev bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    /// @dev bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1)
    bytes32 private constant _ADMIN_SLOT =
        0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
    /// @dev bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1)
    bytes32 private constant _BEACON_SLOT =
        0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;

    // Slots of `BridgedERC20V2`, see `BridgedERC20V2_Layout.sol`. `init2()` writes the initializer
    // version and the four EIP-712 slots, and nothing else.
    uint256 private constant _SLOT_INITIALIZED = 0;
    uint256 private constant _SLOT_EIP712_HASHED_NAME = 351;
    uint256 private constant _SLOT_EIP712_HASHED_VERSION = 352;
    uint256 private constant _SLOT_EIP712_NAME = 353;
    uint256 private constant _SLOT_EIP712_VERSION = 354;

    /// @dev The storage layouts of the three implementations end below this slot.
    uint256 private constant _FULL_SCAN_SLOTS = 450;

    string private constant _NOT_OWNER = "Ownable: caller is not the owner";

    // What happened to the tokens that passed, for the summary a run logs.
    uint256 private _upgradedWithInit2;
    uint256 private _upgradedWithoutCall;
    uint256 private _paused;
    uint256 private _migratingOut;
    uint256 private _notRegisteredInVault;
    uint256 private _fullScans;
    uint256 private _implDiffersFromFixture;
    mapping(string what => uint256 tokens) private _notAnsweredBefore;
    string[] private _notAnsweredBeforeKeys;
    mapping(address impl => bool scanned) private _implScanned;
    mapping(address impl => uint256 tokens) private _tokensPerImpl;
    address[] private _impls;

    // ---------------------------------------------------------------
    // Tests
    // ---------------------------------------------------------------

    function test_l1_ERC20TokensKeepWorkingAfterUpgrade() public {
        _upgradeAll(_l1(), Kind.ERC20);
    }

    function test_l1_ERC721TokensKeepWorkingAfterUpgrade() public {
        _upgradeAll(_l1(), Kind.ERC721);
    }

    function test_l1_ERC1155TokensKeepWorkingAfterUpgrade() public {
        _upgradeAll(_l1(), Kind.ERC1155);
    }

    function test_l2_ERC20TokensKeepWorkingAfterUpgrade() public {
        _upgradeAll(_l2(), Kind.ERC20);
    }

    function test_l2_ERC721TokensKeepWorkingAfterUpgrade() public {
        _upgradeAll(_l2(), Kind.ERC721);
    }

    function test_l2_ERC1155TokensKeepWorkingAfterUpgrade() public {
        _upgradeAll(_l2(), Kind.ERC1155);
    }

    // ---------------------------------------------------------------
    // One token
    // ---------------------------------------------------------------

    /// @dev Upgrades one token and checks it. Called by this contract on itself, so that a token
    /// that fails does not keep the remaining tokens from being checked: the caller collects the
    /// failures and fails the test with all of them.
    function upgradeAndCheck(
        Token calldata _t,
        address _vault,
        address _newImpl,
        bool _fullScan
    )
        external
    {
        require(msg.sender == address(this), "only this test");
        address token = _t.btoken;
        address tokenOwner = _assertUpgradeableERC1967Proxy(_t, _newImpl);
        _assertOnlyOwnerUpgrades(token, tokenOwner, _vault, _newImpl, false);

        Snapshot memory snapshot = _snapshot(_t, _vault, _fullScan);
        bool withInit2 = _upgrade(_t.kind, token, tokenOwner, _newImpl);

        // The token runs the new implementation, still as an ERC-1967 proxy...
        assertEq(
            vm.load(token, _IMPLEMENTATION_SLOT),
            bytes32(uint256(uint160(_newImpl))),
            "implementation slot"
        );
        assertEq(EssentialContract(token).impl(), _newImpl, "impl()");
        assertEq(vm.load(token, _BEACON_SLOT), bytes32(0), "beacon slot");
        assertEq(vm.load(token, _ADMIN_SLOT), bytes32(0), "admin slot");

        // ...and everything it held is what it was.
        _assertSameAnswers(snapshot.probes, snapshot.answers, _ask(token, snapshot.probes));
        _assertSameSlots(
            token, snapshot.slots, snapshot.values, _load(token, snapshot.slots), withInit2
        );
        if (_t.kind == Kind.ERC20) {
            _assertDomainSeparator(token, snapshot.domainSeparator, withInit2);
        }

        // Its owner, and nobody else, can upgrade it again. It cannot be given a beacon.
        _assertOnlyOwnerUpgrades(token, tokenOwner, _vault, _newImpl, true);
        vm.prank(tokenOwner);
        vm.expectRevert(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector);
        BridgedTokenBase(token).upgradeBeaconTo(_vault);

        // It still works: for its holders and with the vault.
        if (_t.kind == Kind.ERC20) _exerciseERC20(_t, _vault);
        else if (_t.kind == Kind.ERC721) _exerciseERC721(_t, _vault);
        else _exerciseERC1155(_t, _vault);

        if (withInit2) ++_upgradedWithInit2;
        else ++_upgradedWithoutCall;
        if (_fullScan) ++_fullScans;
        _countNotAnsweredBefore(snapshot.probes, snapshot.answers, snapshot.impl);
        _countRegistration(_t, _vault);
    }

    /// @dev The token is an ERC-1967 proxy with an implementation of its own and no beacon, for
    /// the canonical token the fixture names, and it has an owner.
    /// @return tokenOwner_ The owner of the token.
    function _assertUpgradeableERC1967Proxy(
        Token calldata _t,
        address _newImpl
    )
        private
        view
        returns (address tokenOwner_)
    {
        address token = _t.btoken;
        address impl = address(uint160(uint256(vm.load(token, _IMPLEMENTATION_SLOT))));
        assertTrue(impl.code.length != 0, "no implementation");
        assertTrue(impl != _newImpl, "already on the new implementation");
        assertEq(vm.load(token, _BEACON_SLOT), bytes32(0), "has a beacon");
        assertEq(vm.load(token, _ADMIN_SLOT), bytes32(0), "has an admin");

        (address ctoken, uint256 srcChainId) = BridgedERC20(token).canonical();
        assertEq(ctoken, _t.ctoken, "canonical token");
        assertEq(srcChainId, _t.srcChainId, "canonical chain");

        tokenOwner_ = EssentialContract(token).owner();
        assertTrue(tokenOwner_ != address(0), "no owner");
        assertEq(tokenOwner_, _t.owner, "owner differs from the fixture");
    }

    /// @dev What the token answers and what its storage holds before the upgrade.
    function _snapshot(
        Token calldata _t,
        address _vault,
        bool _fullScan
    )
        private
        view
        returns (Snapshot memory snapshot_)
    {
        address token = _t.btoken;
        snapshot_.impl = address(uint160(uint256(vm.load(token, _IMPLEMENTATION_SLOT))));
        snapshot_.probes = _probes(_t, _vault);
        snapshot_.answers = _ask(token, snapshot_.probes);
        snapshot_.slots = _slots(_t.kind, _fullScan);
        snapshot_.values = _load(token, snapshot_.slots);
        snapshot_.domainSeparator =
            _staticcall(token, abi.encodeCall(BridgedERC20V2.DOMAIN_SEPARATOR, ()));
        if (_fullScan) _logNonZeroSlots(token, snapshot_.impl, snapshot_.slots, snapshot_.values);
    }

    /// @dev Upgrades `_token` as its owner and checks that the transaction wrote no storage slot
    /// of the token other than the ones the upgrade is meant to write.
    /// @return withInit2_ Whether `init2()` was called as part of the upgrade.
    function _upgrade(
        Kind _kind,
        address _token,
        address _tokenOwner,
        address _newImpl
    )
        private
        returns (bool withInit2_)
    {
        // An ERC20 that has not run `init2()` is at initializer version 1: OZ `_initialized` is
        // the lowest byte of slot 0.
        uint8 version = uint8(uint256(vm.load(_token, bytes32(_SLOT_INITIALIZED))));
        assertTrue(version == 1 || version == 2, "unexpected initializer version");
        withInit2_ = _kind == Kind.ERC20 && version < 2;
        if (_kind != Kind.ERC20) assertEq(version, 1, "initializer version of an NFT");
        bytes32 eip712Name = vm.load(_token, bytes32(_SLOT_EIP712_NAME));

        vm.record();
        vm.prank(_tokenOwner);
        if (withInit2_) {
            BridgedERC20V2(_token)
                .upgradeToAndCall(_newImpl, abi.encodeCall(BridgedERC20V2.init2, ()));
        } else {
            EssentialContract(_token).upgradeTo(_newImpl);
        }
        (, bytes32[] memory writes) = vm.accesses(_token);

        assertTrue(writes.length != 0, "nothing written");
        for (uint256 i; i < writes.length; ++i) {
            if (writes[i] == _IMPLEMENTATION_SLOT) continue;
            assertTrue(
                withInit2_ && _isWrittenByInit2(_token, uint256(writes[i]), eip712Name),
                string.concat("upgrade wrote slot ", vm.toString(writes[i]))
            );
        }
    }

    /// @dev Whether `init2()` may write `_slot`: the initializer version, the four EIP-712 slots
    /// and, when the name of the token does not fit into a slot, the slots that hold it.
    function _isWrittenByInit2(
        address _token,
        uint256 _slot,
        bytes32 _previousEip712Name
    )
        private
        view
        returns (bool)
    {
        if (_slot == _SLOT_INITIALIZED) return true;
        if (_slot >= _SLOT_EIP712_HASHED_NAME && _slot <= _SLOT_EIP712_VERSION) return true;

        // A string of 32 bytes or more is stored from keccak256(slot) on. The previous content of
        // the EIP-712 name, if it was that long, is cleared from there as well.
        uint256 length = bytes(BridgedERC20(_token).name()).length;
        uint256 previous = uint256(_previousEip712Name);
        if (previous & 1 == 1 && previous >> 1 > length) length = previous >> 1;
        if (length < 32) return false;
        uint256 first = uint256(keccak256(abi.encode(_SLOT_EIP712_NAME)));
        return _slot >= first && _slot < first + (length + 31) / 32;
    }

    // ---------------------------------------------------------------
    // What a token is asked before and after
    // ---------------------------------------------------------------

    function _probes(
        Token calldata _t,
        address _vault
    )
        private
        pure
        returns (Probe[] memory probes_)
    {
        probes_ = new Probe[](16 + 4 * _t.holders.length + 4 * _t.tokenIds.length);
        uint256 n;

        // What every bridged token has.
        probes_[n++] = _probe("owner", abi.encodeCall(OwnableUpgradeable.owner, ()));
        probes_[n++] =
            _optional("pendingOwner", abi.encodeCall(Ownable2StepUpgradeable.pendingOwner, ()));
        probes_[n++] = _probe("paused", abi.encodeCall(EssentialContract.paused, ()));
        probes_[n++] = _probe("canonical", abi.encodeCall(BridgedERC20.canonical, ()));
        probes_[n++] = _optional("srcToken", abi.encodeWithSignature("srcToken()"));
        probes_[n++] = _optional("srcChainId", abi.encodeWithSignature("srcChainId()"));

        if (_t.kind == Kind.ERC20) {
            probes_[n++] = _probe("name", abi.encodeCall(IERC20Metadata.name, ()));
            probes_[n++] = _probe("symbol", abi.encodeCall(IERC20Metadata.symbol, ()));
            probes_[n++] = _probe("decimals", abi.encodeCall(BridgedERC20.decimals, ()));
            probes_[n++] = _probe("totalSupply", abi.encodeCall(IERC20.totalSupply, ()));
            probes_[n++] =
                _optional("migratingAddress", abi.encodeWithSignature("migratingAddress()"));
            probes_[n++] =
                _optional("migratingInbound", abi.encodeWithSignature("migratingInbound()"));
            probes_[n++] = _probe("balanceOf(vault)", abi.encodeCall(IERC20.balanceOf, (_vault)));
            for (uint256 i; i < _t.holders.length; ++i) {
                address holder = _t.holders[i];
                probes_[n++] = _probe("balanceOf", abi.encodeCall(IERC20.balanceOf, (holder)));
                probes_[n++] =
                    _probe("allowance", abi.encodeCall(IERC20.allowance, (holder, _vault)));
                // Only a `BridgedERC20V2` has permit nonces.
                probes_[n++] = Probe(
                    "nonces",
                    abi.encodeCall(BridgedERC20V2.nonces, (holder)),
                    Mode.EQUAL_IF_ANSWERED
                );
            }
        } else if (_t.kind == Kind.ERC721) {
            probes_[n++] = _probe("name", abi.encodeCall(IERC721Metadata.name, ()));
            probes_[n++] = _probe("symbol", abi.encodeCall(IERC721Metadata.symbol, ()));
            probes_[n++] = _probe("balanceOf(vault)", abi.encodeCall(IERC721.balanceOf, (_vault)));
            for (uint256 i; i < _t.tokenIds.length; ++i) {
                uint256 id = _t.tokenIds[i];
                // A sample token id may have been burned since: then the token says so, before
                // and after.
                probes_[n++] =
                    Probe("ownerOf", abi.encodeCall(IERC721.ownerOf, (id)), Mode.SAME_OUTCOME);
                probes_[n++] = Probe(
                    "getApproved", abi.encodeCall(IERC721.getApproved, (id)), Mode.SAME_OUTCOME
                );
                probes_[n++] = Probe(
                    "tokenURI", abi.encodeCall(BridgedERC721.tokenURI, (id)), Mode.EQUAL_IF_ANSWERED
                );
            }
        } else {
            // `name` and `symbol` are optional for an ERC1155.
            probes_[n++] = Probe("name", abi.encodeWithSignature("name()"), Mode.EQUAL_IF_ANSWERED);
            probes_[n++] =
                Probe("symbol", abi.encodeWithSignature("symbol()"), Mode.EQUAL_IF_ANSWERED);
            for (uint256 i; i < _t.holders.length; ++i) {
                address holder = _t.holders[i];
                uint256 id = _t.tokenIds[i];
                probes_[n++] = _probe("balanceOf", abi.encodeCall(IERC1155.balanceOf, (holder, id)));
                probes_[n++] =
                    _probe("balanceOf(vault)", abi.encodeCall(IERC1155.balanceOf, (_vault, id)));
                probes_[n++] = _probe(
                    "isApprovedForAll", abi.encodeCall(IERC1155.isApprovedForAll, (holder, _vault))
                );
                probes_[n++] = Probe(
                    "uri", abi.encodeCall(IERC1155MetadataURI.uri, (id)), Mode.EQUAL_IF_ANSWERED
                );
            }
        }

        // Trim to what was filled in.
        assembly {
            mstore(probes_, n)
        }
    }

    /// @dev A function an old implementation need not have.
    function _optional(
        string memory _what,
        bytes memory _callData
    )
        private
        pure
        returns (Probe memory)
    {
        return Probe(_what, _callData, Mode.EQUAL_IF_ANSWERED);
    }

    function _probe(
        string memory _what,
        bytes memory _callData
    )
        private
        pure
        returns (Probe memory)
    {
        return Probe(_what, _callData, Mode.REQUIRED);
    }

    function _ask(
        address _token,
        Probe[] memory _questions
    )
        private
        view
        returns (Answer[] memory answers_)
    {
        answers_ = new Answer[](_questions.length);
        for (uint256 i; i < _questions.length; ++i) {
            answers_[i] = _staticcall(_token, _questions[i].callData);
        }
    }

    function _staticcall(
        address _token,
        bytes memory _callData
    )
        private
        view
        returns (Answer memory answer_)
    {
        (answer_.ok, answer_.data) = _token.staticcall(_callData);
    }

    function _assertSameAnswers(
        Probe[] memory _questions,
        Answer[] memory _before,
        Answer[] memory _after
    )
        private
        pure
    {
        for (uint256 i; i < _questions.length; ++i) {
            Mode mode = _questions[i].mode;
            string memory what = _questions[i].what;
            if (_before[i].ok) {
                assertTrue(_after[i].ok, string.concat(what, " reverts after the upgrade"));
                assertEq(_after[i].data, _before[i].data, string.concat(what, " changed"));
            } else if (mode == Mode.REQUIRED) {
                assertTrue(false, string.concat(what, " reverted before the upgrade"));
            } else if (mode == Mode.SAME_OUTCOME) {
                assertFalse(_after[i].ok, string.concat(what, " answers after the upgrade only"));
            } else {
                assertTrue(_after[i].ok, string.concat(what, " reverts before and after"));
            }
        }
    }

    /// @dev The EIP-712 domain of a `BridgedERC20V2` is the token's name, version "1". A token
    /// that was at initializer version 2 already had that domain before; a token that just ran
    /// `init2()` has it from now on.
    function _assertDomainSeparator(
        address _token,
        Answer memory _before,
        bool _withInit2
    )
        private
        view
    {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256(bytes(BridgedERC20(_token).name())),
                keccak256("1"),
                block.chainid,
                _token
            )
        );
        assertEq(BridgedERC20V2(_token).DOMAIN_SEPARATOR(), expected, "domain separator");
        if (!_withInit2) {
            assertTrue(_before.ok, "version 2 token without DOMAIN_SEPARATOR");
            assertEq(abi.decode(_before.data, (bytes32)), expected, "domain separator changed");
        }
    }

    // ---------------------------------------------------------------
    // Raw storage
    // ---------------------------------------------------------------

    /// @dev The storage slots compared before and after: for a full scan every slot below
    /// `_FULL_SCAN_SLOTS`, otherwise the declared ones, and in both cases the ERC-1967 admin and
    /// beacon slots.
    function _slots(
        Kind _kind,
        bool _fullScan
    )
        private
        pure
        returns (uint256[] memory slots_)
    {
        if (!_fullScan) return _declaredSlots(_kind);

        slots_ = new uint256[](_FULL_SCAN_SLOTS + 2);
        for (uint256 i; i < _FULL_SCAN_SLOTS; ++i) {
            slots_[i] = i;
        }
        slots_[_FULL_SCAN_SLOTS] = uint256(_ADMIN_SLOT);
        slots_[_FULL_SCAN_SLOTS + 1] = uint256(_BEACON_SLOT);
    }

    /// @dev Every slot the storage layout of the new implementation of `_kind` declares, see
    /// `BridgedERC20V2_Layout.sol`, `BridgedERC721_Layout.sol` and `BridgedERC1155_Layout.sol`,
    /// with the first slot of each of its gaps, then the ERC-1967 admin and beacon slots. Slot 151
    /// starts the gap where the implementations before `EssentialResolverContract` kept the
    /// address of their address manager. `_assertDeclaredSlotsCoverImplementation` checks the
    /// list against what the implementation writes.
    function _declaredSlots(Kind _kind) private pure returns (uint256[] memory slots_) {
        slots_ = new uint256[](40);
        uint256 n;
        // Initializable, Ownable2Step and EssentialContract, common to the three kinds.
        n = _append(slots_, n, 0, 1);
        n = _append(slots_, n, 51, 52);
        n = _append(slots_, n, 101, 102);
        n = _append(slots_, n, 151, 151);
        n = _append(slots_, n, 201, 202);
        if (_kind == Kind.ERC20) {
            // ERC20, BridgedERC20, EIP712 and the permit nonces of BridgedERC20V2.
            n = _append(slots_, n, 251, 256);
            n = _append(slots_, n, 301, 304);
            n = _append(slots_, n, 351, 355);
            n = _append(slots_, n, 403, 404);
        } else if (_kind == Kind.ERC721) {
            // ERC721 and BridgedERC721.
            n = _append(slots_, n, 251, 251);
            n = _append(slots_, n, 301, 307);
            n = _append(slots_, n, 351, 353);
        } else {
            // ERC1155 and BridgedERC1155.
            n = _append(slots_, n, 251, 251);
            n = _append(slots_, n, 301, 304);
            n = _append(slots_, n, 351, 355);
        }
        slots_[n++] = uint256(_ADMIN_SLOT);
        slots_[n++] = uint256(_BEACON_SLOT);
        assembly {
            mstore(slots_, n)
        }
    }

    function _append(
        uint256[] memory _list,
        uint256 _length,
        uint256 _from,
        uint256 _to
    )
        private
        pure
        returns (uint256 length_)
    {
        length_ = _length;
        for (uint256 slot = _from; slot <= _to; ++slot) {
            _list[length_++] = slot;
        }
    }

    /// @dev Guards `_declaredSlots` against a slot of the new implementation it does not list: a
    /// fresh token running the new implementation is initialized and put through everything that
    /// writes one of its variables, and every slot written that is not derived from a hash, i.e.
    /// that is a declared variable and not an entry of a mapping or the data of a long string,
    /// must be on the list.
    function _assertDeclaredSlotsCoverImplementation(
        Kind _kind,
        address _vault,
        address _newImpl
    )
        private
    {
        address tokenOwner = makeAddr("owner of a fresh bridged token");
        address holder = makeAddr("holder of a fresh bridged token");
        address canonical = makeAddr("canonical token on another chain");
        // `BridgedERC721` and `BridgedERC1155` are initialized with the same call.
        bytes memory init = _kind == Kind.ERC20
            ? abi.encodeCall(
                BridgedERC20V2.init,
                (tokenOwner, canonical, block.chainid + 1, 18, "FRESH", "Fresh")
            )
            : abi.encodeCall(
                BridgedERC721.init, (tokenOwner, canonical, block.chainid + 1, "FRESH", "Fresh")
            );

        vm.record();
        address token = address(new ERC1967Proxy(_newImpl, init));
        vm.startPrank(_vault);
        if (_kind == Kind.ERC20) {
            BridgedERC20V2(token).mint(holder, 1);
            BridgedERC20V2(token).changeMigrationStatus(canonical, true);
        } else if (_kind == Kind.ERC721) {
            BridgedERC721(token).mint(holder, 1);
        } else {
            uint256[] memory one = new uint256[](1);
            one[0] = 1;
            BridgedERC1155(token).mintBatch(holder, one, one);
        }
        vm.stopPrank();
        vm.startPrank(holder);
        if (_kind == Kind.ERC20) IERC20(token).approve(_vault, 1);
        else if (_kind == Kind.ERC721) IERC721(token).approve(_vault, 1);
        if (_kind == Kind.ERC721) IERC721(token).setApprovalForAll(_vault, true);
        else if (_kind == Kind.ERC1155) IERC1155(token).setApprovalForAll(_vault, true);
        vm.stopPrank();
        vm.startPrank(tokenOwner);
        EssentialContract(token).transferOwnership(holder);
        EssentialContract(token).pause();
        vm.stopPrank();
        (, bytes32[] memory writes) = vm.accesses(token);

        uint256[] memory declared = _declaredSlots(_kind);
        uint256 lowSlotsWritten;
        for (uint256 i; i < writes.length; ++i) {
            // Slots derived from a hash are astronomically large.
            if (uint256(writes[i]) >= 1 << 32) continue;
            ++lowSlotsWritten;
            bool listed;
            for (uint256 j; j < declared.length && !listed; ++j) {
                listed = declared[j] == uint256(writes[i]);
            }
            assertTrue(
                listed, string.concat("slot not declared: ", vm.toString(uint256(writes[i])))
            );
        }
        // The owner, the pending owner, the pause, the name and the canonical token at the least.
        assertGe(lowSlotsWritten, 6, "the fresh token wrote too few slots to check the list");
    }

    function _load(
        address _token,
        uint256[] memory _slotsToLoad
    )
        private
        view
        returns (bytes32[] memory values_)
    {
        values_ = new bytes32[](_slotsToLoad.length);
        for (uint256 i; i < _slotsToLoad.length; ++i) {
            values_[i] = vm.load(_token, bytes32(_slotsToLoad[i]));
        }
    }

    /// @dev Every slot holds what it held, except, for a token that ran `init2()`, the slots
    /// `init2()` writes, which must hold exactly what `init2()` puts there.
    function _assertSameSlots(
        address _token,
        uint256[] memory _slotsLoaded,
        bytes32[] memory _before,
        bytes32[] memory _after,
        bool _withInit2
    )
        private
        view
    {
        for (uint256 i; i < _slotsLoaded.length; ++i) {
            uint256 slot = _slotsLoaded[i];
            string memory what = string.concat("slot ", vm.toString(slot));
            if (!_withInit2 || slot > _SLOT_EIP712_VERSION) {
                assertEq(_after[i], _before[i], what);
            } else if (slot == _SLOT_INITIALIZED) {
                // `_initialized`, the lowest byte, goes from 1 to 2. The rest of the slot, which
                // holds `_initializing` next to it, is what it was.
                assertEq(uint8(uint256(_before[i])), 1, what);
                assertEq(uint8(uint256(_after[i])), 2, what);
                assertEq(uint256(_after[i]) >> 8, uint256(_before[i]) >> 8, what);
            } else if (slot == _SLOT_EIP712_HASHED_NAME || slot == _SLOT_EIP712_HASHED_VERSION) {
                assertEq(_after[i], bytes32(0), what);
            } else if (slot == _SLOT_EIP712_NAME) {
                assertEq(_after[i], _stringSlot(bytes(BridgedERC20(_token).name())), what);
            } else if (slot == _SLOT_EIP712_VERSION) {
                assertEq(_after[i], _stringSlot("1"), what);
            } else {
                assertEq(_after[i], _before[i], what);
            }
        }
    }

    /// @dev What the slot of a storage string holds: the string and twice its length if it is
    /// shorter than 32 bytes, twice its length plus one otherwise.
    function _stringSlot(bytes memory _string) private pure returns (bytes32) {
        if (_string.length >= 32) return bytes32(_string.length * 2 + 1);
        return bytes32(_string) | bytes32(_string.length * 2);
    }

    /// @dev Logs the non-zero slots of a full scan: this is what an implementation that is live
    /// today has put into the storage of its tokens.
    function _logNonZeroSlots(
        address _token,
        address _impl,
        uint256[] memory _slotsLoaded,
        bytes32[] memory _values
    )
        private
        pure
    {
        console2.log("  storage of", _token, "on implementation", _impl);
        for (uint256 i; i < _slotsLoaded.length; ++i) {
            if (_values[i] == bytes32(0) || _slotsLoaded[i] >= _FULL_SCAN_SLOTS) continue;
            console2.log("    slot", _slotsLoaded[i], vm.toString(_values[i]));
        }
    }

    // ---------------------------------------------------------------
    // Who can upgrade
    // ---------------------------------------------------------------

    /// @dev The vault, a stranger and a holder cannot upgrade the token. Before the upgrade the
    /// reason depends on the implementation the token runs; after, it is the new one's.
    function _assertOnlyOwnerUpgrades(
        address _token,
        address _tokenOwner,
        address _vault,
        address _newImpl,
        bool _upgraded
    )
        private
    {
        address[2] memory callers = [_vault, makeAddr("not the owner of the token")];
        for (uint256 i; i < callers.length; ++i) {
            if (callers[i] == _tokenOwner) continue;

            vm.prank(callers[i]);
            if (_upgraded) vm.expectRevert(bytes(_NOT_OWNER));
            else vm.expectRevert();
            EssentialContract(_token).upgradeTo(_newImpl);

            vm.prank(callers[i]);
            if (_upgraded) vm.expectRevert(bytes(_NOT_OWNER));
            else vm.expectRevert();
            EssentialContract(_token).upgradeToAndCall(_newImpl, "");
        }
    }

    // ---------------------------------------------------------------
    // The token still works
    // ---------------------------------------------------------------

    function _exerciseERC20(Token calldata _t, address _vault) private {
        BridgedERC20V2 token = BridgedERC20V2(_t.btoken);
        assertEq(token.erc20Vault(), _vault, "bound to another vault");
        address stranger = makeAddr("recipient of a bridged token");
        assertEq(token.balanceOf(stranger), 0, "the recipient holds the token already");
        uint256 supply = token.totalSupply();

        if (token.paused()) {
            // A paused token stays paused: the vault cannot mint it and it does not move.
            ++_paused;
            vm.prank(_vault);
            vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
            token.mint(stranger, 1);
            return;
        }

        // A holder moves the token, and gets it back.
        for (uint256 i; i < _t.holders.length; ++i) {
            address holder = _t.holders[i];
            uint256 balance = token.balanceOf(holder);
            if (balance == 0 || holder == stranger) continue;
            vm.prank(holder);
            assertTrue(token.transfer(stranger, 1), "transfer");
            assertEq(token.balanceOf(holder), balance - 1, "balance after transfer");
            assertEq(token.balanceOf(stranger), 1, "balance of the recipient");
            vm.prank(stranger);
            assertTrue(token.transfer(holder, 1), "transfer back");
            assertEq(token.balanceOf(holder), balance, "balance after transfer back");
            break;
        }

        if (token.isMigratingOut()) {
            // A token that was replaced by another one is no longer minted, as before.
            ++_migratingOut;
            vm.prank(_vault);
            vm.expectRevert(BridgedERC20.BTOKEN_MINT_DISALLOWED.selector);
            token.mint(stranger, 1);
            assertEq(token.totalSupply(), supply, "total supply");
            return;
        }

        // The vault, known to the new implementation by its address, mints...
        vm.prank(_vault);
        token.mint(stranger, 1000);
        assertEq(token.balanceOf(stranger), 1000, "minted balance");
        assertEq(token.totalSupply(), supply + 1000, "total supply after mint");

        // ...and burns what it was handed, the way it does for a transfer to the other chain.
        uint256 vaultBalance = token.balanceOf(_vault);
        vm.prank(stranger);
        assertTrue(token.transfer(_vault, 1000), "transfer to the vault");
        vm.prank(_vault);
        token.burn(1000);
        assertEq(token.balanceOf(_vault), vaultBalance, "balance of the vault after burn");
        assertEq(token.totalSupply(), supply, "total supply after burn");

        // Nobody else mints.
        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.mint(stranger, 1);

        _exercisePermit(token, _vault);
        assertEq(token.totalSupply(), supply, "total supply in the end");
    }

    /// @dev A holder with a key permits a spender, who spends the allowance.
    function _exercisePermit(BridgedERC20V2 _token, address _vault) private {
        (address holder, uint256 holderKey) = makeAddrAndKey("holder of a bridged token");
        address spender = makeAddr("spender of a bridged token");
        assertEq(_token.balanceOf(holder), 0, "the permit holder holds the token already");
        assertEq(_token.allowance(holder, spender), 0, "the spender has an allowance already");
        uint256 nonce = _token.nonces(holder);
        vm.prank(_vault);
        _token.mint(holder, 500);

        uint256 deadline = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                ),
                holder,
                spender,
                uint256(500),
                nonce,
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            holderKey,
            keccak256(abi.encodePacked("\x19\x01", _token.DOMAIN_SEPARATOR(), structHash))
        );
        _token.permit(holder, spender, 500, deadline, v, r, s);
        assertEq(_token.allowance(holder, spender), 500, "allowance after permit");
        assertEq(_token.nonces(holder), nonce + 1, "nonce after permit");

        // The spender hands the tokens to the vault, which burns them.
        vm.prank(spender);
        assertTrue(_token.transferFrom(holder, _vault, 500), "transferFrom");
        vm.prank(_vault);
        _token.burn(500);
        assertEq(_token.balanceOf(holder), 0, "balance of the permit holder");
    }

    function _exerciseERC721(Token calldata _t, address _vault) private {
        BridgedERC721 token = BridgedERC721(_t.btoken);
        assertEq(token.erc721Vault(), _vault, "bound to another vault");
        address stranger = makeAddr("recipient of a bridged token");
        // A token id nobody holds.
        uint256 id = uint256(keccak256(abi.encode("BridgedTokenUpgradeFork", _t.btoken)));
        vm.expectRevert();
        token.ownerOf(id);

        if (token.paused()) {
            ++_paused;
            vm.prank(_vault);
            vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
            token.mint(stranger, id);
            return;
        }

        // The holder of a sample token id moves it, and gets it back.
        for (uint256 i; i < _t.tokenIds.length; ++i) {
            (bool held, bytes memory data) =
                _t.btoken.staticcall(abi.encodeCall(IERC721.ownerOf, (_t.tokenIds[i])));
            if (!held) continue;
            address holder = abi.decode(data, (address));
            if (holder == stranger) continue;
            vm.prank(holder);
            token.transferFrom(holder, stranger, _t.tokenIds[i]);
            assertEq(token.ownerOf(_t.tokenIds[i]), stranger, "holder after transfer");
            vm.prank(stranger);
            token.transferFrom(stranger, holder, _t.tokenIds[i]);
            assertEq(token.ownerOf(_t.tokenIds[i]), holder, "holder after transfer back");
            break;
        }

        // The vault, known to the new implementation by its address, mints...
        uint256 vaultBalance = token.balanceOf(_vault);
        vm.prank(_vault);
        token.mint(stranger, id);
        assertEq(token.ownerOf(id), stranger, "holder of the minted token");

        // ...and burns what it was handed, the way it does for a transfer to the other chain.
        vm.prank(stranger);
        token.transferFrom(stranger, _vault, id);
        vm.prank(_vault);
        token.burn(id);
        vm.expectRevert("ERC721: invalid token ID");
        token.ownerOf(id);
        assertEq(token.balanceOf(_vault), vaultBalance, "balance of the vault after burn");

        // Nobody else mints.
        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.mint(stranger, id);
    }

    function _exerciseERC1155(Token calldata _t, address _vault) private {
        BridgedERC1155 token = BridgedERC1155(_t.btoken);
        assertEq(token.erc1155Vault(), _vault, "bound to another vault");
        address stranger = makeAddr("recipient of a bridged token");
        uint256 id = uint256(keccak256(abi.encode("BridgedTokenUpgradeFork", _t.btoken)));
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = 5;
        assertEq(token.balanceOf(stranger, id), 0, "token id in use");
        uint256 vaultBalance = token.balanceOf(_vault, id);

        if (token.paused()) {
            ++_paused;
            vm.prank(_vault);
            vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
            token.mintBatch(stranger, ids, amounts);
            return;
        }

        // A sample holder that is not a contract moves a token, and gets it back.
        for (uint256 i; i < _t.holders.length; ++i) {
            address holder = _t.holders[i];
            uint256 balance = token.balanceOf(holder, _t.tokenIds[i]);
            if (balance == 0 || holder.code.length != 0 || holder == stranger) continue;
            vm.prank(holder);
            token.safeTransferFrom(holder, stranger, _t.tokenIds[i], 1, "");
            assertEq(token.balanceOf(holder, _t.tokenIds[i]), balance - 1, "balance after transfer");
            vm.prank(stranger);
            token.safeTransferFrom(stranger, holder, _t.tokenIds[i], 1, "");
            assertEq(
                token.balanceOf(holder, _t.tokenIds[i]), balance, "balance after transfer back"
            );
            break;
        }

        // The vault, known to the new implementation by its address, mints...
        vm.prank(_vault);
        token.mintBatch(stranger, ids, amounts);
        assertEq(token.balanceOf(stranger, id), 5, "minted balance");

        // ...and burns what it was handed, the way it does for a transfer to the other chain.
        vm.prank(stranger);
        token.safeTransferFrom(stranger, _vault, id, 5, "");
        assertEq(token.balanceOf(_vault, id), vaultBalance + 5, "balance of the vault");
        vm.prank(_vault);
        token.burn(id, 5);
        assertEq(token.balanceOf(_vault, id), vaultBalance, "balance of the vault after burn");

        // Nobody else mints.
        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.mintBatch(stranger, ids, amounts);
    }

    // ---------------------------------------------------------------
    // All tokens of a kind on a chain
    // ---------------------------------------------------------------

    function _upgradeAll(Network memory _chain, Kind _kind) private {
        string memory url = vm.envOr(_chain.envVar, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, string.concat(_chain.envVar, " is not set"));
            return;
        }
        string memory json = vm.readFile(_chain.fixture);
        Token[] memory tokens = _tokens(json, _kind);
        if (tokens.length == 0) {
            vm.skip(true, string.concat("no such bridged token on ", _chain.name));
            return;
        }

        // At the latest block: the fixture's `forkHint` is the block the fixture was written at,
        // which an endpoint without archive state no longer serves.
        vm.createSelectFork(url);
        assertEq(block.chainid, _chain.chainId, "fork of another chain");
        assertEq(vm.parseJsonUint(json, ".chainId"), block.chainid, "fixture of another chain");

        // One new implementation for all tokens of the kind, bound to the vault proxy.
        address vault;
        address newImpl;
        if (_kind == Kind.ERC20) {
            vault = _chain.erc20Vault;
            newImpl = address(new BridgedERC20V2(vault));
        } else if (_kind == Kind.ERC721) {
            vault = _chain.erc721Vault;
            newImpl = address(new BridgedERC721(vault));
        } else {
            vault = _chain.erc1155Vault;
            newImpl = address(new BridgedERC1155(vault));
        }
        assertTrue(vault.code.length != 0, "no vault");
        _assertDeclaredSlotsCoverImplementation(_kind, vault, newImpl);

        string memory scan = vm.envOr("BRIDGED_TOKEN_FORK_FULL_SCAN", string("implementation"));
        uint256 failures;
        for (uint256 i; i < tokens.length; ++i) {
            address impl =
                address(uint160(uint256(vm.load(tokens[i].btoken, _IMPLEMENTATION_SLOT))));
            if (_tokensPerImpl[impl]++ == 0) _impls.push(impl);
            // By default, the first token of every implementation that is live gets a full scan.
            bool fullScan = _equal(scan, "all") || (!_equal(scan, "none") && !_implScanned[impl]);
            // The fork is taken at the latest block, so a token may have been upgraded since the
            // fixture was written. It is tested all the same, against what it runs now.
            if (impl != tokens[i].impl) {
                ++_implDiffersFromFixture;
                console2.log("NOTE", tokens[i].btoken, "no longer runs the implementation of");
                console2.log("     the fixture", tokens[i].impl, "but", impl);
            }

            try this.upgradeAndCheck(tokens[i], vault, newImpl, fullScan) {
                _implScanned[impl] = true;
            } catch (bytes memory reason) {
                ++failures;
                console2.log("FAILED", tokens[i].btoken, "on implementation", impl);
                console2.log("      ", _reason(reason));
            }
        }

        _logSummary(_chain, tokens.length, failures);
        assertEq(failures, 0, "bridged tokens that do not survive the upgrade, see the log");
        assertEq(_upgradedWithInit2 + _upgradedWithoutCall, tokens.length, "tokens checked");
    }

    function _logSummary(
        Network memory _chain,
        uint256 _total,
        uint256 _failures
    )
        private
        view
    {
        console2.log(_chain.name, "block", block.number);
        console2.log("  tokens in the fixture:           ", _total);
        console2.log("  failed:                          ", _failures);
        console2.log("  upgraded with upgradeTo:         ", _upgradedWithoutCall);
        console2.log("  upgraded with upgradeToAndCall and init2:", _upgradedWithInit2);
        console2.log("  paused:                          ", _paused);
        console2.log("  migrating out:                   ", _migratingOut);
        console2.log("  no longer registered in the vault:", _notRegisteredInVault);
        console2.log("  full storage scans:              ", _fullScans);
        console2.log("  implementation differs from the fixture:", _implDiffersFromFixture);
        for (uint256 i; i < _impls.length; ++i) {
            console2.log("  tokens on implementation", _impls[i], _tokensPerImpl[_impls[i]]);
        }
        for (uint256 i; i < _notAnsweredBeforeKeys.length; ++i) {
            string memory what = _notAnsweredBeforeKeys[i];
            console2.log("  tokens that did not answer before:", what, _notAnsweredBefore[what]);
        }
    }

    /// @dev Counts, per function and implementation, the tokens whose old implementation `_impl`
    /// did not answer a function that an old implementation need not have.
    function _countNotAnsweredBefore(
        Probe[] memory _questions,
        Answer[] memory _before,
        address _impl
    )
        private
    {
        for (uint256 i; i < _questions.length; ++i) {
            if (_before[i].ok || _questions[i].mode != Mode.EQUAL_IF_ANSWERED) continue;
            // Once per token and function.
            bool counted;
            for (uint256 j; j < i && !counted; ++j) {
                counted = !_before[j].ok && _equal(_questions[j].what, _questions[i].what);
            }
            if (counted) continue;
            string memory key = string.concat(_questions[i].what, " on ", vm.toString(_impl));
            if (_notAnsweredBefore[key]++ == 0) _notAnsweredBeforeKeys.push(key);
        }
    }

    /// @dev Counts the tokens the vault no longer mints, because another bridged token replaced
    /// them. The vaults live on the forks answer `canonicalToBridged`; a vault that does not is
    /// not one of them.
    function _countRegistration(Token calldata _t, address _vault) private {
        (bool ok, bytes memory data) = _vault.staticcall(
            abi.encodeWithSignature("canonicalToBridged(uint256,address)", _t.srcChainId, _t.ctoken)
        );
        assertTrue(ok && data.length == 32, "the vault does not answer canonicalToBridged");
        if (abi.decode(data, (address)) != _t.btoken) ++_notRegisteredInVault;
    }

    // ---------------------------------------------------------------
    // Fixtures
    // ---------------------------------------------------------------

    function _l1() private pure returns (Network memory) {
        return Network({
            name: "Ethereum",
            envVar: "L1_FORK_URL",
            fixture: "test/shared/vault/fixtures/bridged_tokens_l1.json",
            chainId: 1,
            erc20Vault: L1.ERC20_VAULT,
            erc721Vault: L1.ERC721_VAULT,
            erc1155Vault: L1.ERC1155_VAULT
        });
    }

    function _l2() private pure returns (Network memory) {
        return Network({
            name: "Taiko",
            envVar: "L2_FORK_URL",
            fixture: "test/shared/vault/fixtures/bridged_tokens_l2.json",
            chainId: 167_000,
            erc20Vault: L2.ERC20_VAULT,
            erc721Vault: L2.ERC721_VAULT,
            erc1155Vault: L2.ERC1155_VAULT
        });
    }

    /// @dev Reads the tokens of `_kind` from a fixture.
    function _tokens(
        string memory _json,
        Kind _kind
    )
        private
        view
        returns (Token[] memory tokens_)
    {
        uint256 total;
        while (vm.keyExistsJson(_json, _key(total, ""))) {
            ++total;
        }
        assertTrue(total != 0, "empty fixture");

        tokens_ = new Token[](total);
        uint256 n;
        for (uint256 i; i < total; ++i) {
            string memory kind = vm.parseJsonString(_json, _key(i, ".kind"));
            Kind parsed;
            if (_equal(kind, "erc20")) parsed = Kind.ERC20;
            else if (_equal(kind, "erc721")) parsed = Kind.ERC721;
            else if (_equal(kind, "erc1155")) parsed = Kind.ERC1155;
            else revert(string.concat("unknown kind in the fixture: ", kind));
            if (parsed != _kind) continue;

            Token memory t;
            t.kind = parsed;
            t.btoken = vm.parseJsonAddress(_json, _key(i, ".btoken"));
            t.ctoken = vm.parseJsonAddress(_json, _key(i, ".ctoken"));
            t.srcChainId = vm.parseJsonUint(_json, _key(i, ".srcChainId"));
            t.impl = vm.parseJsonAddress(_json, _key(i, ".impl"));
            t.owner = vm.parseJsonAddress(_json, _key(i, ".owner"));
            if (parsed == Kind.ERC20) {
                t.holders = vm.parseJsonAddressArray(_json, _key(i, ".holders"));
            } else if (parsed == Kind.ERC721) {
                t.tokenIds = vm.parseJsonUintArray(_json, _key(i, ".tokenIds"));
            } else {
                // Pairs of a holder and a token id.
                uint256 pairs;
                while (vm.keyExistsJson(_json, _pairKey(i, pairs, ""))) {
                    ++pairs;
                }
                t.holders = new address[](pairs);
                t.tokenIds = new uint256[](pairs);
                for (uint256 j; j < pairs; ++j) {
                    t.holders[j] = vm.parseJsonAddress(_json, _pairKey(i, j, "[0]"));
                    t.tokenIds[j] = vm.parseJsonUint(_json, _pairKey(i, j, "[1]"));
                }
            }
            tokens_[n++] = t;
        }
        assembly {
            mstore(tokens_, n)
        }
    }

    function _key(uint256 _index, string memory _field) private pure returns (string memory) {
        return string.concat(".tokens[", vm.toString(_index), "]", _field);
    }

    function _pairKey(
        uint256 _index,
        uint256 _pair,
        string memory _field
    )
        private
        pure
        returns (string memory)
    {
        return string.concat(_key(_index, ".holderIds["), vm.toString(_pair), "]", _field);
    }

    function _equal(string memory _a, string memory _b) private pure returns (bool) {
        return keccak256(bytes(_a)) == keccak256(bytes(_b));
    }

    /// @dev The reason a token failed: the message of a revert string (`Error(string)`) or of a
    /// failed assertion (forge's `CheatcodeError(string)`), and the raw revert data otherwise.
    function _reason(bytes memory _revertData) private pure returns (string memory) {
        if (_revertData.length < 68) return vm.toString(_revertData);
        bytes4 selector = bytes4(_revertData);
        if (
            selector != bytes4(keccak256("Error(string)"))
                && selector != bytes4(keccak256("CheatcodeError(string)"))
        ) {
            return vm.toString(_revertData);
        }
        bytes memory payload = new bytes(_revertData.length - 4);
        for (uint256 i; i < payload.length; ++i) {
            payload[i] = _revertData[i + 4];
        }
        return abi.decode(payload, (string));
    }
}
