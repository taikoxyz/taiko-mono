// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { CommonTest } from "../CommonTest.sol";
import { FreeMintERC20Token } from "../helpers/FreeMintERC20Token.sol";
import { ERC1155 } from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC721 } from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import { console2 } from "forge-std/src/console2.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { IQuotaManager } from "src/shared/bridge/IQuotaManager.sol";
import { QuotaManager } from "src/shared/bridge/QuotaManager.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";
import { BaseNFTVault } from "src/shared/vault/BaseNFTVault.sol";
import { BaseVault } from "src/shared/vault/BaseVault.sol";
import { ERC1155Vault } from "src/shared/vault/ERC1155Vault.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";
import { ERC721Vault } from "src/shared/vault/ERC721Vault.sol";

/// @dev Base of the three observer assets below. Each of them calls `_recordLockOfCaller` at the
/// start of the transfer function a vault uses to pull the asset in `sendToken`, then completes
/// the transfer with the unmodified OpenZeppelin code. The only call an observer adds is the
/// `inNonReentrant()` view on its caller.
abstract contract VaultLockObserver {
    /// @dev The last account that called the observed transfer function.
    address public lastPuller;

    /// @dev How many times the observed transfer function was called.
    uint256 public pulls;

    /// @dev How many of those calls found the caller's reentrancy lock held.
    uint256 public pullsWhileLocked;

    /// @dev Records whether the caller reports that its reentrancy lock is held.
    function _recordLockOfCaller() internal {
        lastPuller = msg.sender;
        ++pulls;
        if (EssentialContract(msg.sender).inNonReentrant()) ++pullsWhileLocked;
    }
}

/// @dev An ERC20 that observes its caller's lock in `transferFrom`, which `ERC20Vault.sendToken`
/// calls once through `SafeERC20.safeTransferFrom`.
contract LockObservingERC20 is ERC20, VaultLockObserver {
    constructor() ERC20("Lock observer", "OBS") { }

    function mint(address _to, uint256 _amount) external {
        _mint(_to, _amount);
    }

    function transferFrom(
        address _from,
        address _to,
        uint256 _amount
    )
        public
        override
        returns (bool)
    {
        _recordLockOfCaller();
        return super.transferFrom(_from, _to, _amount);
    }
}

/// @dev An ERC721 that observes its caller's lock in `safeTransferFrom`, which
/// `ERC721Vault.sendToken` calls once per token id. Completing the transfer includes the
/// standard `onERC721Received` call to the receiving vault.
contract LockObservingERC721 is ERC721, VaultLockObserver {
    constructor() ERC721("Lock observer", "OBS") { }

    function mint(address _to, uint256 _tokenId) external {
        _mint(_to, _tokenId);
    }

    function safeTransferFrom(
        address _from,
        address _to,
        uint256 _tokenId
    )
        public
        override
    {
        _recordLockOfCaller();
        super.safeTransferFrom(_from, _to, _tokenId);
    }
}

/// @dev An ERC1155 that observes its caller's lock in `safeBatchTransferFrom`, which
/// `ERC1155Vault.sendToken` calls once for all token ids. Completing the transfer includes the
/// standard `onERC1155BatchReceived` call to the receiving vault.
contract LockObservingERC1155 is ERC1155, VaultLockObserver {
    constructor() ERC1155("") { }

    function mint(address _to, uint256 _tokenId, uint256 _amount) external {
        _mint(_to, _tokenId, _amount, "");
    }

    function safeBatchTransferFrom(
        address _from,
        address _to,
        uint256[] memory _tokenIds,
        uint256[] memory _amounts,
        bytes memory _data
    )
        public
        override
    {
        _recordLockOfCaller();
        super.safeBatchTransferFrom(_from, _to, _tokenIds, _amounts, _data);
    }
}

