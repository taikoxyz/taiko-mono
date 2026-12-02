// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Proposal0030AHarness,
    Proposal0030BHarness,
    Proposal0030CHarness,
    Proposal0030HarnessBase
} from "./Proposal0030Harness.sol";
import { Test } from "forge-std/src/Test.sol";
import { console2 } from "forge-std/src/console2.sol";
import { Proposal0030Base } from "script/layer1/proposals/Proposal0030Base.sol";
import { Proposal0030Tokens as Tokens } from "script/layer1/proposals/Proposal0030Tokens.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";

/// @notice Rehearses every Proposal0030 part against live mainnet state; never broadcasts.
/// @dev Skipped unless `L1_FORK_URL` / `L2_FORK_URL` are set, because CI configures no RPC
/// endpoints. Run with:
///
///   L1_FORK_URL=<l1 rpc> L2_FORK_URL=https://rpc.mainnet.taiko.xyz \
///     FOUNDRY_PROFILE=layer1 forge test --match-contract Proposal0030ForkTest -vv
///
/// While the implementation constants are placeholders, the three implementations are built from
/// this tree inside each fork with the vault immutables of that chain; once the constants name
/// deployed contracts, those are used and nothing is deployed.
///
/// On L1 the DAO controller executes part A's whole batch, its `sendMessage` included. On L2 each
/// part's message is delivered the way a relayer will deliver it, through `Bridge.processMessage`
/// with the message's own gas limit; only the signal proof is mocked, since a valid proof cannot
/// be synthesised against a fork. A relayed invocation that runs out of gas leaves the message
/// RETRIABLE without reverting, so every test asserts DONE as well as the upgraded state.
///
/// For every proxy the rehearsal checks that the implementation slot moved, that the owner,
/// pause flag, canonical token, name, symbol and (ERC20) decimals, total supply and migration
/// state are unchanged, that every ERC20 ends at initializer version 2 with an EIP-712 domain
/// named after the token. It also checks mint and burn permissions during normal operation.
/// `test_l2_gas_*` measure what each L2 batch costs with every proxy cold.
/// @custom:security-contact security@taiko.xyz
contract Proposal0030ForkTest is Test {
    enum Kind {
        ERC20,
        ERC721,
        ERC1155
    }

    /// @dev Live values read before a batch executes, compared against afterwards.
    struct TokenState {
        address owner;
        bool paused;
        address srcToken;
        uint256 srcChainId;
        string name;
        string symbol;
        uint8 decimals;
        uint256 totalSupply;
        address migratingAddress;
        bool migratingInbound;
        uint8 initVersion;
    }

    bytes32 private constant _IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint256 private constant _TX_GAS_CAP = 16_777_216; // EIP-7825
    address private constant _STRANGER = address(0xBEEF);

    // ---------------------------------------------------------------
    // L1
    // ---------------------------------------------------------------

    /// @notice The DAO controller executes part A's batch: all 22 Ethereum proxies move, keep
    /// their state, and preserve their mint and burn permissions.
    function test_l1_partA_upgradesEveryEthereumProxy() external {
        if (!_forkOrSkip("L1_FORK_URL")) return;
        Proposal0030AHarness harness = new Proposal0030AHarness();
        Proposal0030Base.Implementations memory l1 = _l1Implementations(harness);
        Proposal0030Base.Implementations memory l2 = _placeholderL2Implementations();

        address[] memory erc20s = _concat(Tokens.l1Erc20V1(), Tokens.l1Erc20V2());
        address[] memory erc721s = Tokens.l1Erc721();
        TokenState[] memory erc20Before = _snapshot(erc20s, Kind.ERC20);
        TokenState[] memory erc721Before = _snapshot(erc721s, Kind.ERC721);
        _assertInitVersion(Tokens.l1Erc20V1(), 1);
        _assertInitVersion(Tokens.l1Erc20V2(), 2);

        Controller.Action[] memory actions = harness.exposedBuildAllActions(l1, l2);
        assertEq(actions.length, 23, "22 upgrades + sendMessage");

        vm.prank(L1.DAO);
        MainnetDAOController(payable(L1.DAO_CONTROLLER)).execute(abi.encode(actions));

        _assertUpgraded(erc20s, erc20Before, Kind.ERC20, l1.bridgedErc20, L1.ERC20_VAULT);
        _assertUpgraded(erc721s, erc721Before, Kind.ERC721, l1.bridgedErc721, L1.ERC721_VAULT);
    }

    /// @notice The DAO controller's permissionless dryrun of part A succeeds and rolls back,
    /// which is what `P=0030A pnpm proposal:dryrun:l1` runs.
    function test_l1_partA_dryrunSucceedsAndRollsBack() external {
        if (!_forkOrSkip("L1_FORK_URL")) return;
        Proposal0030AHarness harness = new Proposal0030AHarness();
        Controller.Action[] memory actions = harness.exposedBuildAllActions(
            _l1Implementations(harness), _placeholderL2Implementations()
        );
        address probe = Tokens.l1Erc20V1()[0];
        address implBefore = _implementationOf(probe);

        vm.expectRevert(Controller.DryrunSucceeded.selector);
        Controller(payable(L1.DAO_CONTROLLER)).dryrun(abi.encode(actions));

        assertEq(_implementationOf(probe), implBefore, "dryrun left a write behind");
    }

    // ---------------------------------------------------------------
    // L2
    // ---------------------------------------------------------------

    /// @notice Part A's L2 leg: all 19 Taiko ERC1155 proxies.
    function test_l2_partA_upgradesEveryErc1155Proxy() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        Proposal0030AHarness harness = new Proposal0030AHarness();
        Proposal0030Base.Implementations memory l2 = _l2Implementations(harness);

        address[] memory tokens = Tokens.l2Erc1155();
        TokenState[] memory before = _snapshot(tokens, Kind.ERC1155);

        _relay(harness, l2);

        _assertUpgraded(tokens, before, Kind.ERC1155, l2.bridgedErc1155, L2.ERC1155_VAULT);
    }

    /// @notice Part B: all 32 Taiko ERC20 proxies, 15 of them through `init2()`.
    function test_l2_partB_upgradesEveryErc20Proxy() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        Proposal0030BHarness harness = new Proposal0030BHarness();
        Proposal0030Base.Implementations memory l2 = _l2Implementations(harness);

        address[] memory tokens = _concat(Tokens.l2Erc20V1(), Tokens.l2Erc20V2());
        TokenState[] memory before = _snapshot(tokens, Kind.ERC20);
        _assertInitVersion(Tokens.l2Erc20V1(), 1);
        _assertInitVersion(Tokens.l2Erc20V2(), 2);

        _relay(harness, l2);

        _assertUpgraded(tokens, before, Kind.ERC20, l2.bridgedErc20, L2.ERC20_VAULT);
    }

    /// @notice Part C: all 61 Taiko ERC721 proxies.
    function test_l2_partC_upgradesEveryErc721Proxy() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        Proposal0030CHarness harness = new Proposal0030CHarness();
        Proposal0030Base.Implementations memory l2 = _l2Implementations(harness);

        address[] memory tokens = Tokens.l2Erc721();
        TokenState[] memory before = _snapshot(tokens, Kind.ERC721);

        _relay(harness, l2);

        _assertUpgraded(tokens, before, Kind.ERC721, l2.bridgedErc721, L2.ERC721_VAULT);
    }

    /// @notice The DelegateController's permissionless dryrun of every part succeeds, which is
    /// what `P=0030x pnpm proposal:dryrun:l2` runs.
    function test_l2_dryrunOfEveryPartSucceeds() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        Proposal0030HarnessBase[3] memory parts = _parts();
        for (uint256 i; i < parts.length; ++i) {
            (,, Controller.Action[] memory actions) =
                parts[i].exposedBuildL2Actions(_l2Implementations(parts[i]));
            vm.expectRevert(Controller.DryrunSucceeded.selector);
            Controller(payable(L2.DELEGATE_CONTROLLER)).dryrun(abi.encode(actions));
        }
    }

    /// @notice Gas of part A's L2 batch with every proxy cold, against its message budget.
    function test_l2_gas_partA() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        _measureL2(new Proposal0030AHarness(), "A");
    }

    /// @notice Gas of part B's L2 batch with every proxy cold, against its message budget.
    function test_l2_gas_partB() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        _measureL2(new Proposal0030BHarness(), "B");
    }

    /// @notice Gas of part C's L2 batch with every proxy cold, against its message budget.
    function test_l2_gas_partC() external {
        if (!_forkOrSkip("L2_FORK_URL")) return;
        _measureL2(new Proposal0030CHarness(), "C");
    }

    // ---------------------------------------------------------------
    // Delivery and measurement
    // ---------------------------------------------------------------

    /// @dev Delivers a part's L2 batch as a relayer: `processMessage` from an address other than
    /// `destOwner`, so the invocation receives exactly `gasLimit - getMessageMinGasLimit`.
    function _relay(
        Proposal0030HarnessBase _harness,
        Proposal0030Base.Implementations memory _l2
    )
        private
    {
        IBridge.Message memory message = _harness.exposedBuildL2Message(_l2);
        message.id = 9_300_000;
        message.from = L1.DAO_CONTROLLER;
        message.srcChainId = 1;
        _mockSignalProofs(Bridge(payable(L2.BRIDGE)).hashMessage(message));

        uint256 gasBefore = gasleft();
        vm.prank(_STRANGER);
        (IBridge.Status status, IBridge.StatusReason reason) =
            Bridge(payable(L2.BRIDGE)).processMessage(message, "");
        uint256 used = gasBefore - gasleft();

        assertEq(uint8(status), uint8(IBridge.Status.DONE), "message not DONE");
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_OK), "invocation failed");
        assertLt(used, _TX_GAS_CAP / 2, "processMessage too close to the EIP-7825 cap");
    }

    /// @dev Executes a part's L2 actions exactly as the bridge's invocation does, with the
    /// context mocked, before anything in the test has touched a proxy, and checks the cost
    /// against the invocation budget the message carries.
    function _measureL2(Proposal0030HarnessBase _harness, string memory _part) private {
        Proposal0030Base.Implementations memory l2 = _l2Implementations(_harness);
        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            _harness.exposedBuildL2Actions(l2);
        IBridge.Message memory message = _harness.exposedBuildL2Message(l2);
        uint256 budget =
            gasLimit - Bridge(payable(L2.BRIDGE)).getMessageMinGasLimit(message.data.length);

        vm.mockCall(
            L2.BRIDGE,
            abi.encodeWithSelector(IBridge.context.selector),
            abi.encode(IBridge.Context(bytes32(uint256(1)), L1.DAO_CONTROLLER, 1))
        );
        bytes memory data = abi.encodePacked(executionId, abi.encode(actions));

        vm.prank(L2.BRIDGE);
        uint256 gasBefore = gasleft();
        IMessageInvocable(L2.DELEGATE_CONTROLLER).onMessageInvocation(data);
        uint256 used = gasBefore - gasleft();

        console2.log(string.concat("part ", _part, " at Taiko block"), block.number);
        console2.log(string.concat("part ", _part, " L2 actions"), actions.length);
        console2.log(string.concat("part ", _part, " message data bytes"), message.data.length);
        console2.log(string.concat("part ", _part, " invocation gas used"), used);
        console2.log(string.concat("part ", _part, " invocation gas budget"), budget);
        assertLe(used * 2, budget, "less than 2x headroom in the message gas limit");
    }

    /// @dev Makes the signal service accept any proof for `_msgHash` while still rejecting the
    /// zero app, as the deployed and the latest bridge both require.
    function _mockSignalProofs(bytes32 _msgHash) private {
        address signalService = L2.SIGNAL_SERVICE;
        vm.mockCall(
            signalService,
            abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
            abi.encode(uint256(0))
        );
        vm.mockCall(
            signalService, abi.encodeWithSelector(ISignalService.verifySignalReceived.selector), ""
        );
        vm.mockCallRevert(
            signalService,
            abi.encodeCall(ISignalService.verifySignalReceived, (1, address(0), _msgHash, "")),
            ""
        );
    }

    // ---------------------------------------------------------------
    // State snapshots and assertions
    // ---------------------------------------------------------------

    function _snapshot(
        address[] memory _tokens,
        Kind _kind
    )
        private
        view
        returns (TokenState[] memory states_)
    {
        states_ = new TokenState[](_tokens.length);
        for (uint256 i; i < _tokens.length; ++i) {
            states_[i] = _read(_tokens[i], _kind);
        }
    }

    function _read(address _token, Kind _kind) private view returns (TokenState memory s_) {
        s_.owner = abi.decode(_view(_token, "owner()"), (address));
        s_.paused = abi.decode(_view(_token, "paused()"), (bool));
        (s_.srcToken, s_.srcChainId) = abi.decode(_view(_token, "canonical()"), (address, uint256));
        s_.name = abi.decode(_view(_token, "name()"), (string));
        s_.symbol = abi.decode(_view(_token, "symbol()"), (string));
        s_.initVersion = uint8(uint256(vm.load(_token, bytes32(0))));
        if (_kind == Kind.ERC20) {
            s_.decimals = abi.decode(_view(_token, "decimals()"), (uint8));
            s_.totalSupply = abi.decode(_view(_token, "totalSupply()"), (uint256));
            s_.migratingAddress = abi.decode(_view(_token, "migratingAddress()"), (address));
            s_.migratingInbound = abi.decode(_view(_token, "migratingInbound()"), (bool));
        }
    }

    function _assertUpgraded(
        address[] memory _tokens,
        TokenState[] memory _before,
        Kind _kind,
        address _impl,
        address _vault
    )
        private
    {
        for (uint256 i; i < _tokens.length; ++i) {
            address token = _tokens[i];
            string memory id = vm.toString(token);
            assertEq(_implementationOf(token), _impl, string.concat(id, ": implementation"));

            TokenState memory b = _before[i];
            TokenState memory a = _read(token, _kind);
            assertEq(a.owner, b.owner, string.concat(id, ": owner"));
            assertEq(a.paused, b.paused, string.concat(id, ": paused"));
            assertEq(a.srcToken, b.srcToken, string.concat(id, ": srcToken"));
            assertEq(a.srcChainId, b.srcChainId, string.concat(id, ": srcChainId"));
            assertEq(a.name, b.name, string.concat(id, ": name"));
            assertEq(a.symbol, b.symbol, string.concat(id, ": symbol"));
            assertEq(a.decimals, b.decimals, string.concat(id, ": decimals"));
            assertEq(a.totalSupply, b.totalSupply, string.concat(id, ": totalSupply"));
            assertEq(a.migratingAddress, b.migratingAddress, string.concat(id, ": migrating"));
            assertEq(a.migratingInbound, b.migratingInbound, string.concat(id, ": inbound"));

            if (_kind == Kind.ERC20) {
                assertEq(a.initVersion, 2, string.concat(id, ": init version"));
                _assertPermitDomain(token, a.name);
            } else {
                assertEq(a.initVersion, b.initVersion, string.concat(id, ": init version"));
            }
            if (!a.paused) _assertMintAndBurnPermissions(token, _kind, _vault);
        }
    }

    /// @dev The EIP-712 domain `permit` signs against names the token, as `init` sets it for a
    /// token deployed behind `BridgedERC20V2` and `init2()` for one upgraded from version 1.
    function _assertPermitDomain(address _token, string memory _name) private view {
        (
            ,
            string memory name,
            string memory version,
            uint256 chainId,
            address verifyingContract,,
        ) = BridgedERC20V2(_token).eip712Domain();
        string memory id = vm.toString(_token);
        assertEq(name, _name, string.concat(id, ": EIP-712 name"));
        assertEq(version, "1", string.concat(id, ": EIP-712 version"));
        assertEq(chainId, block.chainid, string.concat(id, ": EIP-712 chain id"));
        assertEq(verifyingContract, _token, string.concat(id, ": EIP-712 contract"));
    }

    /// @dev During normal operation, the vault and ERC20 contract owner are authorised to mint
    /// and burn. An unauthorised holder must fail the permission check even with tokens to burn.
    /// @param _token The upgraded bridged token proxy.
    /// @param _kind The token standard.
    /// @param _vault The vault authorised for this token.
    function _assertMintAndBurnPermissions(
        address _token,
        Kind _kind,
        address _vault
    )
        private
    {
        address holder = makeAddr("Proposal0030 unauthorised holder");
        uint256 tokenId = uint256(keccak256(abi.encode("Proposal0030", _token)));
        if (_kind == Kind.ERC20) {
            BridgedERC20V2 token = BridgedERC20V2(_token);
            // Outbound migration allows holders to burn and disables normal minting.
            if (token.isMigratingOut()) return;

            uint256 vaultBalance = token.balanceOf(_vault);
            uint256 holderBalance = token.balanceOf(holder);

            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            vm.prank(holder);
            token.mint(holder, 1);

            vm.prank(_vault);
            token.mint(holder, 1);
            assertEq(token.balanceOf(holder), holderBalance + 1);

            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            vm.prank(holder);
            token.burn(1);

            vm.prank(holder);
            assertTrue(token.transfer(_vault, 1));
            vm.prank(_vault);
            token.burn(1);
            assertEq(token.balanceOf(_vault), vaultBalance);

            address owner = token.owner();
            uint256 ownerBalance = token.balanceOf(owner);
            vm.prank(owner);
            token.mint(owner, 1);
            assertEq(token.balanceOf(owner), ownerBalance + 1);
            vm.prank(owner);
            token.burn(1);
            assertEq(token.balanceOf(owner), ownerBalance);
        } else if (_kind == Kind.ERC721) {
            BridgedERC721 token = BridgedERC721(_token);
            uint256 vaultBalance = token.balanceOf(_vault);

            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            vm.prank(holder);
            token.mint(holder, tokenId);

            vm.prank(_vault);
            token.mint(holder, tokenId);
            assertEq(token.ownerOf(tokenId), holder);

            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            vm.prank(holder);
            token.burn(tokenId);

            vm.prank(holder);
            token.transferFrom(holder, _vault, tokenId);
            vm.prank(_vault);
            token.burn(tokenId);
            assertEq(token.balanceOf(_vault), vaultBalance);
        } else {
            BridgedERC1155 token = BridgedERC1155(_token);
            uint256 vaultBalance = token.balanceOf(_vault, tokenId);
            uint256 holderBalance = token.balanceOf(holder, tokenId);
            uint256[] memory tokenIds = _one(tokenId);
            uint256[] memory amounts = _one(1);

            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            vm.prank(holder);
            token.mintBatch(holder, tokenIds, amounts);

            vm.prank(_vault);
            token.mintBatch(holder, tokenIds, amounts);
            assertEq(token.balanceOf(holder, tokenId), holderBalance + 1);

            vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
            vm.prank(holder);
            token.burn(tokenId, 1);

            vm.prank(holder);
            token.safeTransferFrom(holder, _vault, tokenId, 1, "");
            vm.prank(_vault);
            token.burn(tokenId, 1);
            assertEq(token.balanceOf(_vault, tokenId), vaultBalance);
        }
    }

    function _assertInitVersion(address[] memory _tokens, uint8 _version) private view {
        for (uint256 i; i < _tokens.length; ++i) {
            assertEq(
                uint8(uint256(vm.load(_tokens[i], bytes32(0)))),
                _version,
                string.concat(vm.toString(_tokens[i]), ": misfiled initializer version")
            );
        }
    }

    // ---------------------------------------------------------------
    // Implementations
    // ---------------------------------------------------------------

    /// @dev The Ethereum implementations: the constants once deployed, otherwise built from this
    /// tree with the vault immutables every deployment must bake in.
    function _l1Implementations(Proposal0030Base _harness)
        private
        returns (Proposal0030Base.Implementations memory impls_)
    {
        impls_ = Proposal0030Base.Implementations({
            bridgedErc20: _harness.BRIDGED_ERC20_NEW_IMPL_L1(),
            bridgedErc721: _harness.BRIDGED_ERC721_NEW_IMPL_L1(),
            bridgedErc1155: _harness.BRIDGED_ERC1155_NEW_IMPL_L1()
        });
        _deployMissing(impls_, L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT);
    }

    /// @dev The Taiko implementations, by the same rule.
    function _l2Implementations(Proposal0030Base _harness)
        private
        returns (Proposal0030Base.Implementations memory impls_)
    {
        impls_ = Proposal0030Base.Implementations({
            bridgedErc20: _harness.BRIDGED_ERC20_NEW_IMPL_L2(),
            bridgedErc721: _harness.BRIDGED_ERC721_NEW_IMPL_L2(),
            bridgedErc1155: _harness.BRIDGED_ERC1155_NEW_IMPL_L2()
        });
        _deployMissing(impls_, L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT);
    }

    function _deployMissing(
        Proposal0030Base.Implementations memory _impls,
        address _erc20Vault,
        address _erc721Vault,
        address _erc1155Vault
    )
        private
    {
        if (_impls.bridgedErc20 == address(0)) {
            _impls.bridgedErc20 = address(new BridgedERC20V2(_erc20Vault));
        }
        if (_impls.bridgedErc721 == address(0)) {
            _impls.bridgedErc721 = address(new BridgedERC721(_erc721Vault));
        }
        if (_impls.bridgedErc1155 == address(0)) {
            _impls.bridgedErc1155 = address(new BridgedERC1155(_erc1155Vault));
        }
        assertEq(BridgedERC20V2(_impls.bridgedErc20).erc20Vault(), _erc20Vault, "ERC20 vault");
        assertEq(BridgedERC721(_impls.bridgedErc721).erc721Vault(), _erc721Vault, "ERC721 vault");
        assertEq(
            BridgedERC1155(_impls.bridgedErc1155).erc1155Vault(), _erc1155Vault, "ERC1155 vault"
        );
    }

    /// @dev Non-zero stand-ins for the L2 implementations, for an L1 fork, which only encodes
    /// them into the message.
    function _placeholderL2Implementations()
        private
        pure
        returns (Proposal0030Base.Implementations memory)
    {
        return Proposal0030Base.Implementations({
            bridgedErc20: address(0x20),
            bridgedErc721: address(0x721),
            bridgedErc1155: address(0x1155)
        });
    }

    // ---------------------------------------------------------------
    // Utilities
    // ---------------------------------------------------------------

    function _parts() private returns (Proposal0030HarnessBase[3] memory) {
        return [
            Proposal0030HarnessBase(new Proposal0030AHarness()),
            Proposal0030HarnessBase(new Proposal0030BHarness()),
            Proposal0030HarnessBase(new Proposal0030CHarness())
        ];
    }

    function _view(address _target, string memory _sig) private view returns (bytes memory) {
        (bool ok, bytes memory ret) = _target.staticcall(abi.encodeWithSignature(_sig));
        require(ok, string.concat(vm.toString(_target), ": ", _sig, " reverted"));
        return ret;
    }

    function _implementationOf(address _proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(_proxy, _IMPL_SLOT))));
    }

    function _concat(
        address[] memory _a,
        address[] memory _b
    )
        private
        pure
        returns (address[] memory c_)
    {
        c_ = new address[](_a.length + _b.length);
        for (uint256 i; i < _a.length; ++i) {
            c_[i] = _a[i];
        }
        for (uint256 i; i < _b.length; ++i) {
            c_[_a.length + i] = _b[i];
        }
    }

    function _one(uint256 _value) private pure returns (uint256[] memory array_) {
        array_ = new uint256[](1);
        array_[0] = _value;
    }

    function _forkOrSkip(string memory _envVar) private returns (bool forked_) {
        string memory url = vm.envOr(_envVar, string(""));
        if (bytes(url).length == 0) {
            vm.skip(true, string.concat(_envVar, " is not set"));
            return false;
        }
        vm.createSelectFork(url);
        return true;
    }
}
