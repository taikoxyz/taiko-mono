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
import { Proposal0030Tokens } from "script/layer1/proposals/Proposal0030Tokens.sol";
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
/// `init2()`. The tokens are the ones `Proposal0030Tokens` lists, which also says which of the
/// two an ERC20 needs; everything else is read from the fork.
/// @dev Skipped unless `L1_FORK_URL` / `L2_FORK_URL` are set, because CI configures no RPC
/// endpoints. The forks are taken at the latest block, so that an endpoint without archive state
/// will do. The chain may have moved since the lists were written: a token that is not listed is
/// not tested, and a token whose owner or initializer version is no longer what its list says
/// fails. Run with:
///
///   L1_FORK_URL=<l1 rpc> L2_FORK_URL=<l2 rpc> \
///     FOUNDRY_PROFILE=shared forge test --match-path test/shared/vault/BridgedTokenUpgradeFork.t.sol -j 1 -vv
///
/// `-j 1` runs the six tests one after the other: together they make about 10,000 requests, which
/// a public endpoint may refuse when they come from several tests at once.
/// @dev Before a token is upgraded, its vault mints a holding of it to a holder of this test, on
/// the implementation the token runs today, and the holder approves an operator. What is then
/// compared before and after the upgrade:
/// - what its view functions answer, including the balance and the approvals of that holder. This
///   is how the content of its mappings is covered;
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
        // If it answered before, it must answer the same after. A revert before means the old
        // implementation does not have the function: then it must answer after, and the run logs
        // which implementation lacks it. What the function reads is still compared, as raw
        // storage.
        EQUAL_IF_ANSWERED
    }

    struct Network {
        string name;
        string envVar;
        uint256 chainId;
        // The owner of every bridged token on the chain.
        address tokenOwner;
        address erc20Vault;
        address erc721Vault;
        address erc1155Vault;
    }

    /// @dev A bridged token `Proposal0030Tokens` lists, with the initializer version its list
    /// says it is at.
    struct Token {
        Kind kind;
        address btoken;
        uint8 version;
    }

    /// @dev What is the same for all tokens of a kind on a chain.
    struct Run {
        address vault;
        address newImpl;
        address tokenOwner;
    }

    /// @dev The holding the vault mints to `holder` before the upgrade: `amount` of an ERC20, the
    /// token `id` of an ERC721 or `amount` of the token `id` of an ERC1155. `operator` is approved
    /// by the holder. Nothing is minted of a token that is paused or that was replaced.
    struct Seed {
        bool minted;
        address holder;
        uint256 holderKey;
        address operator;
        uint256 id;
        uint256 amount;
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

    /// @dev How often a token is checked when a request to the endpoint fails in transit.
    uint256 private constant _MAX_ATTEMPTS = 3;

    string private constant _NOT_OWNER = "Ownable: caller is not the owner";

    // What happened to the tokens that passed, for the summary a run logs.
    uint256 private _upgradedWithInit2;
    uint256 private _upgradedWithoutCall;
    uint256 private _paused;
    uint256 private _migratingOut;
    uint256 private _notRegisteredInVault;
    uint256 private _fullScans;
    uint256 private _retries;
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
    function upgradeAndCheck(Token calldata _t, Run calldata _r, bool _fullScan) external {
        require(msg.sender == address(this), "only this test");
        address token = _t.btoken;
        _assertUpgradeableERC1967Proxy(token, _r);
        _assertOnlyOwnerUpgrades(token, _r, false);

        // A holding and approvals to carry through the upgrade, made by the implementation the
        // token runs today.
        Seed memory seed = _seed(_t, _r.vault);
        Snapshot memory snapshot = _snapshot(_t, _r.vault, seed, _fullScan);

        bool withInit2 = _upgrade(_t, _r);

        // The token runs the new implementation, still as an ERC-1967 proxy...
        assertEq(
            vm.load(token, _IMPLEMENTATION_SLOT),
            bytes32(uint256(uint160(_r.newImpl))),
            "implementation slot"
        );
        assertEq(EssentialContract(token).impl(), _r.newImpl, "impl()");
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
        _assertOnlyOwnerUpgrades(token, _r, true);
        vm.prank(_r.tokenOwner);
        vm.expectRevert(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector);
        BridgedTokenBase(token).upgradeBeaconTo(_r.vault);

        // It still works: for its holder, for the operator and with the vault.
        if (_t.kind == Kind.ERC20) _exerciseERC20(token, _r.vault, seed);
        else if (_t.kind == Kind.ERC721) _exerciseERC721(token, _r.vault, seed);
        else _exerciseERC1155(token, _r.vault, seed);

        if (withInit2) ++_upgradedWithInit2;
        else ++_upgradedWithoutCall;
        if (_fullScan) ++_fullScans;
        _countNotAnsweredBefore(snapshot.probes, snapshot.answers, snapshot.impl);
        _countRegistration(token, _r.vault);
    }

    /// @dev The token is an ERC-1967 proxy with an implementation of its own and no beacon, it is
    /// the bridged token of a token on another chain, and its owner is the owner every bridged
    /// token of the chain has.
    function _assertUpgradeableERC1967Proxy(address _token, Run calldata _r) private view {
        address impl = address(uint160(uint256(vm.load(_token, _IMPLEMENTATION_SLOT))));
        assertTrue(impl.code.length != 0, "no implementation");
        assertTrue(impl != _r.newImpl, "already on the new implementation");
        assertEq(vm.load(_token, _BEACON_SLOT), bytes32(0), "has a beacon");
        assertEq(vm.load(_token, _ADMIN_SLOT), bytes32(0), "has an admin");

        (address ctoken, uint256 srcChainId) = BridgedERC20(_token).canonical();
        assertTrue(ctoken != address(0), "no canonical token");
        assertTrue(srcChainId != 0 && srcChainId != block.chainid, "canonical chain");

        assertEq(EssentialContract(_token).owner(), _r.tokenOwner, "owner");
    }

    /// @dev Has the vault mint a holding of the token to a holder, who approves an operator, on
    /// the implementation the token runs before the upgrade.
    function _seed(Token calldata _t, address _vault) private returns (Seed memory seed_) {
        address token = _t.btoken;
        (seed_.holder, seed_.holderKey) = makeAddrAndKey("holder of a bridged token");
        seed_.operator = makeAddr("operator of a bridged token");
        // A token id nobody holds.
        seed_.id = uint256(keccak256(abi.encode("BridgedTokenUpgradeFork", token)));
        seed_.amount = _t.kind == Kind.ERC20 ? 1000 : _t.kind == Kind.ERC721 ? 1 : 5;

        if (EssentialContract(token).paused()) return seed_;
        if (_t.kind == Kind.ERC20 && _isMigratingOut(token)) return seed_;

        if (_t.kind == Kind.ERC20) {
            assertEq(IERC20(token).balanceOf(seed_.holder), 0, "the holder holds the token already");
            vm.prank(_vault);
            BridgedERC20(token).mint(seed_.holder, seed_.amount);
            vm.prank(seed_.holder);
            IERC20(token).approve(seed_.operator, 300);
        } else if (_t.kind == Kind.ERC721) {
            vm.expectRevert();
            IERC721(token).ownerOf(seed_.id);
            vm.prank(_vault);
            BridgedERC721(token).mint(seed_.holder, seed_.id);
            vm.startPrank(seed_.holder);
            IERC721(token).approve(_vault, seed_.id);
            IERC721(token).setApprovalForAll(seed_.operator, true);
            vm.stopPrank();
        } else {
            assertEq(IERC1155(token).balanceOf(seed_.holder, seed_.id), 0, "token id in use");
            vm.prank(_vault);
            BridgedERC1155(token).mintBatch(seed_.holder, _one(seed_.id), _one(seed_.amount));
            vm.prank(seed_.holder);
            IERC1155(token).setApprovalForAll(seed_.operator, true);
        }
        seed_.minted = true;
    }

    /// @dev Whether an ERC20 was replaced by another bridged token, so that it is no longer
    /// minted. An implementation that does not answer is one from before tokens could be replaced.
    function _isMigratingOut(address _token) private view returns (bool) {
        Answer memory to = _staticcall(_token, abi.encodeWithSignature("migratingAddress()"));
        Answer memory inbound = _staticcall(_token, abi.encodeWithSignature("migratingInbound()"));
        if (!to.ok || !inbound.ok) return false;
        return abi.decode(to.data, (address)) != address(0) && !abi.decode(inbound.data, (bool));
    }

    /// @dev What the token answers and what its storage holds before the upgrade.
    function _snapshot(
        Token calldata _t,
        address _vault,
        Seed memory _seed_,
        bool _fullScan
    )
        private
        view
        returns (Snapshot memory snapshot_)
    {
        address token = _t.btoken;
        snapshot_.impl = address(uint160(uint256(vm.load(token, _IMPLEMENTATION_SLOT))));
        snapshot_.probes = _probes(_t.kind, _vault, _seed_);
        snapshot_.answers = _ask(token, snapshot_.probes);
        snapshot_.slots = _slots(_t.kind, _fullScan);
        snapshot_.values = _load(token, snapshot_.slots);
        snapshot_.domainSeparator =
            _staticcall(token, abi.encodeCall(BridgedERC20V2.DOMAIN_SEPARATOR, ()));
        if (_fullScan) _logNonZeroSlots(token, snapshot_.impl, snapshot_.slots, snapshot_.values);
    }

    /// @dev Upgrades the token as its owner, the way its list in `Proposal0030Tokens` says, and
    /// checks that the transaction wrote no storage slot of the token other than the ones the
    /// upgrade is meant to write.
    /// @return withInit2_ Whether `init2()` was called as part of the upgrade.
    function _upgrade(Token calldata _t, Run calldata _r) private returns (bool withInit2_) {
        address token = _t.btoken;
        // OZ `_initialized` is the lowest byte of slot 0. An ERC20 that has not run `init2()` is
        // at version 1, one that has is at version 2, and an NFT is at version 1.
        uint8 version = uint8(uint256(vm.load(token, bytes32(_SLOT_INITIALIZED))));
        assertEq(version, _t.version, "initializer version is not the one of its list");
        withInit2_ = _t.kind == Kind.ERC20 && version == 1;
        bytes32 eip712Name = vm.load(token, bytes32(_SLOT_EIP712_NAME));

        vm.record();
        vm.prank(_r.tokenOwner);
        if (withInit2_) {
            BridgedERC20V2(token)
                .upgradeToAndCall(_r.newImpl, abi.encodeCall(BridgedERC20V2.init2, ()));
        } else {
            EssentialContract(token).upgradeTo(_r.newImpl);
        }
        (, bytes32[] memory writes) = vm.accesses(token);

        assertTrue(writes.length != 0, "nothing written");
        for (uint256 i; i < writes.length; ++i) {
            if (writes[i] == _IMPLEMENTATION_SLOT) continue;
            assertTrue(
                withInit2_ && _isWrittenByInit2(token, uint256(writes[i]), eip712Name),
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
        Kind _kind,
        address _vault,
        Seed memory _seed_
    )
        private
        pure
        returns (Probe[] memory probes_)
    {
        probes_ = new Probe[](24);
        uint256 n;
        address holder = _seed_.holder;
        address operator = _seed_.operator;
        uint256 id = _seed_.id;

        // What every bridged token has.
        probes_[n++] = _probe("owner", abi.encodeCall(OwnableUpgradeable.owner, ()));
        probes_[n++] =
            _optional("pendingOwner", abi.encodeCall(Ownable2StepUpgradeable.pendingOwner, ()));
        probes_[n++] = _probe("paused", abi.encodeCall(EssentialContract.paused, ()));
        probes_[n++] = _probe("canonical", abi.encodeCall(BridgedERC20.canonical, ()));
        probes_[n++] = _optional("srcToken", abi.encodeWithSignature("srcToken()"));
        probes_[n++] = _optional("srcChainId", abi.encodeWithSignature("srcChainId()"));

        if (_kind == Kind.ERC20) {
            probes_[n++] = _probe("name", abi.encodeCall(IERC20Metadata.name, ()));
            probes_[n++] = _probe("symbol", abi.encodeCall(IERC20Metadata.symbol, ()));
            probes_[n++] = _probe("decimals", abi.encodeCall(BridgedERC20.decimals, ()));
            probes_[n++] = _probe("totalSupply", abi.encodeCall(IERC20.totalSupply, ()));
            probes_[n++] =
                _optional("migratingAddress", abi.encodeWithSignature("migratingAddress()"));
            probes_[n++] =
                _optional("migratingInbound", abi.encodeWithSignature("migratingInbound()"));
            probes_[n++] = _probe("balanceOf(vault)", abi.encodeCall(IERC20.balanceOf, (_vault)));
            probes_[n++] = _probe("balanceOf(holder)", abi.encodeCall(IERC20.balanceOf, (holder)));
            probes_[n++] = _probe("allowance", abi.encodeCall(IERC20.allowance, (holder, operator)));
            // Only a `BridgedERC20V2` has permit nonces.
            probes_[n++] = _optional("nonces", abi.encodeCall(BridgedERC20V2.nonces, (holder)));
        } else if (_kind == Kind.ERC721) {
            probes_[n++] = _probe("name", abi.encodeCall(IERC721Metadata.name, ()));
            probes_[n++] = _probe("symbol", abi.encodeCall(IERC721Metadata.symbol, ()));
            probes_[n++] = _probe("balanceOf(vault)", abi.encodeCall(IERC721.balanceOf, (_vault)));
            probes_[n++] = _probe("balanceOf(holder)", abi.encodeCall(IERC721.balanceOf, (holder)));
            probes_[n++] = _probe(
                "isApprovedForAll", abi.encodeCall(IERC721.isApprovedForAll, (holder, operator))
            );
            // Of a token id that exists only if the vault could mint it before the upgrade.
            if (_seed_.minted) {
                probes_[n++] = _probe("ownerOf", abi.encodeCall(IERC721.ownerOf, (id)));
                probes_[n++] = _probe("getApproved", abi.encodeCall(IERC721.getApproved, (id)));
                probes_[n++] = _optional("tokenURI", abi.encodeCall(BridgedERC721.tokenURI, (id)));
            }
        } else {
            // `name` and `symbol` are optional for an ERC1155.
            probes_[n++] = _optional("name", abi.encodeWithSignature("name()"));
            probes_[n++] = _optional("symbol", abi.encodeWithSignature("symbol()"));
            probes_[n++] =
                _probe("balanceOf(vault)", abi.encodeCall(IERC1155.balanceOf, (_vault, id)));
            probes_[n++] =
                _probe("balanceOf(holder)", abi.encodeCall(IERC1155.balanceOf, (holder, id)));
            probes_[n++] = _probe(
                "isApprovedForAll", abi.encodeCall(IERC1155.isApprovedForAll, (holder, operator))
            );
            probes_[n++] = _optional("uri", abi.encodeCall(IERC1155MetadataURI.uri, (id)));
        }

        // Trim to what was filled in.
        assembly {
            mstore(probes_, n)
        }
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
            string memory what = _questions[i].what;
            assertTrue(_after[i].ok, string.concat(what, " reverts after the upgrade"));
            if (_before[i].ok) {
                assertEq(_after[i].data, _before[i].data, string.concat(what, " changed"));
            } else {
                assertTrue(
                    _questions[i].mode == Mode.EQUAL_IF_ANSWERED,
                    string.concat(what, " reverted before the upgrade")
                );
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
    function _assertDeclaredSlotsCoverImplementation(Kind _kind, Run memory _r) private {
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
        address token = address(new ERC1967Proxy(_r.newImpl, init));
        vm.startPrank(_r.vault);
        if (_kind == Kind.ERC20) {
            BridgedERC20V2(token).mint(holder, 1);
            BridgedERC20V2(token).changeMigrationStatus(canonical, true);
        } else if (_kind == Kind.ERC721) {
            BridgedERC721(token).mint(holder, 1);
        } else {
            BridgedERC1155(token).mintBatch(holder, _one(1), _one(1));
        }
        vm.stopPrank();
        vm.startPrank(holder);
        if (_kind == Kind.ERC20) IERC20(token).approve(_r.vault, 1);
        else if (_kind == Kind.ERC721) IERC721(token).approve(_r.vault, 1);
        if (_kind == Kind.ERC721) IERC721(token).setApprovalForAll(_r.vault, true);
        else if (_kind == Kind.ERC1155) IERC1155(token).setApprovalForAll(_r.vault, true);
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

    /// @dev The vault and a stranger cannot upgrade the token. Before the upgrade the reason
    /// depends on the implementation the token runs; after, it is the new one's.
    function _assertOnlyOwnerUpgrades(
        address _token,
        Run calldata _r,
        bool _upgraded
    )
        private
    {
        address[2] memory callers = [_r.vault, makeAddr("not the owner of the token")];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            if (_upgraded) vm.expectRevert(bytes(_NOT_OWNER));
            else vm.expectRevert();
            EssentialContract(_token).upgradeTo(_r.newImpl);

            vm.prank(callers[i]);
            if (_upgraded) vm.expectRevert(bytes(_NOT_OWNER));
            else vm.expectRevert();
            EssentialContract(_token).upgradeToAndCall(_r.newImpl, "");
        }
    }

    // ---------------------------------------------------------------
    // The token still works
    // ---------------------------------------------------------------

    function _exerciseERC20(address _token, address _vault, Seed memory _seed_) private {
        BridgedERC20V2 token = BridgedERC20V2(_token);
        assertEq(token.erc20Vault(), _vault, "bound to another vault");
        address stranger = makeAddr("recipient of a bridged token");
        assertEq(token.balanceOf(stranger), 0, "the recipient holds the token already");

        if (!_seed_.minted) {
            // A paused token stays paused and a token that was replaced stays replaced: the vault
            // cannot mint either, after the upgrade as before.
            vm.prank(_vault);
            if (token.paused()) {
                ++_paused;
                vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
            } else {
                ++_migratingOut;
                assertTrue(token.isMigratingOut(), "neither paused nor replaced");
                vm.expectRevert(BridgedERC20.BTOKEN_MINT_DISALLOWED.selector);
            }
            token.mint(stranger, 1);
            return;
        }

        address holder = _seed_.holder;
        uint256 supply = token.totalSupply();
        uint256 vaultBalance = token.balanceOf(_vault);

        // The holder moves what the vault minted before the upgrade, and gets it back.
        vm.prank(holder);
        assertTrue(token.transfer(stranger, 1), "transfer");
        assertEq(token.balanceOf(holder), _seed_.amount - 1, "balance after transfer");
        assertEq(token.balanceOf(stranger), 1, "balance of the recipient");
        vm.prank(stranger);
        assertTrue(token.transfer(holder, 1), "transfer back");

        // The operator spends the allowance the holder gave it before the upgrade.
        vm.prank(_seed_.operator);
        assertTrue(token.transferFrom(holder, _vault, 300), "transferFrom");
        assertEq(token.allowance(holder, _seed_.operator), 0, "allowance after transferFrom");

        // The holder permits a spender, who spends that allowance.
        _permitAndSpend(token, _vault, _seed_, 400);

        // The vault, known to the new implementation by its address, burns what it was handed,
        // the way it does for a transfer to the other chain...
        vm.prank(holder);
        assertTrue(token.transfer(_vault, 300), "transfer to the vault");
        assertEq(token.balanceOf(holder), 0, "balance of the holder in the end");
        vm.prank(_vault);
        token.burn(_seed_.amount);
        assertEq(token.balanceOf(_vault), vaultBalance, "balance of the vault after burn");
        assertEq(token.totalSupply(), supply - _seed_.amount, "total supply after burn");

        // ...and mints.
        vm.prank(_vault);
        token.mint(stranger, 7);
        assertEq(token.balanceOf(stranger), 7, "minted balance");
        assertEq(token.totalSupply(), supply - _seed_.amount + 7, "total supply after mint");

        // Nobody else mints.
        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.mint(stranger, 1);
    }

    /// @dev The holder signs a permit for a spender, who hands `_value` to the vault with it.
    function _permitAndSpend(
        BridgedERC20V2 _token,
        address _vault,
        Seed memory _seed_,
        uint256 _value
    )
        private
    {
        address holder = _seed_.holder;
        address spender = makeAddr("spender of a bridged token");
        assertEq(_token.allowance(holder, spender), 0, "the spender has an allowance already");
        uint256 nonce = _token.nonces(holder);
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                ),
                holder,
                spender,
                _value,
                nonce,
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(
            _seed_.holderKey,
            keccak256(abi.encodePacked("\x19\x01", _token.DOMAIN_SEPARATOR(), structHash))
        );

        _token.permit(holder, spender, _value, deadline, v, r, s);
        assertEq(_token.allowance(holder, spender), _value, "allowance after permit");
        assertEq(_token.nonces(holder), nonce + 1, "nonce after permit");

        vm.prank(spender);
        assertTrue(_token.transferFrom(holder, _vault, _value), "transferFrom with a permit");
    }

    function _exerciseERC721(address _token, address _vault, Seed memory _seed_) private {
        BridgedERC721 token = BridgedERC721(_token);
        assertEq(token.erc721Vault(), _vault, "bound to another vault");
        address stranger = makeAddr("recipient of a bridged token");
        uint256 id = _seed_.id;
        // Another token id nobody holds.
        uint256 newId = id ^ 1;
        vm.expectRevert("ERC721: invalid token ID");
        token.ownerOf(newId);

        if (!_seed_.minted) {
            // A paused token stays paused: the vault cannot mint it, after the upgrade as before.
            ++_paused;
            assertTrue(token.paused(), "not minted although not paused");
            vm.prank(_vault);
            vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
            token.mint(stranger, newId);
            return;
        }

        address holder = _seed_.holder;
        uint256 vaultBalance = token.balanceOf(_vault);

        // The holder moves the token the vault minted before the upgrade, and gets it back.
        vm.prank(holder);
        token.transferFrom(holder, stranger, id);
        assertEq(token.ownerOf(id), stranger, "holder after transfer");
        vm.prank(stranger);
        token.transferFrom(stranger, holder, id);
        assertEq(token.ownerOf(id), holder, "holder after transfer back");

        // The operator the holder approved before the upgrade hands the token to the vault, which,
        // known to the new implementation by its address, burns it, the way it does for a
        // transfer to the other chain...
        vm.prank(_seed_.operator);
        token.transferFrom(holder, _vault, id);
        assertEq(token.ownerOf(id), _vault, "holder after transfer by the operator");
        vm.prank(_vault);
        token.burn(id);
        vm.expectRevert("ERC721: invalid token ID");
        token.ownerOf(id);
        assertEq(token.balanceOf(_vault), vaultBalance, "balance of the vault after burn");
        assertEq(token.balanceOf(holder), 0, "balance of the holder in the end");

        // ...and mints.
        vm.prank(_vault);
        token.mint(stranger, newId);
        assertEq(token.ownerOf(newId), stranger, "holder of the minted token");

        // Nobody else mints or burns.
        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.mint(stranger, id);
        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.burn(newId);
    }

    function _exerciseERC1155(address _token, address _vault, Seed memory _seed_) private {
        BridgedERC1155 token = BridgedERC1155(_token);
        assertEq(token.erc1155Vault(), _vault, "bound to another vault");
        address stranger = makeAddr("recipient of a bridged token");
        uint256 id = _seed_.id;
        uint256 amount = _seed_.amount;
        assertEq(token.balanceOf(stranger, id), 0, "the recipient holds the token already");

        if (!_seed_.minted) {
            // A paused token stays paused: the vault cannot mint it, after the upgrade as before.
            ++_paused;
            assertTrue(token.paused(), "not minted although not paused");
            vm.prank(_vault);
            vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
            token.mintBatch(stranger, _one(id), _one(amount));
            return;
        }

        address holder = _seed_.holder;
        uint256 vaultBalance = token.balanceOf(_vault, id);

        // The holder moves what the vault minted before the upgrade, and gets it back.
        vm.prank(holder);
        token.safeTransferFrom(holder, stranger, id, 1, "");
        assertEq(token.balanceOf(holder, id), amount - 1, "balance after transfer");
        assertEq(token.balanceOf(stranger, id), 1, "balance of the recipient");
        vm.prank(stranger);
        token.safeTransferFrom(stranger, holder, id, 1, "");

        // The operator the holder approved before the upgrade hands the tokens to the vault,
        // which, known to the new implementation by its address, burns them, the way it does for
        // a transfer to the other chain...
        vm.prank(_seed_.operator);
        token.safeTransferFrom(holder, _vault, id, amount, "");
        assertEq(token.balanceOf(_vault, id), vaultBalance + amount, "balance of the vault");
        vm.prank(_vault);
        token.burn(id, amount);
        assertEq(token.balanceOf(_vault, id), vaultBalance, "balance of the vault after burn");
        assertEq(token.balanceOf(holder, id), 0, "balance of the holder in the end");

        // ...and mints.
        vm.prank(_vault);
        token.mintBatch(stranger, _one(id), _one(7));
        assertEq(token.balanceOf(stranger, id), 7, "minted balance");

        // Nobody else mints or burns.
        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.mintBatch(stranger, _one(id), _one(1));
        vm.prank(stranger);
        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
        token.burn(id, 1);
    }

    // ---------------------------------------------------------------
    // All tokens of a kind on a chain
    // ---------------------------------------------------------------

    function _upgradeAll(Network memory _network, Kind _kind) private {
        string memory url = vm.envOr(_network.envVar, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, string.concat(_network.envVar, " is not set"));
            return;
        }
        Token[] memory tokens = _tokens(_network.chainId, _kind);
        if (tokens.length == 0) {
            vm.skip(true, string.concat("no such bridged token on ", _network.name));
            return;
        }

        // At the latest block: an endpoint without archive state serves no other.
        vm.createSelectFork(url);
        assertEq(block.chainid, _network.chainId, "fork of another chain");

        // One new implementation for all tokens of the kind, bound to the vault proxy.
        Run memory run;
        run.tokenOwner = _network.tokenOwner;
        if (_kind == Kind.ERC20) {
            run.vault = _network.erc20Vault;
            run.newImpl = address(new BridgedERC20V2(run.vault));
        } else if (_kind == Kind.ERC721) {
            run.vault = _network.erc721Vault;
            run.newImpl = address(new BridgedERC721(run.vault));
        } else {
            run.vault = _network.erc1155Vault;
            run.newImpl = address(new BridgedERC1155(run.vault));
        }
        assertTrue(run.vault.code.length != 0, "no vault");
        assertTrue(run.tokenOwner.code.length != 0, "the owner of the tokens is not a contract");
        _assertDeclaredSlotsCoverImplementation(_kind, run);

        string memory scan = vm.envOr("BRIDGED_TOKEN_FORK_FULL_SCAN", string("implementation"));
        uint256 failures;
        for (uint256 i; i < tokens.length; ++i) {
            address impl =
                address(uint160(uint256(vm.load(tokens[i].btoken, _IMPLEMENTATION_SLOT))));
            if (_tokensPerImpl[impl]++ == 0) _impls.push(impl);
            // By default, the first token of every implementation that is live gets a full scan.
            bool fullScan = _equal(scan, "all") || (!_equal(scan, "none") && !_implScanned[impl]);

            // A request to the endpoint that fails in transit says nothing about the token: the
            // token is checked again, a limited number of times. Anything else fails it.
            for (uint256 attempt = 1;; ++attempt) {
                try this.upgradeAndCheck(tokens[i], run, fullScan) {
                    _implScanned[impl] = true;
                    break;
                } catch (bytes memory reason) {
                    string memory why = _reason(reason);
                    if (attempt < _MAX_ATTEMPTS && _isTransportError(why)) {
                        ++_retries;
                        continue;
                    }
                    ++failures;
                    console2.log("FAILED", tokens[i].btoken, "on implementation", impl);
                    console2.log("      ", why);
                    break;
                }
            }
        }

        _logSummary(_network, tokens.length, failures);
        assertEq(failures, 0, "bridged tokens that do not survive the upgrade, see the log");
        assertEq(_upgradedWithInit2 + _upgradedWithoutCall, tokens.length, "tokens checked");
    }

    function _logSummary(
        Network memory _network,
        uint256 _total,
        uint256 _failures
    )
        private
        view
    {
        console2.log(_network.name, "block", block.number);
        console2.log("  tokens listed:                   ", _total);
        console2.log("  failed:                          ", _failures);
        console2.log("  upgraded with upgradeTo:         ", _upgradedWithoutCall);
        console2.log("  upgraded with upgradeToAndCall and init2:", _upgradedWithInit2);
        console2.log("  paused:                          ", _paused);
        console2.log("  migrating out:                   ", _migratingOut);
        console2.log("  no longer registered in the vault:", _notRegisteredInVault);
        console2.log("  full storage scans:              ", _fullScans);
        console2.log("  checks repeated after a failed request:", _retries);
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
            if (_before[i].ok) continue;
            string memory key = string.concat(_questions[i].what, " on ", vm.toString(_impl));
            if (_notAnsweredBefore[key]++ == 0) _notAnsweredBeforeKeys.push(key);
        }
    }

    /// @dev Counts the tokens the vault no longer mints, because another bridged token replaced
    /// them. The vaults live on the forks answer `canonicalToBridged`; a vault that does not is
    /// not one of them.
    function _countRegistration(address _token, address _vault) private {
        (address ctoken, uint256 srcChainId) = BridgedERC20(_token).canonical();
        (bool ok, bytes memory data) = _vault.staticcall(
            abi.encodeWithSignature("canonicalToBridged(uint256,address)", srcChainId, ctoken)
        );
        assertTrue(ok && data.length == 32, "the vault does not answer canonicalToBridged");
        if (abi.decode(data, (address)) != _token) ++_notRegisteredInVault;
    }

    // ---------------------------------------------------------------
    // The chains and their tokens
    // ---------------------------------------------------------------

    function _l1() private pure returns (Network memory) {
        return Network({
            name: "Ethereum",
            envVar: "L1_FORK_URL",
            chainId: 1,
            tokenOwner: L1.DAO_CONTROLLER,
            erc20Vault: L1.ERC20_VAULT,
            erc721Vault: L1.ERC721_VAULT,
            erc1155Vault: L1.ERC1155_VAULT
        });
    }

    function _l2() private pure returns (Network memory) {
        return Network({
            name: "Taiko",
            envVar: "L2_FORK_URL",
            chainId: 167_000,
            tokenOwner: L2.DELEGATE_CONTROLLER,
            erc20Vault: L2.ERC20_VAULT,
            erc721Vault: L2.ERC721_VAULT,
            erc1155Vault: L2.ERC1155_VAULT
        });
    }

    /// @dev The tokens of `_kind` that `Proposal0030Tokens` lists for a chain, each with the
    /// initializer version its list says it is at.
    function _tokens(
        uint256 _chainId,
        Kind _kind
    )
        private
        pure
        returns (Token[] memory tokens_)
    {
        bool l1 = _chainId == 1;
        address[] memory v1;
        address[] memory v2;
        if (_kind == Kind.ERC20) {
            v1 = l1 ? Proposal0030Tokens.l1Erc20V1() : Proposal0030Tokens.l2Erc20V1();
            v2 = l1 ? Proposal0030Tokens.l1Erc20V2() : Proposal0030Tokens.l2Erc20V2();
        } else if (_kind == Kind.ERC721) {
            v1 = l1 ? Proposal0030Tokens.l1Erc721() : Proposal0030Tokens.l2Erc721();
        } else if (!l1) {
            // Ethereum has no bridged ERC1155.
            v1 = Proposal0030Tokens.l2Erc1155();
        }

        tokens_ = new Token[](v1.length + v2.length);
        for (uint256 i; i < v1.length; ++i) {
            tokens_[i] = Token(_kind, v1[i], 1);
        }
        for (uint256 i; i < v2.length; ++i) {
            tokens_[v1.length + i] = Token(_kind, v2[i], 2);
        }
    }

    function _one(uint256 _value) private pure returns (uint256[] memory array_) {
        array_ = new uint256[](1);
        array_[0] = _value;
    }

    /// @dev Whether a token failed because a request of the fork to its endpoint did, which
    /// forge reports as a failed cheatcode that names the request.
    function _isTransportError(string memory _why) private pure returns (bool) {
        return _contains(_why, "error sending request") || _contains(_why, "failed to get ");
    }

    function _contains(string memory _text, string memory _part) private pure returns (bool) {
        bytes memory text = bytes(_text);
        bytes memory part = bytes(_part);
        if (part.length > text.length) return false;
        for (uint256 i; i <= text.length - part.length; ++i) {
            bool matches = true;
            for (uint256 j; j < part.length && matches; ++j) {
                matches = text[i + j] == part[j];
            }
            if (matches) return true;
        }
        return false;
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
