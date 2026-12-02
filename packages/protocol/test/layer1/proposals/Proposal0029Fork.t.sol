// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029Harness } from "./Proposal0029Harness.sol";
import { IERC1155 } from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { Test } from "forge-std/src/Test.sol";
import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { TaikoToken } from "src/layer1/mainnet/TaikoToken.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { BaseNFTVault } from "src/shared/vault/BaseNFTVault.sol";
import { BaseVault } from "src/shared/vault/BaseVault.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";
import { ERC1155Vault } from "src/shared/vault/ERC1155Vault.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";
import { ERC721Vault } from "src/shared/vault/ERC721Vault.sol";

/// @notice Rehearses each chain's governance batch, then bridges legacy and new tokens in and out.
/// @dev Governance executes the committed L1 batch and relays its message through the L2 Bridge
/// with signal verification mocked for that message. Inbound token deliveries start at the vault
/// with an accepted Bridge context. Outbound token transfers use the real vault and Bridge.
/// @custom:security-contact security@taiko.xyz
contract Proposal0029ForkTest is Test {
    bytes32 private constant _IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    address private constant _TREASURY = 0x363e846B91AF677Fb82f709b6c35BD1AaFc6B3Da;

    address private constant _LEGACY_DAO_CONTROLLER = 0xfC3C4ca95a8C4e5a587373f1718CD91301d6b2D3;
    uint256 private constant _L1_RELEASE_BLOCK = 26_540_199;
    // nextMessageId() on the L1 Bridge at the pinned release block, before the DAO executes.
    uint64 private constant _L1_RELEASE_MESSAGE_ID = 40_657;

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

    struct LiveConfig {
        address resolver;
        address quotaManager;
        address owner;
    }

    struct ExistingERC20 {
        ERC20Vault.CanonicalERC20 canonical;
        address proxy;
        address implementation;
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
        if (!_selectFork("L1_FORK_URL", "L1_FORK_BLOCK", 1, _L1_RELEASE_BLOCK)) return;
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
        if (!_selectFork("L2_FORK_URL", "L2_FORK_BLOCK", 167_000, 14_771_640)) return;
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
        LiveConfig memory live = _liveConfig(_s);
        address[3] memory oldTemplates = _assertOutgoingReleases(_s);
        ExistingERC20 memory existing = _existingERC20(_s);

        address[3] memory legacyCanonical =
            [makeAddr("legacy ERC20"), makeAddr("legacy ERC721"), makeAddr("legacy ERC1155")];
        address[3] memory legacy = _receiveTokens(_s, legacyCanonical, makeAddr("old holder"), 1);
        for (uint256 i; i < 3; ++i) {
            assertEq(_implementationOf(legacy[i]), oldTemplates[i]);
        }

        Proposal0029Harness proposal = new Proposal0029Harness();
        Proposal0029.VaultImplementations memory impls =
            block.chainid == 1 ? proposal.configuredL1() : proposal.configuredL2();
        if (block.chainid == 1) _executeL1(proposal);
        else _executeL2(proposal);
        _assertVaults(_s, impls, live);

        address holder = makeAddr("new holder");
        _bridgeExistingERC20(_s, existing, holder);
        assertEq(abi.encode(_receiveTokens(_s, legacyCanonical, holder, 2)), abi.encode(legacy));
        _sendBack(_s, legacy, holder, 2);
        for (uint256 i; i < 3; ++i) {
            assertEq(_implementationOf(legacy[i]), oldTemplates[i], "legacy implementation changed");
        }
        _rehearseFresh(_s, holder);
    }

    /// @dev Checks the address libraries against the outgoing contracts and both resolver namespaces
    /// before using the installed values as the reference for the new immutables.
    function _liveConfig(Side memory _s) private view returns (LiveConfig memory live_) {
        live_.resolver = BaseVault(_s.vaults[0]).resolver();
        live_.quotaManager = address(ERC20Vault(_s.vaults[0]).quotaManager());
        live_.owner = BaseVault(_s.vaults[0]).owner();
        assertEq(live_.resolver, _s.resolver, "resolver constant differs from installed vault");
        assertEq(
            live_.quotaManager,
            _s.quotaManager,
            "quota manager constant differs from installed vault"
        );
        assertEq(live_.owner, block.chainid == 1 ? L1.DAO_CONTROLLER : L2.DELEGATE_CONTROLLER);
        DefaultResolver resolver = DefaultResolver(live_.resolver);
        assertEq(resolver.owner(), live_.owner);
        bytes32[3] memory names =
            [LibNames.B_ERC20_VAULT, LibNames.B_ERC721_VAULT, LibNames.B_ERC1155_VAULT];
        for (uint256 i; i < 3; ++i) {
            assertEq(BaseVault(_s.vaults[i]).name(), names[i]);
            assertEq(BaseVault(_s.vaults[i]).resolver(), live_.resolver);
            assertEq(BaseVault(_s.vaults[i]).owner(), live_.owner);
            assertEq(resolver.resolve(block.chainid, names[i], false), _s.vaults[i]);
            assertEq(resolver.resolve(_s.peerChainId, names[i], false), _s.peerVaults[i]);
        }
    }

    /// @dev Immutable historical baseline. Proposal0025 installed all six vaults and both NFT
    /// templates per chain. The bridged ERC20 templates came from Proposal0024.
    function _assertOutgoingReleases(Side memory _s)
        private
        view
        returns (address[3] memory templates_)
    {
        address[3] memory vaultImpls;
        if (block.chainid == 1) {
            vaultImpls = [
                0xd429A698d19b5789ce6Eb72d8B3ae9fad3b28A92,
                0x611f3Dc278A14b6ED14410Cd9d56E1721cf33802,
                0xca775D0Bb8CEFe388E344f75De91Aebd0E73c58E
            ];
            templates_ = [
                0x9ccB9eBa4335096c5B64f050C3c734632D497c3b,
                0xD9c9dB7519011437C54BCD32495c0347A410bc4D,
                0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e
            ];
        } else {
            vaultImpls = [
                0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c,
                0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0,
                0xe148CceFFcd5494301c20e047634995C60611e57
            ];
            templates_ = [
                0xD6601cdea5857338EbdEE4CF38298aff43f01431,
                0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0,
                0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F
            ];
        }
        bytes32[3] memory names = _templateNames();
        for (uint256 i; i < 3; ++i) {
            assertEq(_implementationOf(_s.vaults[i]), vaultImpls[i], "wrong outgoing vault release");
            assertEq(
                DefaultResolver(_s.resolver).resolve(block.chainid, names[i], false),
                templates_[i],
                "wrong outgoing template"
            );
        }
    }

    /// @dev Historical assets on the live forks, independently of the tokens seeded by this test.
    function _existingERC20(Side memory _s) private view returns (ExistingERC20 memory existing_) {
        ERC20Vault vault = ERC20Vault(_s.vaults[0]);
        // Taiko-native WETH on Ethereum, and Ethereum USDT on Taiko.
        address canonical =
            block.chainid == 1 ? 0xA51894664A773981C6C112C43ce576f315d5b1B6 : L1.USDT_TOKEN;
        existing_.proxy = vault.canonicalToBridged(_s.peerChainId, canonical);
        assertEq(
            existing_.proxy,
            block.chainid == 1
                ? 0xb4f8Eb14481Ae4ef29653eDe4CF0653573eA0055
                : 0x2DEF195713CF4a606B49D07E520e22C17899a736
        );
        existing_.implementation = _implementationOf(existing_.proxy);
        assertNotEq(existing_.implementation, address(0));
        (uint64 chain, address addr, uint8 decimals, string memory symbol, string memory name) =
            vault.bridgedToCanonical(existing_.proxy);
        assertEq(chain, _s.peerChainId);
        assertEq(addr, canonical);
        existing_.canonical = ERC20Vault.CanonicalERC20(chain, addr, decimals, symbol, name);
    }

    /// @dev Mints to a new holder and burns the received units through the upgraded vault. This
    /// exercises the existing contract without assuming anyone has a balance or allowance.
    function _bridgeExistingERC20(
        Side memory _s,
        ExistingERC20 memory _existing,
        address _holder
    )
        private
    {
        ERC20Vault vault = ERC20Vault(_s.vaults[0]);
        IERC20 token = IERC20(_existing.proxy);
        uint256 supply = token.totalSupply();
        assertEq(token.balanceOf(_holder), 0);
        assertEq(
            vault.canonicalToBridged(_s.peerChainId, _existing.canonical.addr), _existing.proxy
        );
        _mockContext(_s.bridge, _s.peerVaults[0], _s.peerChainId);
        vm.prank(_s.bridge);
        vault.onMessageInvocation(abi.encode(_existing.canonical, _holder, _holder, uint256(10)));
        vm.clearMockedCalls();
        assertEq(token.balanceOf(_holder), 10);
        assertEq(token.totalSupply(), supply + 10);
        vm.startPrank(_holder);
        token.approve(address(vault), 10);
        IBridge.Message memory sent =
            vault.sendToken(_erc20ReturnOp(_s.peerChainId, _holder, _existing.proxy));
        vm.stopPrank();
        assertEq(sent.to, _s.peerVaults[0]);
        assertEq(token.balanceOf(_holder), 0);
        assertEq(token.totalSupply(), supply);
        assertEq(_implementationOf(_existing.proxy), _existing.implementation);
    }

    /// @dev Fresh tokens must follow their vault as a beacon. The fresh ERC20 also supports V2 permits.
    function _rehearseFresh(Side memory _s, address _holder) private {
        address[3] memory freshCanonical =
            [makeAddr("fresh ERC20"), makeAddr("fresh ERC721"), makeAddr("fresh ERC1155")];
        address[3] memory fresh = _receiveTokens(_s, freshCanonical, _holder, 3);
        for (uint256 i; i < 3; ++i) {
            assertEq(vm.load(fresh[i], _BEACON_SLOT), bytes32(uint256(uint160(_s.vaults[i]))));
            assertEq(_implementationOf(fresh[i]), address(0));
        }
        assertEq(BridgedERC20V2(fresh[0]).owner(), ERC20Vault(_s.vaults[0]).owner());
        assertEq(BridgedERC20V2(fresh[0]).decimals(), 6);
        assertEq(uint8(uint256(vm.load(fresh[0], bytes32(0)))), 2);
        _checkPermit(BridgedERC20V2(fresh[0]), _s.vaults[0]);
        _sendBack(_s, fresh, _holder, 3);
    }

    /// @dev Checks the initialized name, version, chain and proxy in the domain and submits a
    /// signature computed independently of the token's implementation.
    function _checkPermit(BridgedERC20V2 _token, address _spender) private {
        (address owner, uint256 key) = makeAddrAndKey("permit owner");
        bytes32 domain = keccak256(
            abi.encode(
                keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                ),
                keccak256("ERC20"),
                keccak256("1"),
                block.chainid,
                address(_token)
            )
        );
        assertEq(_token.DOMAIN_SEPARATOR(), domain);
        uint256 deadline = block.timestamp + 1 hours;
        assertEq(_token.nonces(owner), 0);
        assertEq(_token.allowance(owner, _spender), 0);
        bytes32 permit = keccak256(
            abi.encode(
                keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                ),
                owner,
                _spender,
                uint256(10),
                uint256(0),
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(key, keccak256(abi.encodePacked(hex"1901", domain, permit)));
        _token.permit(owner, _spender, 10, deadline, v, r, s);
        assertEq(_token.nonces(owner), 1);
        assertEq(_token.allowance(owner, _spender), 10);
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

    /// @dev Executes all eight committed actions through the DAO and checks the TaikoToken state.
    function _executeL1(Proposal0029Harness _proposal) private {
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

        _executeDaoBatch(_proposal);

        assertEq(_implementationOf(address(token)), tokenImpl);
        assertEq(
            abi.encode(_snapshot(token, timestamp)),
            abi.encode(beforeUpgrade),
            "token state changed"
        );
        assertEq(token.getVotes(_TREASURY), 0);
        assertEq(token.getVotes(L1.ERC20_VAULT), 0);
        assertEq(token.getVotes(_LEGACY_DAO_CONTROLLER), 0);
        assertEq(token.getVotes(address(0)), 0);
        _checkDelegation(token);
    }

    /// @dev The live Bridge sends the governance envelope as the eighth DAO action.
    function _executeDaoBatch(Proposal0029Harness _proposal) private {
        bytes memory batch = _proposal.committedCalldata();
        IBridge bridge = IBridge(L1.BRIDGE);
        uint64 id = bridge.nextMessageId();
        if (block.number == _L1_RELEASE_BLOCK) assertEq(id, _L1_RELEASE_MESSAGE_ID);
        IBridge.Message memory message = _governanceMessage(_proposal, batch, id);
        MainnetDAOController controller = MainnetDAOController(payable(L1.DAO_CONTROLLER));
        address owner = controller.owner();
        bytes32 msgHash = bridge.hashMessage(message);
        vm.expectEmit(L1.BRIDGE);
        emit IBridge.MessageSent(msgHash, message);
        vm.prank(owner);
        controller.execute(batch);
        assertEq(bridge.nextMessageId(), id + 1);
        assertTrue(bridge.isMessageSent(message));
    }

    /// @dev The committed envelope plus the three fields filled in by Bridge.sendMessage.
    function _governanceMessage(
        Proposal0029Harness _proposal,
        bytes memory _batch,
        uint64 _id
    )
        private
        pure
        returns (IBridge.Message memory message_)
    {
        Controller.Action[] memory actions = abi.decode(_batch, (Controller.Action[]));
        assertEq(actions.length, 8);
        assertEq(actions[7].target, L1.BRIDGE);
        message_ = _proposal.decodeSendMessage(actions[7].data);
        assertEq(message_.srcOwner, L1.DAO_CONTROLLER);
        assertEq(message_.to, L2.DELEGATE_CONTROLLER);
        assertEq(message_.destOwner, L2.PERMISSIONLESS_EXECUTOR);
        assertEq(message_.destChainId, 167_000);
        assertEq(message_.gasLimit, 5_000_000);
        message_.id = _id;
        message_.from = L1.DAO_CONTROLLER;
        message_.srcChainId = 1;
    }

    /// @dev Rejects direct delegation in both directions and signed delegation to each excluded
    /// account. A positive control moves real voting power using the same signer, nonce and domain.
    function _checkDelegation(TaikoToken _token) private {
        (address signer, uint256 key) = makeAddrAndKey("Proposal0029 delegator");
        address delegatee = makeAddr("Proposal0029 eligible delegate");
        vm.prank(_TREASURY);
        _token.transfer(signer, 1 ether);

        uint256 nonce = _token.nonces(signer);
        address[4] memory excluded = [address(0), _TREASURY, _LEGACY_DAO_CONTROLLER, L1.ERC20_VAULT];
        for (uint256 i; i < excluded.length; ++i) {
            vm.prank(signer);
            vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
            _token.delegate(excluded[i]);

            vm.prank(excluded[i]);
            vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
            _token.delegate(delegatee);

            _delegateBySig(_token, key, excluded[i], nonce, true);
        }
        assertEq(_token.nonces(signer), nonce);
        uint256 votes = _token.getVotes(delegatee);
        _delegateBySig(_token, key, delegatee, nonce, false);
        assertEq(_token.nonces(signer), nonce + 1);
        assertEq(_token.delegates(signer), delegatee);
        assertEq(_token.getVotes(delegatee), votes + 1 ether);
    }

    /// @dev Signs the actual proxy's EIP-712 delegation message and submits it as a relayer.
    function _delegateBySig(
        TaikoToken _token,
        uint256 _key,
        address _delegatee,
        uint256 _nonce,
        bool _excluded
    )
        private
    {
        uint256 expiry = block.timestamp + 1 hours;
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256("Delegation(address delegatee,uint256 nonce,uint256 expiry)"),
                _delegatee,
                _nonce,
                expiry
            )
        );
        bytes32 digest =
            keccak256(abi.encodePacked(hex"1901", _token.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(_key, digest);
        if (_excluded) vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
        _token.delegateBySig(_delegatee, _nonce, expiry, v, r, s);
    }

    /// @dev Both delivery paths start in NEW state with the same L1 message. The relayer
    /// exercises its encoded gas cap; the destination owner exercises the owner path.
    function _executeL2(Proposal0029Harness _proposal) private {
        IBridge.Message memory message =
            _governanceMessage(_proposal, _proposal.committedCalldata(), _L1_RELEASE_MESSAGE_ID);
        Bridge bridge = Bridge(payable(L2.BRIDGE));
        bytes32 msgHash = bridge.hashMessage(message);
        vm.mockCall(
            L2.SIGNAL_SERVICE,
            abi.encodeCall(ISignalService.verifySignalReceived, (1, L1.BRIDGE, msgHash, bytes(""))),
            ""
        );
        uint256 snapshot = vm.snapshotState();
        _relay(bridge, message, msgHash, message.destOwner);
        assertTrue(vm.revertToState(snapshot));
        _relay(bridge, message, msgHash, makeAddr("Proposal0029 relayer"));
        vm.clearMockedCalls();
    }

    /// @dev Requires a successful invocation of the controller and persisted DONE status.
    function _relay(
        Bridge _bridge,
        IBridge.Message memory _message,
        bytes32 _msgHash,
        address _caller
    )
        private
    {
        vm.prank(_caller);
        (IBridge.Status status, IBridge.StatusReason reason) = _bridge.processMessage(_message, "");
        assertEq(uint8(status), uint8(IBridge.Status.DONE));
        assertEq(uint8(reason), uint8(IBridge.StatusReason.INVOCATION_OK));
        assertEq(uint8(_bridge.messageStatus(_msgHash)), uint8(IBridge.Status.DONE));
    }

    /// @dev Keccak-256 of each deployed runtime, including its constructor immutables and metadata.
    /// The first three hashes are the ERC20, ERC721 and ERC1155 vaults; the last three are
    /// their respective bridged-token implementations.
    function _releaseCodehashes() private view returns (bytes32[6] memory) {
        if (block.chainid == 1) {
            return [
                bytes32(0xa7fc0337ddcafc4f2d9030dc1b0b9645c850f4707d18066fde1e5110142cc526),
                0x1b0bd2bafe9657afe54e3b73b6f68e79bf325b8fdb627bcb518eac4ee1792018,
                0x2a2b8b3821183365e39c75735bba0d4eb5066f4c39bedf50ad3e11a71d38b979,
                0x29f0d3a8405b1bceff43ef030d878d1c785027ee40866ff4a84472d8b30a34bf,
                0xd8817826281abe16d6bf9867e8b4e7560810a072cc3643e9d7ff56bfd32d02c3,
                0xdadbd507693a3c247be20431f85b43f5a307f2b41908970d4f9f19d11368e636
            ];
        }
        return [
            bytes32(0xee86a8c89f4c71c33cb78c7c1ee14a23bd59a5a10ef310af9e814e224db15b62),
            0x80bedc96d56888630497c524ba84be6874d88642cbab983f90fe77466b3ed8a3,
            0x652447ae0143434a92f6b976a7e1a0beeff75b248d4e18ae8483be9fafbd185e,
            0xb26cff26888cbde13369137e38a9e91a0a50209c426336d158e29447b8b3cf21,
            0x076a5a42f0107d8b812945af098affeecb67d88c4eb0ab0d6c0e69e82f0378c2,
            0x7e2055bf44fffc72941efd3f87f58856ea6b05746f907fc63b2a5b6914b50d97
        ];
    }

    /// @dev Checks both directions of each immutable link through the upgraded proxies.
    function _assertVaults(
        Side memory _s,
        Proposal0029.VaultImplementations memory _impls,
        LiveConfig memory _live
    )
        private
        view
    {
        address[3] memory vaultImpls = [_impls.erc20Vault, _impls.erc721Vault, _impls.erc1155Vault];
        address[3] memory tokenImpls =
            [_impls.bridgedERC20, _impls.bridgedERC721, _impls.bridgedERC1155];
        bytes32[6] memory hashes = _releaseCodehashes();
        bytes32[3] memory names = _templateNames();
        for (uint256 i; i < 3; ++i) {
            assertEq(vaultImpls[i].codehash, hashes[i], "unexpected release vault runtime");
            assertEq(tokenImpls[i].codehash, hashes[3 + i], "unexpected release token runtime");
            assertEq(
                DefaultResolver(_s.resolver).resolve(block.chainid, names[i], true), address(0)
            );
            assertEq(BaseVault(_s.vaults[i]).owner(), _live.owner);
            assertEq(_implementationOf(_s.vaults[i]), vaultImpls[i]);
            assertEq(BaseVault(_s.vaults[i]).implementation(), tokenImpls[i]);
            assertEq(BaseVault(_s.vaults[i]).resolver(), _live.resolver);
        }
        assertEq(address(ERC20Vault(_s.vaults[0]).quotaManager()), _live.quotaManager);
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
        sent[0] =
            ERC20Vault(_s.vaults[0]).sendToken(_erc20ReturnOp(_s.peerChainId, _holder, _tokens[0]));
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

    /// @dev Builds the return operation for ten bridged ERC20 units.
    function _erc20ReturnOp(
        uint64 _peerChainId,
        address _holder,
        address _token
    )
        private
        pure
        returns (ERC20Vault.BridgeTransferOp memory)
    {
        return ERC20Vault.BridgeTransferOp({
            destChainId: _peerChainId,
            destOwner: _holder,
            to: _holder,
            fee: 0,
            token: _token,
            gasLimit: 0,
            amount: 10
        });
    }

    /// @dev Names removed by the governance batch, in vault array order.
    function _templateNames() private pure returns (bytes32[3] memory) {
        return [LibNames.B_BRIDGED_ERC20, LibNames.B_BRIDGED_ERC721, LibNames.B_BRIDGED_ERC1155];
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

    /// @dev Selects a read-only RPC fork at the release snapshot, or a supplied pre-execution block.
    /// @param _rpcEnv The RPC URL environment variable for the chain.
    /// @param _blockEnv The optional block-number environment variable for the chain.
    /// @param _chainId The chain ID the RPC must return.
    /// @param _releaseBlock The default block, after all six deployments on this chain.
    /// @return selected_ Whether an RPC URL was supplied and the fork selected.
    function _selectFork(
        string memory _rpcEnv,
        string memory _blockEnv,
        uint256 _chainId,
        uint256 _releaseBlock
    )
        private
        returns (bool selected_)
    {
        string memory rpc = vm.envOr(_rpcEnv, string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true, string.concat(_rpcEnv, " is not set"));
            return false;
        }

        vm.createSelectFork(rpc, vm.envOr(_blockEnv, _releaseBlock));
        assertEq(block.chainid, _chainId, "wrong fork chain");
        return true;
    }
}