/// @dev Asks a vault for its lock twice in one transaction, forwarding `ALLOWANCE` gas each time,
/// and records the first answer and what each call cost this contract.
contract VaultLockViewGasMeter {
    /// @dev The figure the comment on `Bridge._LOCK_PROBE_GAS_LIMIT` says a proxied
    /// EssentialContract that has not run yet in the transaction stays under. The bridge itself
    /// forwards 30,000.
    uint256 public constant ALLOWANCE = 10_000;

    bool public firstAnswered;
    bool public firstLocked;
    uint256 public firstGas;
    uint256 public secondGas;

    function measure(EssentialContract _vault) external {
        (firstAnswered, firstLocked, firstGas) = _ask(_vault);
        (,, secondGas) = _ask(_vault);
    }

    function _ask(EssentialContract _vault)
        private
        view
        returns (bool answered_, bool locked_, uint256 gasUsed_)
    {
        uint256 gasBefore = gasleft();
        try _vault.inNonReentrant{ gas: ALLOWANCE }() returns (bool locked) {
            answered_ = true;
            locked_ = locked;
        } catch { }
        gasUsed_ = gasBefore - gasleft();
    }
}

/// @dev Checks, against the real vaults, what the lock check in `Bridge.processMessage` assumes
/// about them. When a relayed invocation fails, the bridge looks up `erc20_vault`, `erc721_vault`
/// and `erc1155_vault` in the resolver and, if the recipient is one of them, asks it through
/// `inNonReentrant()` whether its reentrancy lock is held, forwarding at most 30,000 gas. A
/// locked vault makes the call revert with `B_RECIPIENT_LOCKED`; any other failure is recorded as
/// RETRIABLE and the relayer is paid. The check itself is tested with stand-in vaults in
/// `test/shared/bridge/Bridge2_processMessageRecipientLocked.t.sol`.
/// @dev Boundary: the bridge, the resolver and the three vaults are the real contracts behind
/// proxies, deployed and registered by the helpers of `CommonTest` the other vault tests use,
/// and the quota manager of the last test is the real `QuotaManager`. The signal service accepts
/// every proof. Nothing runs on Taiko: its bridge and vaults are addresses in the resolver.
contract TestVaults_bridgeLockCheck is CommonTest {
    bytes private constant _FAKE_PROOF = "";

    /// @dev What a first call through a proxy costs on top of a later one: 2,500 for the proxy
    /// account, 2,000 for its implementation slot and 2,500 for the implementation account.
    uint256 private constant _COLD_SURCHARGES = 7000;

    /// @dev The amount of the token of the quota test that may leave the vault per period.
    uint104 private constant _TOKEN_QUOTA = 100;

    // Contracts on Ethereum
    SignalService private eSignalService;
    Bridge private eBridge;
    ERC20Vault private eERC20Vault;
    ERC721Vault private eERC721Vault;
    ERC1155Vault private eERC1155Vault;

    // Counterparts on Taiko
    address private tBridge = randAddress();
    address private tERC20Vault = randAddress();
    address private tERC721Vault = randAddress();
    address private tERC1155Vault = randAddress();

    function setUpOnEthereum() internal override {
        eSignalService = deploySignalServiceWithoutProof(
            address(this), address(uint160(uint256(keccak256("REMOTE_SIGNAL")))), deployer
        );
        eBridge = deployBridge(
            address(
                new Bridge(address(resolver), address(eSignalService), address(0), address(0), true)
            )
        );
        eERC20Vault = deployERC20Vault();
        eERC721Vault = deployERC721Vault();
        eERC1155Vault = deployERC1155Vault();

        // The bridge pays relayer fees and fee refunds from its own balance.
        vm.deal(address(eBridge), 100 ether);
    }

    function setUpOnTaiko() internal override {
        register("bridge", tBridge);
        register("erc20_vault", tERC20Vault);
        register("erc721_vault", tERC721Vault);
        register("erc1155_vault", tERC1155Vault);
    }

    // ---------------------------------------------------------------
    // The vaults the bridge looks up
    // ---------------------------------------------------------------

    // `Bridge._isVaultLocked` compares the recipient with what its resolver returns for the three
    // vault names on the chain it runs on. Those are the real vaults, behind their proxies.
    function test_resolve_ReturnsTheRealVaultsForTheNamesTheBridgeLooksUp() public view {
        assertEq(block.chainid, ethereumChainId);
        assertEq(eBridge.resolver(), address(resolver));

        _assertIsRegisteredProxiedVault(LibNames.B_ERC20_VAULT, eERC20Vault);
        _assertIsRegisteredProxiedVault(LibNames.B_ERC721_VAULT, eERC721Vault);
        _assertIsRegisteredProxiedVault(LibNames.B_ERC1155_VAULT, eERC1155Vault);
    }

    // ---------------------------------------------------------------
    // inNonReentrant: the answer
    // ---------------------------------------------------------------

    // The ERC20 vault pulls the token once, with `transferFrom`, inside `sendToken`. That is the
    // moment a token contract could call the bridge, and the vault reports its lock as held.
    function test_inNonReentrant_ERC20VaultReportsItsLockWhilePullingTheToken() public {
        LockObservingERC20 token = new LockObservingERC20();
        token.mint(Alice, 10 ether);

        assertFalse(eERC20Vault.inNonReentrant());

        vm.startPrank(Alice);
        token.approve(address(eERC20Vault), 1 ether);
        IBridge.Message memory message = eERC20Vault.sendToken(
            ERC20Vault.BridgeTransferOp({
                destChainId: taikoChainId,
                destOwner: address(0),
                to: Bob,
                fee: 0,
                token: address(token),
                gasLimit: 1_000_000,
                amount: 1 ether
            })
        );
        vm.stopPrank();

        assertEq(token.pulls(), 1);
        assertEq(token.lastPuller(), address(eERC20Vault));
        assertEq(token.pullsWhileLocked(), 1);

        // The observer did not get in the way: the token moved and the message was sent.
        assertEq(token.balanceOf(address(eERC20Vault)), 1 ether);
        assertEq(message.to, tERC20Vault);
        assertTrue(eBridge.isMessageSent(message));

        assertFalse(eERC20Vault.inNonReentrant());
    }

    // The ERC721 vault pulls each token id with a `safeTransferFrom` of its own, all of them
    // inside `sendToken`, and reports its lock as held during every one.
    function test_inNonReentrant_ERC721VaultReportsItsLockWhilePullingTheTokens() public {
        LockObservingERC721 token = new LockObservingERC721();
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        token.mint(Alice, tokenIds[0]);
        token.mint(Alice, tokenIds[1]);

        assertFalse(eERC721Vault.inNonReentrant());

        vm.startPrank(Alice);
        token.setApprovalForAll(address(eERC721Vault), true);
        IBridge.Message memory message = eERC721Vault.sendToken(
            BaseNFTVault.BridgeTransferOp({
                destChainId: taikoChainId,
                destOwner: address(0),
                to: Bob,
                fee: 0,
                token: address(token),
                gasLimit: 1_000_000,
                tokenIds: tokenIds,
                // The ERC721 vault requires an amount of zero for every token id.
                amounts: new uint256[](2)
            })
        );
        vm.stopPrank();

        assertEq(token.pulls(), 2);
        assertEq(token.lastPuller(), address(eERC721Vault));
        assertEq(token.pullsWhileLocked(), 2);

        // The observer did not get in the way: the tokens moved and the message was sent.
        assertEq(token.ownerOf(tokenIds[0]), address(eERC721Vault));
        assertEq(token.ownerOf(tokenIds[1]), address(eERC721Vault));
        assertEq(message.to, tERC721Vault);
        assertTrue(eBridge.isMessageSent(message));

        assertFalse(eERC721Vault.inNonReentrant());
    }

    // The ERC1155 vault pulls all token ids with one `safeBatchTransferFrom` inside `sendToken`,
    // and reports its lock as held during it.
    function test_inNonReentrant_ERC1155VaultReportsItsLockWhilePullingTheTokens() public {
        LockObservingERC1155 token = new LockObservingERC1155();
        uint256[] memory tokenIds = new uint256[](2);
        tokenIds[0] = 1;
        tokenIds[1] = 2;
        uint256[] memory amounts = new uint256[](2);
        amounts[0] = 3;
        amounts[1] = 4;
        token.mint(Alice, tokenIds[0], 10);
        token.mint(Alice, tokenIds[1], 10);

        assertFalse(eERC1155Vault.inNonReentrant());

        vm.startPrank(Alice);
        token.setApprovalForAll(address(eERC1155Vault), true);
        IBridge.Message memory message = eERC1155Vault.sendToken(
            BaseNFTVault.BridgeTransferOp({
                destChainId: taikoChainId,
                destOwner: address(0),
                to: Bob,
                fee: 0,
                token: address(token),
                gasLimit: 1_000_000,
                tokenIds: tokenIds,
                amounts: amounts
            })
        );
        vm.stopPrank();

        assertEq(token.pulls(), 1);
        assertEq(token.lastPuller(), address(eERC1155Vault));
        assertEq(token.pullsWhileLocked(), 1);

        // The observer did not get in the way: the tokens moved and the message was sent.
        assertEq(token.balanceOf(address(eERC1155Vault), tokenIds[0]), amounts[0]);
        assertEq(token.balanceOf(address(eERC1155Vault), tokenIds[1]), amounts[1]);
        assertEq(message.to, tERC1155Vault);
        assertTrue(eBridge.isMessageSent(message));

        assertFalse(eERC1155Vault.inNonReentrant());
    }

    // ---------------------------------------------------------------
    // inNonReentrant: the gas the answer needs
    // ---------------------------------------------------------------

    /// @dev A vault whose answer needed more than the 30,000 gas the bridge forwards would count
    /// as not locked, and the bridge's check would stop working without any other symptom. The
    /// answer costs the most when nothing has touched the vault yet in the transaction. Each real
    /// vault then answers for less than 10,000 gas, a third of what the bridge forwards.
    /// forge-config: default.isolate = true
    function test_inNonReentrant_ERC20VaultAnswersWithinProbeGasWhenCold() public {
        _assertAnswersWithinProbeGasWhenCold("ERC20Vault", eERC20Vault);
    }

    /// @dev Same as the test above, for the ERC721 vault.
    /// forge-config: default.isolate = true
    function test_inNonReentrant_ERC721VaultAnswersWithinProbeGasWhenCold() public {
        _assertAnswersWithinProbeGasWhenCold("ERC721Vault", eERC721Vault);
    }

    /// @dev Same as the test above, for the ERC1155 vault.
    /// forge-config: default.isolate = true
    function test_inNonReentrant_ERC1155VaultAnswersWithinProbeGasWhenCold() public {
        _assertAnswersWithinProbeGasWhenCold("ERC1155Vault", eERC1155Vault);
    }

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    // The flow of the off-chain relayer: an externally owned account sends `processMessage` to
    // the bridge as the outermost call of its transaction, so no vault function is running and
    // no vault lock can be held. A delivery to the real ERC20 vault that fails for an ordinary
    // reason, here message data the vault cannot decode, is recorded as RETRIABLE and the relayer
    // is paid, as before the lock check existed. The bridge asks the vault for its lock once.
    function test_processMessage_RecordsRetriableWhenOffchainRelayerDeliveryToERC20VaultFails()
        public
    {
        IBridge.Message memory message = _messageToERC20Vault(1, Alice, hex"deadbeef");

        assertFalse(eERC20Vault.inNonReentrant());

        _assertRelayRecordsRetriable(message);
    }

    // Known open path, not desired behaviour: the token-quota path of finding M-02 in
    // `audit/bridge-recall-quota-claude-audit.md`. While a token's quota is used up, every
    // relayed delivery of that token fails inside the vault, is recorded as RETRIABLE, and pays
    // the relayer, so its owner has to retry by hand once the quota has refilled. The lock check
    // does not cover it: the vault is asked for its lock and it is not locked. Whoever uses up
    // the quota can do this to the pending deliveries of everyone else.
    function test_processMessage_RecordsRetriableWhenTokenQuotaIsExhausted() public {
        (QuotaManager quotaManager, FreeMintERC20Token token) = _attachQuotaManagerWithTokenQuota();

        // An ordinary delivery to Alice uses up the quota of the token.
        IBridge.Message memory first =
            _messageToERC20Vault(1, Alice, _transferPayload(token, Alice, _TOKEN_QUOTA));
        vm.prank(Carol, Carol);
        (IBridge.Status status,) = eBridge.processMessage(first, _FAKE_PROOF);
        assertTrue(status == IBridge.Status.DONE);
        assertEq(token.balanceOf(Alice), _TOKEN_QUOTA);
        assertEq(quotaManager.availableQuota(address(token), 0), 0);

        // From here on the quota manager refuses the vault any further amount of the token.
        uint256 amount = 1;
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        vm.prank(address(eERC20Vault));
        quotaManager.consumeQuota(address(token), amount);

        // A delivery of the same token to Bob gets as far as that call inside the vault, and
        // fails there.
        IBridge.Message memory second =
            _messageToERC20Vault(2, Bob, _transferPayload(token, Bob, amount));
        uint256 vaultBalance = token.balanceOf(address(eERC20Vault));
        vm.expectCall(
            address(quotaManager),
            abi.encodeCall(IQuotaManager.consumeQuota, (address(token), amount)),
            1
        );

        _assertRelayRecordsRetriable(second);

        // The transfer the vault made before it asked for quota was undone with the invocation.
        assertEq(token.balanceOf(Bob), 0);
        assertEq(token.balanceOf(address(eERC20Vault)), vaultBalance);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    /// @dev Asserts that `_vault` is what the resolver returns for `_name` on this chain, that
    /// it identifies itself by that name, and that it is a proxy.
    /// @param _name The name the bridge looks up.
    /// @param _vault The vault deployed by the standard helper.
    function _assertIsRegisteredProxiedVault(bytes32 _name, BaseVault _vault) private view {
        assertEq(resolver.resolve(block.chainid, _name, true), address(_vault));
        assertEq(_vault.name(), _name);

        // `impl()` reads the implementation from the storage of the contract that is called. It
        // is set in a proxy and zero in an implementation.
        address implementation = _vault.impl();
        assertNotEq(implementation, address(0));
        assertNotEq(implementation, address(_vault));
    }

    /// @dev Asserts that `_vault` answers `inNonReentrant()` for less than
    /// `VaultLockViewGasMeter.ALLOWANCE` gas when nothing has touched it yet in the transaction.
    /// Must run in isolation mode.
    /// @param _label The name of the vault, for logs and failure messages.
    /// @param _vault The vault to ask.
    function _assertAnswersWithinProbeGasWhenCold(
        string memory _label,
        EssentialContract _vault
    )
        private
    {
        VaultLockViewGasMeter meter = new VaultLockViewGasMeter();

        // Read the lock once from here before measuring. In isolation mode the call to the meter
        // below is a transaction of its own, so this read leaves nothing warm for it. Without
        // isolation it would, and the last assertion would fail: this is how the test notices if
        // the `isolate` setting above it is not applied.
        assertFalse(_vault.inNonReentrant(), string.concat(_label, " is locked at rest"));

        meter.measure(_vault);

        assertTrue(
            meter.firstAnswered(), string.concat(_label, " did not answer within the allowance")
        );
        assertFalse(meter.firstLocked(), string.concat(_label, " answered that it is locked"));

        // What the first call cost the meter: the gas the vault used out of the allowance, plus
        // the meter's own cold access to the proxy.
        uint256 coldGas = meter.firstGas();
        uint256 warmGas = meter.secondGas();
        console2.log(string.concat(_label, ".inNonReentrant() through the cold proxy:"), coldGas);
        console2.log(string.concat(_label, ".inNonReentrant() through the warm proxy:"), warmGas);
        assertLt(coldGas, meter.ALLOWANCE(), _label);

        // The second call ran the same code with everything warm. If the first one did not cost
        // more by all three cold surcharges, it was not cold and the lines above prove nothing.
        // A warm account or slot would shrink the gap by 2,000 or more; the 100 gas of slack is
        // for instructions that may differ between the two calls.
        assertGt(coldGas + 100, warmGas + _COLD_SURCHARGES, _label);
    }

    /// @dev Attaches a real quota manager to the ERC20 vault, the way mainnet did and
    /// `ERC20Vault_quotaRecall.t.sol` does: the quota manager is bound to the vault proxy, then
    /// the proxy is upgraded to an implementation that carries the quota manager. Also creates a
    /// token that is canonical on Ethereum, funds the vault with it as earlier deposits would
    /// have, and limits it to `_TOKEN_QUOTA` per period.
    /// @return quotaManager_ The quota manager.
    /// @return token_ The token.
    function _attachQuotaManagerWithTokenQuota()
        private
        returns (QuotaManager quotaManager_, FreeMintERC20Token token_)
    {
        token_ = new FreeMintERC20Token("ERC20", "ERC20");
        token_.mint(address(eERC20Vault));

        vm.startPrank(deployer);
        quotaManager_ = deployQuotaManager(address(0), address(eERC20Vault));
        // The upgrade keeps the bridged token implementation the vault was deployed with.
        address bridgedTokenImpl = eERC20Vault.implementation();
        eERC20Vault.upgradeTo(
            address(new ERC20Vault(address(resolver), address(quotaManager_), bridgedTokenImpl))
        );
        quotaManager_.updateQuota(address(token_), _TOKEN_QUOTA);
        vm.stopPrank();

        assertEq(address(eERC20Vault.quotaManager()), address(quotaManager_));
        assertEq(
            resolver.resolve(block.chainid, LibNames.B_ERC20_VAULT, true), address(eERC20Vault)
        );
    }

    /// @dev The payload the ERC20 vault on Taiko sends for a withdrawal of `_amount` of `_token`,
    /// a token that is canonical on Ethereum, to `_to`.
    /// @param _token The token.
    /// @param _to The recipient on Ethereum, who also sent the withdrawal on Taiko.
    /// @param _amount The amount.
    /// @return The payload of `ERC20Vault.onMessageInvocation`.
    function _transferPayload(
        FreeMintERC20Token _token,
        address _to,
        uint256 _amount
    )
        private
        view
        returns (bytes memory)
    {
        ERC20Vault.CanonicalERC20 memory canonical = ERC20Vault.CanonicalERC20({
            chainId: ethereumChainId,
            addr: address(_token),
            decimals: _token.decimals(),
            symbol: _token.symbol(),
            name: _token.name()
        });
        return abi.encode(canonical, _to, _to, _amount);
    }

    /// @dev A message from the ERC20 vault on Taiko to the ERC20 vault on Ethereum, owned by
    /// `_owner`. It carries a fee and a gas limit, so a relayer may process it, and no value.
    /// @param _id The message id.
    /// @param _owner The owner of the message on both chains.
    /// @param _payload The argument of the vault's `onMessageInvocation`.
    /// @return message_ The message.
    function _messageToERC20Vault(
        uint64 _id,
        address _owner,
        bytes memory _payload
    )
        private
        view
        returns (IBridge.Message memory message_)
    {
        message_.id = _id;
        message_.from = tERC20Vault;
        message_.srcChainId = taikoChainId;
        message_.destChainId = ethereumChainId;
        message_.srcOwner = _owner;
        message_.destOwner = _owner;
        message_.to = address(eERC20Vault);
        message_.value = 0;
        message_.fee = 0.001 ether;
        message_.gasLimit = 1_000_000;
        message_.data = abi.encodeCall(IMessageInvocable.onMessageInvocation, (_payload));
    }

    /// @dev Relays `_message` the way the off-chain relayer does, with Carol calling
    /// `processMessage` directly, and asserts that the bridge invoked the vault, asked it for
    /// its lock exactly once, recorded the message as RETRIABLE, paid the relayer out of the fee
    /// and refunded the rest of the fee to the owner.
    /// @dev The two expected call counts are checked when the test ends, so the test must not
    /// read the vault's lock itself after calling this.
    /// @param _message The message to relay. Its owner must not be Carol.
    function _assertRelayRecordsRetriable(IBridge.Message memory _message) private {
        bytes32 msgHash = eBridge.hashMessage(_message);
        uint256 relayerBalance = Carol.balance;
        uint256 ownerBalance = _message.destOwner.balance;
        uint256 bridgeBalance = address(eBridge).balance;

        vm.expectCall(_message.to, _message.data, 1);
        vm.expectCall(_message.to, abi.encodeCall(EssentialContract.inNonReentrant, ()), 1);
        vm.expectEmit(address(eBridge));
        emit IBridge.MessageStatusChanged(msgHash, IBridge.Status.RETRIABLE);

        vm.prank(Carol, Carol);
        (IBridge.Status status, IBridge.StatusReason reason) =
            eBridge.processMessage(_message, _FAKE_PROOF);

        assertTrue(status == IBridge.Status.RETRIABLE);
        assertTrue(reason == IBridge.StatusReason.INVOCATION_FAILED);
        assertTrue(eBridge.messageStatus(msgHash) == IBridge.Status.RETRIABLE);

        uint256 relayerFee = Carol.balance - relayerBalance;
        assertGt(relayerFee, 0);
        assertEq(_message.destOwner.balance - ownerBalance, _message.fee - relayerFee);
        assertEq(bridgeBalance - address(eBridge).balance, _message.fee);
    }
}
