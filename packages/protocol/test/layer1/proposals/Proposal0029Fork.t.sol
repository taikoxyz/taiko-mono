// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029Harness } from "./Proposal0029Harness.sol";
import { Test } from "forge-std/src/Test.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { TaikoToken } from "src/layer1/mainnet/TaikoToken.sol";
import { DelegateController } from "src/layer2/governance/DelegateController.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge } from "src/shared/bridge/IBridge.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";

/// @notice Runs the local upgrade and registration actions against mainnet state on each fork.
/// @dev Use pre-execution forks with the deployed implementations. Provide
/// pre-execution blocks with `L1_FORK_BLOCK` and `L2_FORK_BLOCK` to pin the rehearsal.
/// L2 governance delivery and ERC20 delivery start at the receiver with `Bridge.context()`
/// mocked on the local bridge. The bridge proof and relay paths are outside this rehearsal.
contract Proposal0029ForkTest is Test {
    bytes32 private constant _IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    address private constant _TREASURY = 0x363e846B91AF677Fb82f709b6c35BD1AaFc6B3Da;

    bytes32 private constant _L1_TAIKO_TOKEN_CODEHASH =
        0x8772ce5a3d7656ef6b56f417bbc0a262ccb0aea7f8702c4979d1311e83d352ff;

    bytes32 private constant _L1_TEMPLATE_CODEHASH =
        0xa5d19458af34406d1c98c5508fdc5118ae0405225e0ee9d3bde9153245242bcd;

    bytes32 private constant _L2_TEMPLATE_CODEHASH =
        0xab3f90daa8be5f6b5695ded585b0f68cfd80e04639433f0f5ad9765969f85d68;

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

    function test_l1_UpgradesTaikoTokenAndDeploysBridgedTokenFromNewTemplate() external {
        if (!_selectFork("L1_FORK_URL", "L1_FORK_BLOCK", 1)) return;

        Proposal0029Harness proposal = new Proposal0029Harness();
        address tokenImpl = proposal.TAIKO_TOKEN_NEW_IMPL_L1();
        assertEq(
            tokenImpl.codehash,
            _L1_TAIKO_TOKEN_CODEHASH,
            "unexpected release TaikoToken implementation bytecode"
        );

        address template = _checkTemplate(
            proposal.BRIDGED_ERC20_NEW_IMPL_L1(), L1.ERC20_VAULT, _L1_TEMPLATE_CODEHASH
        );
        TaikoToken token = TaikoToken(L1.TAIKO_TOKEN);
        uint256 timestamp = block.timestamp - 1;
        TokenState memory beforeUpgrade = _snapshot(token, timestamp);
        assertEq(beforeUpgrade.owner, L1.DAO_CONTROLLER);
        assertEq(uint8(uint256(beforeUpgrade.initializerSlot)), 2);
        // The release implementation still reports current votes for non-voting accounts.
        assertGt(token.getVotes(_TREASURY), 0, "treasury has no current votes before upgrade");
        assertGt(token.getVotes(L1.ERC20_VAULT), 0, "vault has no current votes before upgrade");

        Controller.Action[] memory actions = proposal.l1Actions(tokenImpl, template);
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
        assertEq(
            DefaultResolver(L1.SHARED_RESOLVER).resolve(1, LibNames.B_BRIDGED_ERC20, false),
            template
        );

        _deliverNewToken(ERC20Vault(L1.ERC20_VAULT), L1.BRIDGE, 167_000, L2.ERC20_VAULT, template);
    }

    function test_l2_RegistersAndDeploysBridgedTokenFromNewTemplate() external {
        if (!_selectFork("L2_FORK_URL", "L2_FORK_BLOCK", 167_000)) return;

        Proposal0029Harness proposal = new Proposal0029Harness();
        address template = _checkTemplate(
            proposal.BRIDGED_ERC20_NEW_IMPL_L2(), L2.ERC20_VAULT, _L2_TEMPLATE_CODEHASH
        );
        (uint64 executionId,, Controller.Action[] memory actions) = proposal.l2Actions(template);

        _mockContext(L2.BRIDGE, L1.DAO_CONTROLLER, 1);
        vm.prank(L2.BRIDGE);
        DelegateController(payable(L2.DELEGATE_CONTROLLER))
            .onMessageInvocation(abi.encodePacked(executionId, abi.encode(actions)));
        vm.clearMockedCalls();

        assertEq(
            DefaultResolver(L2.SHARED_RESOLVER).resolve(167_000, LibNames.B_BRIDGED_ERC20, false),
            template
        );
        _deliverNewToken(ERC20Vault(L2.ERC20_VAULT), L2.BRIDGE, 1, L1.ERC20_VAULT, template);
    }

    /// @dev Checks the runtime of the release template and its local vault immutable.
    /// @param _configured The Proposal0029 constant for the fork's chain.
    /// @param _vault The vault the template must authorize to mint on this chain.
    /// @param _codehash The runtime hash from the deployment on this chain.
    /// @return template_ The checked release template.
    function _checkTemplate(
        address _configured,
        address _vault,
        bytes32 _codehash
    )
        private
        view
        returns (address template_)
    {
        template_ = _configured;
        assertEq(template_.codehash, _codehash, "unexpected release template bytecode");
        assertEq(BridgedERC20V2(template_).erc20Vault(), _vault, "template has the wrong vault");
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

    /// @dev Delivers a first-time canonical token to the live vault with an accepted bridge context.
    /// @param _vault The local vault on the fork.
    /// @param _bridge The local bridge authorized to deliver to the vault.
    /// @param _srcChainId The source chain of the referenced canonical token.
    /// @param _srcVault The ERC20 vault on the source chain.
    /// @param _template The implementation the new token proxy must use.
    function _deliverNewToken(
        ERC20Vault _vault,
        address _bridge,
        uint64 _srcChainId,
        address _srcVault,
        address _template
    )
        private
    {
        ERC20Vault.CanonicalERC20 memory canonical = ERC20Vault.CanonicalERC20({
            chainId: _srcChainId,
            addr: makeAddr("Proposal0029 canonical token"),
            decimals: 6,
            symbol: "NEW",
            name: "New Token"
        });
        address recipient = makeAddr("Proposal0029 recipient");
        uint256 amount = 123;
        assertEq(_vault.canonicalToBridged(_srcChainId, canonical.addr), address(0));

        _mockContext(_bridge, _srcVault, _srcChainId);
        vm.prank(_bridge);
        _vault.onMessageInvocation(abi.encode(canonical, address(1), recipient, amount));
        vm.clearMockedCalls();

        address token = _vault.canonicalToBridged(_srcChainId, canonical.addr);
        assertEq(_implementationOf(token), _template);
        assertEq(BridgedERC20V2(token).balanceOf(recipient), amount);
        assertEq(BridgedERC20V2(token).owner(), _vault.owner());
        assertEq(BridgedERC20V2(token).decimals(), canonical.decimals);
        assertEq(uint8(uint256(vm.load(token, bytes32(0)))), 2);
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
