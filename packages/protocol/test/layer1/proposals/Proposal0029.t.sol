// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029Harness } from "./Proposal0029Harness.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Test } from "forge-std/src/Test.sol";
import { DeployProposal0029L1 } from "script/layer1/mainnet/DeployProposal0029L1.s.sol";
import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { DeployProposal0029Vaults } from "script/shared/DeployProposal0029Vaults.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { TaikoToken } from "src/layer1/mainnet/TaikoToken.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { BaseVault } from "src/shared/vault/BaseVault.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";
import { ERC1155Vault } from "src/shared/vault/ERC1155Vault.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";
import { ERC721Vault } from "src/shared/vault/ERC721Vault.sol";

/// @dev Captures the DAO calldata from BuildProposal's production dry run.
contract Proposal0029DryrunRecorder {
    bytes public batch;

    /// @notice Records the encoded actions passed to the DAO controller.
    function dryrun(bytes calldata _batch) external {
        batch = _batch;
    }
}

/// @dev Replaces the treasury exclusion with the EOA for test key 1 so it can sign a delegation.
contract Proposal0029TokenWithExcludedSigner is TaikoToken {
    constructor() TaikoToken(true) { }

    /// @inheritdoc TaikoToken
    function getNonVotingAccounts() public pure override returns (address[] memory accounts_) {
        accounts_ = super.getNonVotingAccounts();
        accounts_[1] = 0x7E5F4552091A69125d5DfCb7b8C2659029395Bdf;
    }
}

