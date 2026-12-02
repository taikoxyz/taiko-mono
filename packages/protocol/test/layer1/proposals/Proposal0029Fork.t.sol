// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029Harness } from "./Proposal0029Harness.sol";
import { IERC1155 } from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { Test } from "forge-std/src/Test.sol";
import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { DeployProposal0029Vaults } from "script/shared/DeployProposal0029Vaults.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { TaikoToken } from "src/layer1/mainnet/TaikoToken.sol";
import { DelegateController } from "src/layer2/governance/DelegateController.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { BaseNFTVault } from "src/shared/vault/BaseNFTVault.sol";
import { BaseVault } from "src/shared/vault/BaseVault.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";
import { ERC1155Vault } from "src/shared/vault/ERC1155Vault.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";
import { ERC721Vault } from "src/shared/vault/ERC721Vault.sol";

/// @notice Rehearses each chain's governance batch, then bridges legacy and new tokens in and out.
/// @dev Inbound calls start at the receiver with an accepted Bridge context. Outbound calls use
/// the real vault, bridge and signal service. All deployments and transfers stay on the fork.
/// @custom:security-contact security@taiko.xyz
contract Proposal0029ForkTest is Test, DeployProposal0029Vaults {
    bytes32 private constant _IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    address private constant _TREASURY = 0x363e846B91AF677Fb82f709b6c35BD1AaFc6B3Da;

    bytes32 private constant _L1_TAIKO_TOKEN_CODEHASH =
        0x8772ce5a3d7656ef6b56f417bbc0a262ccb0aea7f8702c4979d1311e83d352ff;

    bytes32 private constant _BEACON_SLOT =
        0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;

    /// @dev Vault and token arrays are ordered ERC20, ERC721, ERC1155 throughout the rehearsal.
    struct Side {
        address bridge;
        address resolver;
        address quotaManager;
        uint64 peerChainId;
        address[3] vaults;
        address[3] peerVaults;
    }

    struct TokenState {
        address owner;
        uint256 totalSupply;
        uint256 pastTotalSupply;
        uint256 treasuryBalance;
        uint256 vaultBalance;
        uint256 treasuryPastVotes;
        address treasuryDelegate;
        uint256 treasuryCheckpoints;
        bytes32 permitDomain;
        bytes32 initializerSlot;
    }

    function test_l1_UpgradesTaikoTokenAndVaults() external {
        if (!_selectFork("L1_FORK_URL", "L1_FORK_BLOCK", 1)) return;
        _rehearse(
            Side({
                bridge: L1.BRIDGE,
                resolver: L1.SHARED_RESOLVER,
                quotaManager: L1.QUOTA_MANAGER,
                peerChainId: 167_000,
                vaults: [L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT],
                peerVaults: [L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT]
            })
        );
    }

    function test_l2_UpgradesVaultsThroughDelegateController() external {
        if (!_selectFork("L2_FORK_URL", "L2_FORK_BLOCK", 167_000)) return;
        _rehearse(
            Side({
                bridge: L2.BRIDGE,
                resolver: L2.SHARED_RESOLVER,
                quotaManager: address(0),
                peerChainId: 1,
                vaults: [L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT],
                peerVaults: [L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT]
            })
        );
    }

    /// @dev Seeds all three legacy token types through the outgoing vaults before executing the
    /// batch. Both generations must accept inbound mints and burn tokens on their return trip.
    function _rehearse(Side memory _s) private {
        _ensureProposal0027Bridge(_s.bridge);
        address[3] memory legacyCanonical =
            [makeAddr("legacy ERC20"), makeAddr("legacy ERC721"), makeAddr("legacy ERC1155")];
        address[3] memory legacy = _receiveTokens(_s, legacyCanonical, makeAddr("old holder"), 1);
        bytes32[3] memory names =
            [LibNames.B_BRIDGED_ERC20, LibNames.B_BRIDGED_ERC721, LibNames.B_BRIDGED_ERC1155];
        address[3] memory oldImpls;
        for (uint256 i; i < 3; ++i) {
            oldImpls[i] = DefaultResolver(_s.resolver).resolve(block.chainid, names[i], false);
            assertEq(_implementationOf(legacy[i]), oldImpls[i]);
        }

        Proposal0029Harness proposal = new Proposal0029Harness();
        Proposal0029.VaultImplementations memory impls =
            block.chainid == 1 ? proposal.configuredL1() : proposal.configuredL2();
        Proposal0029.VaultImplementations memory empty;
        if (keccak256(abi.encode(impls)) == keccak256(abi.encode(empty))) {
            impls = _deployVaults(
                _s.resolver, _s.quotaManager, _s.vaults[0], _s.vaults[1], _s.vaults[2]
            );
        }
        if (block.chainid == 1) _executeL1(proposal, impls);
        else _executeL2(proposal, impls);
        _assertVaults(_s, impls);

        address holder = makeAddr("new holder");
        assertEq(abi.encode(_receiveTokens(_s, legacyCanonical, holder, 2)), abi.encode(legacy));
        _sendBack(_s, legacy, holder, 2);
        for (uint256 i; i < 3; ++i) {
            assertEq(_implementationOf(legacy[i]), oldImpls[i], "legacy implementation changed");
            assertEq(
                DefaultResolver(_s.resolver).resolve(block.chainid, names[i], true), address(0)
            );
        }

        address[3] memory freshCanonical =
            [makeAddr("fresh ERC20"), makeAddr("fresh ERC721"), makeAddr("fresh ERC1155")];
        address[3] memory fresh = _receiveTokens(_s, freshCanonical, holder, 3);
        for (uint256 i; i < 3; ++i) {
            assertEq(vm.load(fresh[i], _BEACON_SLOT), bytes32(uint256(uint160(_s.vaults[i]))));
            assertEq(_implementationOf(fresh[i]), address(0));
        }
        assertEq(BridgedERC20V2(fresh[0]).owner(), ERC20Vault(_s.vaults[0]).owner());
        assertEq(BridgedERC20V2(fresh[0]).decimals(), 6);
        assertEq(uint8(uint256(vm.load(fresh[0], bytes32(0)))), 2);
        _sendBack(_s, fresh, holder, 3);
    }

    /// @dev Historical forks can still run the 0025 bridge. Apply the 0027 upgrade there to
    /// exercise outbound transfers against the assumed prior governance state. Proposal0028
    /// only changes L1 proof-verifier trust and has no vault or bridge actions.
    function _ensureProposal0027Bridge(address _bridge) private {
        address previous = block.chainid == 1
            ? 0xe6BF63dCc936063caD2300f32DaA67d9eE5c57b6
            : 0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3;
        address required = block.chainid == 1
            ? 0x56438dC221456De95fBFAe0161AADF0384690882
            : 0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64;
        if (_implementationOf(_bridge) == previous) {
            vm.prank(block.chainid == 1 ? L1.DAO_CONTROLLER : L2.DELEGATE_CONTROLLER);
            EssentialContract(_bridge).upgradeTo(required);
        }
        assertEq(_implementationOf(_bridge), required, "fork needs the Proposal0027 bridge");
    }

    /// @dev Executes the seven local actions through the DAO and checks the TaikoToken state.
    function _executeL1(
        Proposal0029Harness _proposal,
        Proposal0029.VaultImplementations memory _impls
    )
        private
    {
        address tokenImpl = _proposal.TAIKO_TOKEN_NEW_IMPL_L1();
        assertEq(
            tokenImpl.codehash, _L1_TAIKO_TOKEN_CODEHASH, "unexpected release TaikoToken bytecode"
        );
        TaikoToken token = TaikoToken(L1.TAIKO_TOKEN);
        uint256 timestamp = block.timestamp - 1;
        TokenState memory beforeUpgrade = _snapshot(token, timestamp);
        assertEq(beforeUpgrade.owner, L1.DAO_CONTROLLER);
        assertEq(uint8(uint256(beforeUpgrade.initializerSlot)), 2);
        // The release implementation still reports current votes for non-voting accounts.
        assertGt(token.getVotes(_TREASURY), 0, "treasury has no current votes before upgrade");
        assertGt(token.getVotes(L1.ERC20_VAULT), 0, "vault has no current votes before upgrade");

        Controller.Action[] memory actions = _proposal.l1Actions(tokenImpl, _impls);
        MainnetDAOController controller = MainnetDAOController(payable(L1.DAO_CONTROLLER));
        vm.prank(controller.owner());
        controller.execute(abi.encode(actions));

        assertEq(_implementationOf(address(token)), tokenImpl);
        assertEq(
            abi.encode(_snapshot(token, timestamp)),
            abi.encode(beforeUpgrade),
            "token state changed"
        );
        assertEq(token.getVotes(_TREASURY), 0);
        assertEq(token.getVotes(L1.ERC20_VAULT), 0);
    }

    /// @dev Delivers the six-action batch to the real L2 DelegateController.
    function _executeL2(
        Proposal0029Harness _proposal,
        Proposal0029.VaultImplementations memory _impls
    )
        private
    {
        (uint64 executionId,, Controller.Action[] memory actions) = _proposal.l2Actions(_impls);
        _mockContext(L2.BRIDGE, L1.DAO_CONTROLLER, 1);
        vm.prank(L2.BRIDGE);
        DelegateController(payable(L2.DELEGATE_CONTROLLER))
            .onMessageInvocation(abi.encodePacked(executionId, abi.encode(actions)));
        vm.clearMockedCalls();
    }

    /// @dev Checks both directions of each immutable link through the upgraded proxies.
    function _assertVaults(
        Side memory _s,
        Proposal0029.VaultImplementations memory _impls
    )
        private
        view
    {
        address[3] memory vaultImpls = [_impls.erc20Vault, _impls.erc721Vault, _impls.erc1155Vault];
        address[3] memory tokenImpls =
            [_impls.bridgedERC20, _impls.bridgedERC721, _impls.bridgedERC1155];
        for (uint256 i; i < 3; ++i) {
            assertEq(_implementationOf(_s.vaults[i]), vaultImpls[i]);
            assertEq(BaseVault(_s.vaults[i]).implementation(), tokenImpls[i]);
            assertEq(BaseVault(_s.vaults[i]).resolver(), _s.resolver);
        }
        assertEq(address(ERC20Vault(_s.vaults[0]).quotaManager()), _s.quotaManager);
        assertEq(BridgedERC20V2(tokenImpls[0]).erc20Vault(), _s.vaults[0]);
        assertEq(BridgedERC721(tokenImpls[1]).erc721Vault(), _s.vaults[1]);
        assertEq(BridgedERC1155(tokenImpls[2]).erc1155Vault(), _s.vaults[2]);
    }

    /// @dev Captures the live TaikoToken state the upgrade must preserve.
    /// @param _token The TaikoToken proxy.
    /// @param _timestamp The timestamp used for historical vote reads.
    /// @return state_ The snapshot to compare before and after the upgrade.
    function _snapshot(
        TaikoToken _token,
        uint256 _timestamp
    )
        private
        view
        returns (TokenState memory state_)
    {
        state_.owner = _token.owner();
        state_.totalSupply = _token.totalSupply();
        state_.pastTotalSupply = _token.getPastTotalSupply(_timestamp);
        state_.treasuryBalance = _token.balanceOf(_TREASURY);
        state_.vaultBalance = _token.balanceOf(L1.ERC20_VAULT);
        state_.treasuryPastVotes = _token.getPastVotes(_TREASURY, _timestamp);
        state_.treasuryDelegate = _token.delegates(_TREASURY);
        state_.treasuryCheckpoints = _token.numCheckpoints(_TREASURY);
        state_.permitDomain = _token.DOMAIN_SEPARATOR();
        state_.initializerSlot = vm.load(address(_token), bytes32(0));
    }

    /// @dev Delivers one of each foreign token and reads its proxy from the actual vault mapping.
    function _receiveTokens(
        Side memory _s,
        address[3] memory _canonical,
        address _holder,
        uint256 _id
    )
        private
        returns (address[3] memory tokens_)
    {
        ERC20Vault.CanonicalERC20 memory erc20 =
            ERC20Vault.CanonicalERC20(_s.peerChainId, _canonical[0], 6, "ERC20", "ERC20");
        BaseNFTVault.CanonicalNFT memory nft =
            BaseNFTVault.CanonicalNFT(_s.peerChainId, _canonical[1], "NFT", "NFT");
        bytes[3] memory payloads;
        payloads[0] = abi.encode(erc20, _holder, _holder, uint256(10));
        payloads[1] = abi.encode(nft, _holder, _holder, _one(_id));
        nft.addr = _canonical[2];
        payloads[2] = abi.encode(nft, _holder, _holder, _one(_id), _one(10));

        for (uint256 i; i < 3; ++i) {
            _mockContext(_s.bridge, _s.peerVaults[i], _s.peerChainId);
            vm.prank(_s.bridge);
            IMessageInvocable(_s.vaults[i]).onMessageInvocation(payloads[i]);
            vm.clearMockedCalls();
        }
        tokens_[0] = ERC20Vault(_s.vaults[0]).canonicalToBridged(_s.peerChainId, _canonical[0]);
        tokens_[1] = ERC721Vault(_s.vaults[1]).canonicalToBridged(_s.peerChainId, _canonical[1]);
        tokens_[2] = ERC1155Vault(_s.vaults[2]).canonicalToBridged(_s.peerChainId, _canonical[2]);
        assertEq(IERC20(tokens_[0]).balanceOf(_holder), 10);
        assertEq(IERC721(tokens_[1]).ownerOf(_id), _holder);
        assertEq(IERC1155(tokens_[2]).balanceOf(_holder, _id), 10);
    }

    /// @dev Returns each bridged asset to its canonical chain and checks the burn and message.
    function _sendBack(
        Side memory _s,
        address[3] memory _tokens,
        address _holder,
        uint256 _id
    )
        private
    {
        IBridge.Message[3] memory sent;
        uint256 supply = IERC20(_tokens[0]).totalSupply();
        vm.startPrank(_holder);
        IERC20(_tokens[0]).approve(_s.vaults[0], 10);
        sent[0] = ERC20Vault(_s.vaults[0])
            .sendToken(
                ERC20Vault.BridgeTransferOp({
                    destChainId: _s.peerChainId,
                    destOwner: _holder,
                    to: _holder,
                    fee: 0,
                    token: _tokens[0],
                    gasLimit: 0,
                    amount: 10
                })
            );
        BaseNFTVault.BridgeTransferOp memory op = BaseNFTVault.BridgeTransferOp({
            destChainId: _s.peerChainId,
            destOwner: _holder,
            to: _holder,
            fee: 0,
            token: _tokens[1],
            gasLimit: 0,
            tokenIds: _one(_id),
            amounts: _one(0)
        });
        IERC721(_tokens[1]).approve(_s.vaults[1], _id);
        sent[1] = ERC721Vault(_s.vaults[1]).sendToken(op);
        op.token = _tokens[2];
        op.amounts[0] = 10;
        IERC1155(_tokens[2]).setApprovalForAll(_s.vaults[2], true);
        sent[2] = ERC1155Vault(_s.vaults[2]).sendToken(op);
        vm.stopPrank();

        for (uint256 i; i < 3; ++i) {
            assertEq(sent[i].from, _s.vaults[i]);
            assertEq(sent[i].to, _s.peerVaults[i]);
            assertEq(sent[i].destChainId, _s.peerChainId);
        }
        assertEq(IERC20(_tokens[0]).balanceOf(_holder), 0);
        assertEq(IERC20(_tokens[0]).totalSupply(), supply - 10);
        assertEq(IERC721(_tokens[1]).balanceOf(_holder), 0);
        assertEq(IERC721(_tokens[1]).balanceOf(_s.vaults[1]), 0);
        assertEq(IERC1155(_tokens[2]).balanceOf(_holder, _id), 0);
        assertEq(IERC1155(_tokens[2]).balanceOf(_s.vaults[2], _id), 0);
    }

    /// @dev Encodes a single token ID or quantity for an NFT vault operation.
    function _one(uint256 _value) private pure returns (uint256[] memory array_) {
        array_ = new uint256[](1);
        array_[0] = _value;
    }

    /// @dev Stubs only the bridge's accepted context during a single receiver call.
    /// @param _bridge The destination chain's bridge.
    /// @param _sender The source app authorized by the receiver.
    /// @param _srcChainId The sender's chain.
    function _mockContext(address _bridge, address _sender, uint64 _srcChainId) private {
        vm.mockCall(
            _bridge,
            abi.encodeCall(IBridge.context, ()),
            abi.encode(IBridge.Context(keccak256("Proposal0029 rehearsal"), _sender, _srcChainId))
        );
    }

    /// @dev Reads the implementation slot without depending on an implementation's getter.
    /// @param _proxy The proxy whose EIP-1967 slot is read.
    /// @return implementation_ The implementation stored by the proxy.
    function _implementationOf(address _proxy) private view returns (address implementation_) {
        return address(uint160(uint256(vm.load(_proxy, _IMPL_SLOT))));
    }

    /// @dev Selects a read-only RPC fork, optionally pinned to a pre-execution block.
    /// @param _rpcEnv The RPC URL environment variable for the chain.
    /// @param _blockEnv The optional block-number environment variable for the chain.
    /// @param _chainId The chain ID the RPC must return.
    /// @return selected_ Whether an RPC URL was supplied and the fork selected.
    function _selectFork(
        string memory _rpcEnv,
        string memory _blockEnv,
        uint256 _chainId
    )
        private
        returns (bool selected_)
    {
        string memory rpc = vm.envOr(_rpcEnv, string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true, string.concat(_rpcEnv, " is not set"));
            return false;
        }

        uint256 forkBlock = vm.envOr(_blockEnv, uint256(0));
        if (forkBlock == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, forkBlock);
        assertEq(block.chainid, _chainId, "wrong fork chain");
        return true;
    }
}