contract Proposal0029Test is Test, DeployProposal0029Vaults {
    string private constant _ACTION_FILE = "script/layer1/proposals/Proposal0029.action.md";
    string private constant _SCRIPT_FILE = "script/layer1/proposals/Proposal0029.s.sol";
    string private constant _RUNBOOK_FILE = "script/layer1/proposals/Proposal0029.md";
    address private constant _OUTGOING_TAIKO_TOKEN_IMPL =
        0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106;

    Proposal0029Harness private _proposal;

    function setUp() external {
        _proposal = new Proposal0029Harness();
    }

    function test_dryrunL1Actions_WrapsAllSixL2Actions() external {
        Controller.Action[] memory batch = abi.decode(_productionCalldata(), (Controller.Action[]));
        assertEq(batch.length, 8);
        _assertUpgrade(batch[0], L1.TAIKO_TOKEN, _proposal.TAIKO_TOKEN_NEW_IMPL_L1());
        _assertVaultActions(batch, 1, _proposal.configuredL1());

        assertEq(batch[7].target, L1.BRIDGE);
        assertEq(batch[7].value, 0);
        IBridge.Message memory message = _proposal.decodeSendMessage(batch[7].data);
        assertEq(message.id, 0);
        assertEq(message.from, address(0));
        assertEq(message.srcChainId, 0);
        assertEq(message.srcOwner, L1.DAO_CONTROLLER);
        assertEq(message.destOwner, L2.PERMISSIONLESS_EXECUTOR);
        assertEq(message.destChainId, 167_000);
        assertEq(message.to, L2.DELEGATE_CONTROLLER);
        assertEq(message.gasLimit, 5_000_000);
        assertEq(message.fee, 0);
        assertEq(message.value, 0);

        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory l2Actions) =
            _proposal.l2Actions();
        assertEq(executionId, 0);
        assertEq(gasLimit, message.gasLimit);
        assertEq(l2Actions.length, 6);
        _assertVaultActions(l2Actions, 167_000, _proposal.configuredL2());
        assertEq(
            message.data,
            abi.encodeCall(
                IMessageInvocable.onMessageInvocation,
                (abi.encodePacked(executionId, abi.encode(l2Actions)))
            )
        );
    }

    function test_buildActions_RevertWhen_ImplementationMissing() external {
        address token = _proposal.TAIKO_TOKEN_NEW_IMPL_L1();
        Proposal0029.VaultImplementations memory complete = _proposal.configuredL1();
        vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
        _proposal.l1Actions(address(0), complete);

        for (uint256 i; i < 6; ++i) {
            Proposal0029.VaultImplementations memory impls = _proposal.configuredL1();
            if (i == 0) impls.erc20Vault = address(0);
            else if (i == 1) impls.erc721Vault = address(0);
            else if (i == 2) impls.erc1155Vault = address(0);
            else if (i == 3) impls.bridgedERC20 = address(0);
            else if (i == 4) impls.bridgedERC721 = address(0);
            else impls.bridgedERC1155 = address(0);
            vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
            _proposal.l1Actions(token, impls);
            vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
            _proposal.l2Actions(impls);
        }
    }

    function test_configuredActions_MatchReleaseAndCommittedCalldata() external {
        string memory actionFile = vm.readFile(_ACTION_FILE);
        assertEq(
            _proposal.committedCalldata(),
            _productionCalldata(),
            "regenerate Proposal0029.action.md with P=0029 pnpm proposal"
        );
        assertTrue(
            vm.contains(
                actionFile,
                string.concat("- To (DAO Controller): `", vm.toString(L1.DAO_CONTROLLER), "`")
            )
        );
    }

    function test_codediffLinks_NameEveryImplementation() external {
        string memory script = vm.toLowercase(vm.readFile(_SCRIPT_FILE));
        string memory runbook = vm.toLowercase(vm.readFile(_RUNBOOK_FILE));
        _assertCodediff(
            script, runbook, 1, _OUTGOING_TAIKO_TOKEN_IMPL, _proposal.TAIKO_TOKEN_NEW_IMPL_L1()
        );

        Proposal0029.VaultImplementations memory l1 = _proposal.configuredL1();
        _assertCodediff(
            script, runbook, 1, 0xd429A698d19b5789ce6Eb72d8B3ae9fad3b28A92, l1.erc20Vault
        );
        _assertCodediff(
            script, runbook, 1, 0x611f3Dc278A14b6ED14410Cd9d56E1721cf33802, l1.erc721Vault
        );
        _assertCodediff(
            script, runbook, 1, 0xca775D0Bb8CEFe388E344f75De91Aebd0E73c58E, l1.erc1155Vault
        );
        _assertCodediff(
            script, runbook, 1, 0x9ccB9eBa4335096c5B64f050C3c734632D497c3b, l1.bridgedERC20
        );
        _assertCodediff(
            script, runbook, 1, 0xD9c9dB7519011437C54BCD32495c0347A410bc4D, l1.bridgedERC721
        );
        _assertCodediff(
            script, runbook, 1, 0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e, l1.bridgedERC1155
        );

        Proposal0029.VaultImplementations memory l2 = _proposal.configuredL2();
        _assertCodediff(
            script, runbook, 167_000, 0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c, l2.erc20Vault
        );
        _assertCodediff(
            script, runbook, 167_000, 0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0, l2.erc721Vault
        );
        _assertCodediff(
            script, runbook, 167_000, 0xe148CceFFcd5494301c20e047634995C60611e57, l2.erc1155Vault
        );
        _assertCodediff(
            script, runbook, 167_000, 0xD6601cdea5857338EbdEE4CF38298aff43f01431, l2.bridgedERC20
        );
        _assertCodediff(
            script, runbook, 167_000, 0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0, l2.bridgedERC721
        );
        _assertCodediff(
            script, runbook, 167_000, 0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F, l2.bridgedERC1155
        );
    }

    function test_execute_L1ActionsPreserveTokenAndInstallVaultBeacons() external {
        _placeProxy(
            L1.DAO_CONTROLLER,
            address(new MainnetDAOController()),
            abi.encodeCall(MainnetDAOController.init, (address(this)))
        );
        _placeProxy(
            L1.TAIKO_TOKEN,
            address(new TaikoToken(true)),
            abi.encodeCall(TaikoToken.init, (L1.DAO_CONTROLLER, address(this)))
        );
        _installLocalL1Vaults();
        DefaultResolver resolver = DefaultResolver(L1.SHARED_RESOLVER);

        TaikoToken token = TaikoToken(L1.TAIKO_TOKEN);
        token.init2();
        uint256 balance = token.balanceOf(address(this));
        address tokenImpl = address(new TaikoToken(true));
        Proposal0029.VaultImplementations memory release = new DeployProposal0029L1().run();
        MainnetDAOController(payable(L1.DAO_CONTROLLER))
            .execute(abi.encode(_proposal.l1Actions(tokenImpl, release)));

        assertEq(token.impl(), tokenImpl);
        assertTrue(token.restrictECDSA());
        assertEq(token.owner(), L1.DAO_CONTROLLER);
        assertEq(token.balanceOf(address(this)), balance);
        assertEq(BaseVault(L1.ERC20_VAULT).implementation(), release.bridgedERC20);
        assertEq(BaseVault(L1.ERC721_VAULT).implementation(), release.bridgedERC721);
        assertEq(BaseVault(L1.ERC1155_VAULT).implementation(), release.bridgedERC1155);
        assertEq(BridgedERC20V2(release.bridgedERC20).erc20Vault(), L1.ERC20_VAULT);
        assertTrue(BridgedERC20V2(release.bridgedERC20).restrictECDSA());
        assertEq(BridgedERC721(release.bridgedERC721).erc721Vault(), L1.ERC721_VAULT);
        assertEq(BridgedERC1155(release.bridgedERC1155).erc1155Vault(), L1.ERC1155_VAULT);
        assertEq(resolver.resolve(1, LibNames.B_BRIDGED_ERC20, true), address(0));
        assertEq(resolver.resolve(1, LibNames.B_BRIDGED_ERC721, true), address(0));
        assertEq(resolver.resolve(1, LibNames.B_BRIDGED_ERC1155, true), address(0));
    }

    function test_delegateBySig_RevertWhen_SignerIsNonVotingAccount() external {
        uint256 key = 1;
        address signer = vm.addr(key);
        TaikoToken token = TaikoToken(
            address(
                new ERC1967Proxy(
                    address(new Proposal0029TokenWithExcludedSigner()),
                    abi.encodeCall(TaikoToken.init, (address(this), signer))
                )
            )
        );
        token.init2();

        address delegatee = address(this);
        uint256 nonce = token.nonces(signer);
        uint256 expiry = block.timestamp + 1 hours;
        bytes32 delegation = keccak256(
            abi.encode(
                keccak256("Delegation(address delegatee,uint256 nonce,uint256 expiry)"),
                delegatee,
                nonce,
                expiry
            )
        );
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), delegation));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);

        vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
        token.delegateBySig(delegatee, nonce, expiry, v, r, s);
        assertEq(token.nonces(signer), nonce);
        assertEq(token.delegates(signer), signer);
    }

    function test_deployL1_RevertWhen_LiveConfigurationDiffers() external {
        _installLocalL1Vaults();
        DeployProposal0029L1 script = new DeployProposal0029L1();
        bytes memory wrong = abi.encode(address(0xBAD));

        vm.mockCall(L1.ERC20_VAULT, abi.encodeWithSignature("quotaManager()"), wrong);
        vm.expectRevert(LiveProxyMismatch.selector);
        script.run();
        vm.clearMockedCalls();

        vm.mockCall(L1.ERC721_VAULT, abi.encodeWithSignature("resolver()"), wrong);
        vm.expectRevert(LiveProxyMismatch.selector);
        script.run();
        vm.clearMockedCalls();

        vm.mockCall(L1.SHARED_RESOLVER, abi.encodeWithSignature("owner()"), wrong);
        vm.expectRevert(LiveProxyMismatch.selector);
        script.run();
        vm.clearMockedCalls();

        DefaultResolver resolver = DefaultResolver(L1.SHARED_RESOLVER);
        vm.startPrank(L1.DAO_CONTROLLER);
        resolver.registerAddress(1, LibNames.B_ERC721_VAULT, L1.ERC1155_VAULT);
        resolver.registerAddress(1, LibNames.B_ERC1155_VAULT, L1.ERC721_VAULT);
        vm.stopPrank();
        vm.expectRevert(LiveProxyMismatch.selector);
        script.run();
    }

    /// @dev Installs the pre-proposal vault proxies, resolver and existing registrations.
    function _installLocalL1Vaults() private {
        vm.chainId(1);
        _placeProxy(
            L1.SHARED_RESOLVER,
            address(new DefaultResolver()),
            abi.encodeCall(DefaultResolver.init, (L1.DAO_CONTROLLER))
        );

        Proposal0029.VaultImplementations memory previous = _deployL1Vaults();
        _placeProxy(
            L1.ERC20_VAULT,
            previous.erc20Vault,
            abi.encodeCall(ERC20Vault.init, (L1.DAO_CONTROLLER))
        );
        _placeProxy(
            L1.ERC721_VAULT,
            previous.erc721Vault,
            abi.encodeCall(ERC721Vault.init, (L1.DAO_CONTROLLER))
        );
        _placeProxy(
            L1.ERC1155_VAULT,
            previous.erc1155Vault,
            abi.encodeCall(ERC1155Vault.init, (L1.DAO_CONTROLLER))
        );
        DefaultResolver resolver = DefaultResolver(L1.SHARED_RESOLVER);
        vm.startPrank(L1.DAO_CONTROLLER);
        resolver.registerAddress(1, LibNames.B_ERC20_VAULT, L1.ERC20_VAULT);
        resolver.registerAddress(1, LibNames.B_ERC721_VAULT, L1.ERC721_VAULT);
        resolver.registerAddress(1, LibNames.B_ERC1155_VAULT, L1.ERC1155_VAULT);
        resolver.registerAddress(1, LibNames.B_BRIDGED_ERC20, previous.bridgedERC20);
        resolver.registerAddress(1, LibNames.B_BRIDGED_ERC721, previous.bridgedERC721);
        resolver.registerAddress(1, LibNames.B_BRIDGED_ERC1155, previous.bridgedERC1155);
        vm.stopPrank();
    }

    /// @dev Installs a freshly initialized proxy account at the proposal's target address.
    function _placeProxy(address _proxy, address _impl, bytes memory _init) private {
        vm.cloneAccount(address(new ERC1967Proxy(_impl, _init)), _proxy);
    }

    /// @dev Deploys real vault/token pairs with the same arguments as the L1 deployment script.
    function _deployL1Vaults() private returns (Proposal0029.VaultImplementations memory) {
        return _deployVaults(
            L1.SHARED_RESOLVER,
            L1.QUOTA_MANAGER,
            L1.ERC20_VAULT,
            L1.ERC721_VAULT,
            L1.ERC1155_VAULT,
            true
        );
    }

    /// @dev The terminators distinguish Ethereum's chainid=1 from Taiko's chainid=167000.
    function _assertCodediff(
        string memory _script,
        string memory _runbook,
        uint256 _chainId,
        address _old,
        address _new
    )
        private
    {
        assertTrue(_new != address(0), "missing release implementation");
        string memory url = vm.toLowercase(
            string.concat(
                "https://codediff.taiko.xyz/?addr=",
                vm.toString(_old),
                "&newimpl=",
                vm.toString(_new),
                "&chainid=",
                vm.toString(_chainId)
            )
        );
        assertTrue(
            vm.contains(_script, string.concat(url, "\n")), string.concat(_SCRIPT_FILE, ": ", url)
        );
        assertTrue(
            vm.contains(_runbook, string.concat(url, ")")), string.concat(_RUNBOOK_FILE, ": ", url)
        );
    }

    /// @dev Captures the DAO batch from the same builder as the action file generator.
    function _productionCalldata() private returns (bytes memory) {
        vm.etch(L1.DAO_CONTROLLER, type(Proposal0029DryrunRecorder).runtimeCode);
        _proposal.exposedDryrunL1Actions();
        return Proposal0029DryrunRecorder(L1.DAO_CONTROLLER).batch();
    }

    /// @dev Checks the ordered upgrades, followed by the three local resolver removals.
    function _assertVaultActions(
        Controller.Action[] memory _actions,
        uint256 _chainId,
        Proposal0029.VaultImplementations memory _v
    )
        private
        pure
    {
        bool l1 = _chainId == 1;
        uint256 offset = l1 ? 1 : 0;
        _assertUpgrade(_actions[offset], l1 ? L1.ERC20_VAULT : L2.ERC20_VAULT, _v.erc20Vault);
        _assertUpgrade(_actions[offset + 1], l1 ? L1.ERC721_VAULT : L2.ERC721_VAULT, _v.erc721Vault);
        _assertUpgrade(
            _actions[offset + 2], l1 ? L1.ERC1155_VAULT : L2.ERC1155_VAULT, _v.erc1155Vault
        );
        bytes32[3] memory names =
            [LibNames.B_BRIDGED_ERC20, LibNames.B_BRIDGED_ERC721, LibNames.B_BRIDGED_ERC1155];
        for (uint256 i; i < names.length; ++i) {
            Controller.Action memory clear = _actions[offset + 3 + i];
            assertEq(clear.target, l1 ? L1.SHARED_RESOLVER : L2.SHARED_RESOLVER);
            assertEq(clear.value, 0);
            assertEq(
                clear.data,
                abi.encodeCall(DefaultResolver.registerAddress, (_chainId, names[i], address(0)))
            );
        }
    }

    /// @dev Checks the target and exact upgrade calldata, including the absence of an initializer.
    function _assertUpgrade(
        Controller.Action memory _action,
        address _proxy,
        address _impl
    )
        private
        pure
    {
        assertEq(_action.target, _proxy);
        assertEq(_action.value, 0);
        assertEq(_action.data, abi.encodeCall(UUPSUpgradeable.upgradeTo, (_impl)));
    }
}
