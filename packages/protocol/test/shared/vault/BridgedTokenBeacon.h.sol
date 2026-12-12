// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../CommonTest.sol";
import { BeaconProxy } from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { ERC1155 } from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { ERC721 } from "@openzeppelin/contracts/token/ERC721/ERC721.sol";

// ---------------------------------------------------------------
// Canonical tokens
// ---------------------------------------------------------------

/// @dev A canonical ERC20 with configurable decimals that anyone can mint.
contract CanonicalERC20Token is ERC20 {
    uint8 private immutable _decimals;

    constructor(string memory _name, string memory _symbol, uint8 _dec) ERC20(_name, _symbol) {
        _decimals = _dec;
    }

    function mint(address _to, uint256 _amount) external {
        _mint(_to, _amount);
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }
}

/// @dev A canonical ERC721 that anyone can mint.
contract CanonicalERC721Token is ERC721 {
    constructor(string memory _name, string memory _symbol) ERC721(_name, _symbol) { }

    function mint(address _to, uint256 _tokenId) external {
        _mint(_to, _tokenId);
    }
}

/// @dev A canonical ERC1155 that anyone can mint. `name` and `symbol` are optional in ERC1155;
/// the vault reads them when they exist.
contract CanonicalERC1155Token is ERC1155 {
    string public name;
    string public symbol;

    constructor(
        string memory _name,
        string memory _symbol
    )
        ERC1155("https://example.com/{id}")
    {
        name = _name;
        symbol = _symbol;
    }

    function mint(address _to, uint256 _tokenId, uint256 _amount) external {
        _mint(_to, _tokenId, _amount, "");
    }
}

// ---------------------------------------------------------------
// Bridged token implementations a vault upgrade switches to
// ---------------------------------------------------------------

/// @dev A later `BridgedERC20V2`: same storage, one more function.
contract BridgedERC20V2_Versioned is BridgedERC20V2 {
    constructor(address _erc20Vault) BridgedERC20V2(_erc20Vault, false) { }

    function version() external pure returns (uint256) {
        return 3;
    }
}

/// @dev A later `BridgedERC721`: same storage, one more function.
contract BridgedERC721_Versioned is BridgedERC721 {
    constructor(address _erc721Vault) BridgedERC721(_erc721Vault) { }

    function version() external pure returns (uint256) {
        return 2;
    }
}

/// @dev A later `BridgedERC1155`: same storage, one more function.
contract BridgedERC1155_Versioned is BridgedERC1155 {
    constructor(address _erc1155Vault) BridgedERC1155(_erc1155Vault) { }

    function version() external pure returns (uint256) {
        return 2;
    }
}

/// @dev A later `BridgedERC20V2` whose version is chosen at deployment, so that a test can tell
/// several of them apart.
contract BridgedERC20V2_VersionedAs is BridgedERC20V2 {
    uint256 public immutable version;

    constructor(address _erc20Vault, uint256 _version) BridgedERC20V2(_erc20Vault, false) {
        version = _version;
    }
}

/// @dev The ERC721 counterpart of `BridgedERC20V2_VersionedAs`.
contract BridgedERC721_VersionedAs is BridgedERC721 {
    uint256 public immutable version;

    constructor(address _erc721Vault, uint256 _version) BridgedERC721(_erc721Vault) {
        version = _version;
    }
}

/// @dev The ERC1155 counterpart of `BridgedERC20V2_VersionedAs`.
contract BridgedERC1155_VersionedAs is BridgedERC1155 {
    uint256 public immutable version;

    constructor(address _erc1155Vault, uint256 _version) BridgedERC1155(_erc1155Vault) {
        version = _version;
    }
}

/// @dev Used on `version()`, which only the implementations above have.
interface IVersioned {
    function version() external view returns (uint256);
}

/// @dev A logic contract that answers `proxiableUUID()` when called directly, as a UUPS logic
/// contract does, but with a slot that is not the ERC-1967 implementation slot.
contract LogicWithForeignProxiableUUID {
    function proxiableUUID() external pure returns (bytes32) {
        return keccak256("another.proxy.implementation");
    }
}

/// @dev A beacon that names whatever it is deployed with as its implementation. OpenZeppelin's
/// `UpgradeableBeacon` and the vaults refuse an implementation without code; this one does not.
contract BeaconNamingAnyImplementation is IBeacon {
    address public immutable override implementation;

    constructor(address _implementation) {
        implementation = _implementation;
    }
}

    // ---------------------------------------------------------------
    // Vault implementations from before the vaults became beacons
    // ---------------------------------------------------------------

    /// @dev Stands for an ERC20Vault implementation from before the vaults became beacons: it deploys
    /// a bridged token the way the vault used to, as an ERC-1967 proxy that has its own implementation
    /// slot. A test upgrades the vault to it, deploys the legacy tokens, and upgrades the vault back.
    contract ERC20Vault_DeployingERC1967Proxies is ERC20Vault {
        constructor(
            address _resolver,
            address _quotaManager,
            address _bridgedTokenImpl
        )
            ERC20Vault(_resolver, _quotaManager, _bridgedTokenImpl)
        { }

        function deployLegacyBridgedToken(
            CanonicalERC20 calldata _ctoken,
            address _impl
        )
            external
            onlyOwner
            returns (address btoken_)
        {
            bytes memory data = abi.encodeCall(
                IBridgedERC20Initializable.init,
                (
                    owner(),
                    _ctoken.addr,
                    _ctoken.chainId,
                    _ctoken.decimals,
                    _ctoken.symbol,
                    _ctoken.name
                )
            );
            btoken_ = address(new ERC1967Proxy(_impl, data));
            bridgedToCanonical[btoken_] = _ctoken;
            canonicalToBridged[_ctoken.chainId][_ctoken.addr] = btoken_;
        }
    }

    /// @dev The ERC721 counterpart of `ERC20Vault_DeployingERC1967Proxies`.
    contract ERC721Vault_DeployingERC1967Proxies is ERC721Vault {
        constructor(
            address _resolver,
            address _bridgedTokenImpl
        )
            ERC721Vault(_resolver, _bridgedTokenImpl)
        { }

        function deployLegacyBridgedToken(
            CanonicalNFT calldata _ctoken,
            address _impl
        )
            external
            onlyOwner
            returns (address btoken_)
        {
            bytes memory data = abi.encodeCall(
                IBridgedERC721Initializable.init,
                (owner(), _ctoken.addr, _ctoken.chainId, _ctoken.symbol, _ctoken.name)
            );
            btoken_ = address(new ERC1967Proxy(_impl, data));
            bridgedToCanonical[btoken_] = _ctoken;
            canonicalToBridged[_ctoken.chainId][_ctoken.addr] = btoken_;
        }
    }

    /// @dev The ERC1155 counterpart of `ERC20Vault_DeployingERC1967Proxies`.
    contract ERC1155Vault_DeployingERC1967Proxies is ERC1155Vault {
        constructor(
            address _resolver,
            address _bridgedTokenImpl
        )
            ERC1155Vault(_resolver, _bridgedTokenImpl)
        { }

        function deployLegacyBridgedToken(
            CanonicalNFT calldata _ctoken,
            address _impl
        )
            external
            onlyOwner
            returns (address btoken_)
        {
            bytes memory data = abi.encodeCall(
                IBridgedERC1155Initializable.init,
                (owner(), _ctoken.addr, _ctoken.chainId, _ctoken.symbol, _ctoken.name)
            );
            btoken_ = address(new ERC1967Proxy(_impl, data));
            bridgedToCanonical[btoken_] = _ctoken;
            canonicalToBridged[_ctoken.chainId][_ctoken.addr] = btoken_;
        }
    }

    // ---------------------------------------------------------------
    // Shared setup
    // ---------------------------------------------------------------

    /// @dev Two chains in one test EVM, each with a real `Bridge` and a real `SignalService`. The two
    /// signal services are linked (see `SignalService_ReadingRemoteStorage`): a message is delivered or
    /// recalled only if the other bridge really sent the signal. Only the merkle proof is not
    /// exercised. Tokens are canonical on Ethereum and bridged on Taiko.
    abstract contract BridgedTokenBeaconTestBase is CommonTest {
        /// @dev bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)
        bytes32 internal constant IMPLEMENTATION_SLOT =
            0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        /// @dev bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1)
        bytes32 internal constant ADMIN_SLOT =
            0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;
        /// @dev bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1)
        bytes32 internal constant BEACON_SLOT =
            0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;

        string internal constant NOT_ACTIVE_PROXY = "Function must be called through active proxy";
        string internal constant NOT_OWNER = "Ownable: caller is not the owner";
        string internal constant ALREADY_INITIALIZED =
            "Initializable: contract is already initialized";

        uint256 internal constant AlicePK = 0x1;

        SignalService internal eSignalService;
        Bridge internal eBridge;

        SignalService internal tSignalService;
        Bridge internal tBridge;

        function setUpOnEthereum() internal virtual override {
            // A placeholder remote: `setUpOnTaiko` links this signal service to Taiko's.
            eSignalService = deploySignalServiceWithoutProof(address(this), randAddress(), deployer);
            eBridge = _deployRealBridge(eSignalService);
        }

        function setUpOnTaiko() internal virtual override {
            tSignalService = deployLinkedSignalService(eSignalService, deployer);
            tBridge = _deployRealBridge(tSignalService);
        }

        /// @dev Delivers `_message` on its destination chain, as its destination owner, and requires
        /// the invocation of the destination vault to succeed. Returns on the destination chain.
        function _deliver(IBridge.Message memory _message) internal {
            vm.chainId(_message.destChainId);
            Bridge bridge = _bridgeOn(_message.destChainId);
            vm.prank(_message.destOwner);
            (IBridge.Status status, IBridge.StatusReason reason) =
                bridge.processMessage(_message, "");
            assertTrue(status == IBridge.Status.DONE, "message not delivered");
            assertTrue(reason == IBridge.StatusReason.INVOCATION_OK, "message not invoked");
        }

        /// @dev Fails `_message` for good on its destination chain, the way its destination owner can
        /// once a delivery attempt has failed: `_destVault` is paused for the attempt. Returns on the
        /// source chain, where the message can then be recalled.
        function _failDelivery(
            IBridge.Message memory _message,
            EssentialContract _destVault
        )
            internal
        {
            vm.chainId(_message.destChainId);
            Bridge bridge = _bridgeOn(_message.destChainId);

            vm.prank(deployer);
            _destVault.pause();

            vm.prank(_message.destOwner);
            (IBridge.Status status,) = bridge.processMessage(_message, "");
            assertTrue(status == IBridge.Status.RETRIABLE, "delivery did not fail");

            vm.prank(_message.destOwner);
            bridge.failMessage(_message);

            vm.prank(deployer);
            _destVault.unpause();

            vm.chainId(_message.srcChainId);
        }

        function _bridgeOn(uint64 _chainId) internal view returns (Bridge) {
            return _chainId == taikoChainId ? tBridge : eBridge;
        }

        /// @dev The address of the next contract `_creator` creates. A contract created by a vault
        /// (proxy) is a bridged token.
        function _nextCreateAddress(address _creator) internal view returns (address) {
            return vm.computeCreateAddress(_creator, vm.getNonce(_creator));
        }

        function _implementationSlot(address _proxy) internal view returns (address) {
            return address(uint160(uint256(vm.load(_proxy, IMPLEMENTATION_SLOT))));
        }

        /// @dev Asserts that `_token` is an OpenZeppelin `BeaconProxy` whose beacon is `_vault` and
        /// that has no implementation of its own: the ERC-1967 beacon slot holds the vault, the
        /// ERC-1967 implementation and admin slots are empty and `impl()` returns zero.
        function _assertIsBeaconProxyOf(address _token, address _vault) internal view {
            assertEq(_token.codehash, keccak256(type(BeaconProxy).runtimeCode), "not a BeaconProxy");
            assertEq(
                vm.load(_token, BEACON_SLOT), bytes32(uint256(uint160(_vault))), "wrong beacon"
            );
            assertEq(vm.load(_token, IMPLEMENTATION_SLOT), bytes32(0), "implementation slot set");
            assertEq(vm.load(_token, ADMIN_SLOT), bytes32(0), "admin slot set");
            assertEq(EssentialContract(_token).impl(), address(0), "impl() not zero");
        }

        /// @dev Asserts that no storage slot of `_account` was written since `vm.record()`.
        function _assertNoStorageWrites(address _account) internal {
            (, bytes32[] memory writes) = vm.accesses(_account);
            assertEq(writes.length, 0, "storage written");
        }

        /// @dev Reads OZ `Initializable._initialized` (slot 0, offset 0; see the `*_Layout.sol` files).
        function _initializedVersion(address _proxy) internal view returns (uint8) {
            return uint8(uint256(vm.load(_proxy, bytes32(0))));
        }

        function _toArray(uint256 _value) internal pure returns (uint256[] memory array_) {
            array_ = new uint256[](1);
            array_[0] = _value;
        }

        function _deployRealBridge(SignalService _signalService) private returns (Bridge) {
            return deployBridge(
                address(
                    new Bridge(
                        address(resolver), address(_signalService), address(0), address(0), true
                    )
                )
            );
        }
    }

    /// @dev `BridgedTokenBeaconTestBase` with an ERC20Vault on each chain and three canonical ERC20s
    /// on Ethereum.
    abstract contract BridgedERC20BeaconTestBase is BridgedTokenBeaconTestBase {
        ERC20Vault internal eVault;
        ERC20Vault internal tVault;

        CanonicalERC20Token internal eTokenA;
        CanonicalERC20Token internal eTokenB;
        CanonicalERC20Token internal eTokenC;

        function setUpOnEthereum() internal virtual override {
            super.setUpOnEthereum();
            eVault = deployERC20Vault();
            eTokenA = new CanonicalERC20Token("Token A", "TKA", 18);
            eTokenB = new CanonicalERC20Token("Token B", "TKB", 6);
            eTokenC = new CanonicalERC20Token("Token C", "TKC", 8);
        }

        function setUpOnTaiko() internal virtual override {
            super.setUpOnTaiko();
            tVault = deployERC20Vault();
        }

        function _canonical(CanonicalERC20Token _token)
            internal
            view
            returns (ERC20Vault.CanonicalERC20 memory)
        {
            return ERC20Vault.CanonicalERC20({
                chainId: ethereumChainId,
                addr: address(_token),
                decimals: _token.decimals(),
                symbol: _token.symbol(),
                name: _token.name()
            });
        }

        /// @dev `_from` locks `_amount` of freshly minted `_token` in the Ethereum vault for `_to` on
        /// Taiko. The message is not delivered. Returns on Ethereum.
        function _sendToTaiko(
            CanonicalERC20Token _token,
            address _from,
            address _to,
            uint256 _amount
        )
            internal
            returns (IBridge.Message memory message_)
        {
            vm.chainId(ethereumChainId);
            _token.mint(_from, _amount);

            vm.startPrank(_from);
            _token.approve(address(eVault), _amount);
            message_ = eVault.sendToken(
                ERC20Vault.BridgeTransferOp({
                    destChainId: taikoChainId,
                    destOwner: _to,
                    to: _to,
                    fee: 0,
                    token: address(_token),
                    gasLimit: 0,
                    amount: _amount
                })
            );
            vm.stopPrank();
        }

        /// @dev Bridges `_amount` of `_token` from `_from` on Ethereum to `_to` on Taiko through both
        /// vaults and both bridges. Returns on Taiko.
        /// @return btoken_ The bridged token on Taiko.
        function _bridgeIn(
            CanonicalERC20Token _token,
            address _from,
            address _to,
            uint256 _amount
        )
            internal
            returns (address btoken_)
        {
            _deliver(_sendToTaiko(_token, _from, _to, _amount));
            btoken_ = tVault.canonicalToBridged(ethereumChainId, address(_token));
        }

        /// @dev `_from` hands `_amount` of the bridged token `_btoken` to the Taiko vault, which burns
        /// it, for `_to` on Ethereum. The message is not delivered. Returns on Taiko.
        function _sendToEthereum(
            address _btoken,
            address _from,
            address _to,
            uint256 _amount
        )
            internal
            returns (IBridge.Message memory message_)
        {
            vm.chainId(taikoChainId);

            vm.startPrank(_from);
            IERC20(_btoken).approve(address(tVault), _amount);
            message_ = tVault.sendToken(
                ERC20Vault.BridgeTransferOp({
                    destChainId: ethereumChainId,
                    destOwner: _to,
                    to: _to,
                    fee: 0,
                    token: _btoken,
                    gasLimit: 0,
                    amount: _amount
                })
            );
            vm.stopPrank();
        }

        /// @dev Upgrades the Taiko vault, as its owner, to a new `ERC20Vault` implementation that
        /// names `_bridgedTokenImpl`.
        /// @return vaultImpl_ The new vault implementation.
        function _upgradeVault(address _bridgedTokenImpl) internal returns (address vaultImpl_) {
            vaultImpl_ = address(new ERC20Vault(address(resolver), address(0), _bridgedTokenImpl));
            address vaultOwner = tVault.owner();
            vm.prank(vaultOwner);
            tVault.upgradeTo(vaultImpl_);
        }

        /// @dev Deploys a bridged token for `_token` the way the Taiko vault did before it became a
        /// beacon: as an ERC-1967 proxy over `_legacyImpl`, owned by the vault owner and registered in
        /// the vault. The vault runs the same implementation before and after. Returns on Taiko.
        /// @return btoken_ The legacy bridged token.
        function _deployLegacyBridgedToken(
            CanonicalERC20Token _token,
            address _legacyImpl
        )
            internal
            returns (address btoken_)
        {
            vm.chainId(taikoChainId);
            ERC20Vault.CanonicalERC20 memory ctoken = _canonical(_token);
            address vaultOwner = tVault.owner();
            address vaultImpl = tVault.impl();
            address oldVaultImpl = address(
                new ERC20Vault_DeployingERC1967Proxies(
                    address(resolver), address(0), tVault.implementation()
                )
            );

            vm.startPrank(vaultOwner);
            tVault.upgradeTo(oldVaultImpl);
            btoken_ = ERC20Vault_DeployingERC1967Proxies(address(tVault))
                .deployLegacyBridgedToken(ctoken, _legacyImpl);
            tVault.upgradeTo(vaultImpl);
            vm.stopPrank();
        }

        /// @dev The EIP-712 domain separator a bridged ERC20 is expected to use.
        function _domainSeparator(
            address _token,
            string memory _name,
            string memory _version
        )
            internal
            view
            returns (bytes32)
        {
            return keccak256(
                abi.encode(
                    keccak256(
                        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                    ),
                    keccak256(bytes(_name)),
                    keccak256(bytes(_version)),
                    block.chainid,
                    _token
                )
            );
        }

        /// @dev Signs an EIP-2612 permit of `_token` over `_domainSeparator`.
        function _signPermit(
            uint256 _pk,
            bytes32 _separator,
            address _spender,
            uint256 _value,
            uint256 _nonce,
            uint256 _deadline
        )
            internal
            pure
            returns (uint8 v_, bytes32 r_, bytes32 s_)
        {
            bytes32 structHash = keccak256(
                abi.encode(
                    keccak256(
                        "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                    ),
                    vm.addr(_pk),
                    _spender,
                    _value,
                    _nonce,
                    _deadline
                )
            );
            (v_, r_, s_) =
                vm.sign(_pk, keccak256(abi.encodePacked("\x19\x01", _separator, structHash)));
        }
    }

    /// @dev `BridgedTokenBeaconTestBase` with an ERC721Vault on each chain and three canonical
    /// collections on Ethereum.
    abstract contract BridgedERC721BeaconTestBase is BridgedTokenBeaconTestBase {
        ERC721Vault internal eVault;
        ERC721Vault internal tVault;

        CanonicalERC721Token internal eNftA;
        CanonicalERC721Token internal eNftB;
        CanonicalERC721Token internal eNftC;

        function setUpOnEthereum() internal virtual override {
            super.setUpOnEthereum();
            eVault = deployERC721Vault();
            eNftA = new CanonicalERC721Token("Collection A", "NFTA");
            eNftB = new CanonicalERC721Token("Collection B", "NFTB");
            eNftC = new CanonicalERC721Token("Collection C", "NFTC");
        }

        function setUpOnTaiko() internal virtual override {
            super.setUpOnTaiko();
            tVault = deployERC721Vault();
        }

        function _canonical(CanonicalERC721Token _token)
            internal
            view
            returns (BaseNFTVault.CanonicalNFT memory)
        {
            return BaseNFTVault.CanonicalNFT({
                chainId: ethereumChainId,
                addr: address(_token),
                symbol: _token.symbol(),
                name: _token.name()
            });
        }

        /// @dev `_from` locks the freshly minted `_tokenIds` of `_token` in the Ethereum vault for
        /// `_to` on Taiko. The message is not delivered. Returns on Ethereum.
        function _sendToTaiko(
            CanonicalERC721Token _token,
            address _from,
            address _to,
            uint256[] memory _tokenIds
        )
            internal
            returns (IBridge.Message memory message_)
        {
            vm.chainId(ethereumChainId);
            for (uint256 i; i < _tokenIds.length; ++i) {
                _token.mint(_from, _tokenIds[i]);
            }

            vm.startPrank(_from);
            _token.setApprovalForAll(address(eVault), true);
            message_ = eVault.sendToken(_op(taikoChainId, _to, address(_token), _tokenIds));
            vm.stopPrank();
        }

        /// @dev Bridges `_tokenIds` of `_token` from `_from` on Ethereum to `_to` on Taiko through
        /// both vaults and both bridges. Returns on Taiko.
        /// @return btoken_ The bridged token on Taiko.
        function _bridgeIn(
            CanonicalERC721Token _token,
            address _from,
            address _to,
            uint256[] memory _tokenIds
        )
            internal
            returns (address btoken_)
        {
            _deliver(_sendToTaiko(_token, _from, _to, _tokenIds));
            btoken_ = tVault.canonicalToBridged(ethereumChainId, address(_token));
        }

        function _bridgeIn(
            CanonicalERC721Token _token,
            address _from,
            address _to,
            uint256 _tokenId
        )
            internal
            returns (address)
        {
            return _bridgeIn(_token, _from, _to, _toArray(_tokenId));
        }

        /// @dev `_from` hands `_tokenId` of the bridged token `_btoken` to the Taiko vault, which
        /// burns it, for `_to` on Ethereum. The message is not delivered. Returns on Taiko.
        function _sendToEthereum(
            address _btoken,
            address _from,
            address _to,
            uint256 _tokenId
        )
            internal
            returns (IBridge.Message memory message_)
        {
            vm.chainId(taikoChainId);

            vm.startPrank(_from);
            IERC721(_btoken).approve(address(tVault), _tokenId);
            message_ = tVault.sendToken(_op(ethereumChainId, _to, _btoken, _toArray(_tokenId)));
            vm.stopPrank();
        }

        function _op(
            uint64 _destChainId,
            address _to,
            address _token,
            uint256[] memory _tokenIds
        )
            internal
            pure
            returns (BaseNFTVault.BridgeTransferOp memory)
        {
            return BaseNFTVault.BridgeTransferOp({
                destChainId: _destChainId,
                destOwner: _to,
                to: _to,
                fee: 0,
                token: _token,
                gasLimit: 0,
                tokenIds: _tokenIds,
                // The ERC721Vault requires every amount to be zero.
                amounts: new uint256[](_tokenIds.length)
            });
        }

        /// @dev Upgrades the Taiko vault, as its owner, to a new `ERC721Vault` implementation that
        /// names `_bridgedTokenImpl`.
        /// @return vaultImpl_ The new vault implementation.
        function _upgradeVault(address _bridgedTokenImpl) internal returns (address vaultImpl_) {
            vaultImpl_ = address(new ERC721Vault(address(resolver), _bridgedTokenImpl));
            address vaultOwner = tVault.owner();
            vm.prank(vaultOwner);
            tVault.upgradeTo(vaultImpl_);
        }

        /// @dev Deploys a bridged token for `_token` the way the Taiko vault did before it became a
        /// beacon: as an ERC-1967 proxy over `_legacyImpl`, owned by the vault owner and registered in
        /// the vault. The vault runs the same implementation before and after. Returns on Taiko.
        /// @return btoken_ The legacy bridged token.
        function _deployLegacyBridgedToken(
            CanonicalERC721Token _token,
            address _legacyImpl
        )
            internal
            returns (address btoken_)
        {
            vm.chainId(taikoChainId);
            BaseNFTVault.CanonicalNFT memory ctoken = _canonical(_token);
            address vaultOwner = tVault.owner();
            address vaultImpl = tVault.impl();
            address oldVaultImpl = address(
                new ERC721Vault_DeployingERC1967Proxies(address(resolver), tVault.implementation())
            );

            vm.startPrank(vaultOwner);
            tVault.upgradeTo(oldVaultImpl);
            btoken_ = ERC721Vault_DeployingERC1967Proxies(address(tVault))
                .deployLegacyBridgedToken(ctoken, _legacyImpl);
            tVault.upgradeTo(vaultImpl);
            vm.stopPrank();
        }
    }

    /// @dev `BridgedTokenBeaconTestBase` with an ERC1155Vault on each chain and three canonical
    /// collections on Ethereum.
    abstract contract BridgedERC1155BeaconTestBase is BridgedTokenBeaconTestBase {
        ERC1155Vault internal eVault;
        ERC1155Vault internal tVault;

        CanonicalERC1155Token internal eNftA;
        CanonicalERC1155Token internal eNftB;
        CanonicalERC1155Token internal eNftC;

        function setUpOnEthereum() internal virtual override {
            super.setUpOnEthereum();
            eVault = deployERC1155Vault();
            eNftA = new CanonicalERC1155Token("Collection A", "MTA");
            eNftB = new CanonicalERC1155Token("Collection B", "MTB");
            eNftC = new CanonicalERC1155Token("Collection C", "MTC");
        }

        function setUpOnTaiko() internal virtual override {
            super.setUpOnTaiko();
            tVault = deployERC1155Vault();
        }

        function _canonical(CanonicalERC1155Token _token)
            internal
            view
            returns (BaseNFTVault.CanonicalNFT memory)
        {
            return BaseNFTVault.CanonicalNFT({
                chainId: ethereumChainId,
                addr: address(_token),
                symbol: _token.symbol(),
                name: _token.name()
            });
        }

        /// @dev `_from` locks freshly minted `_amounts` of `_tokenIds` of `_token` in the Ethereum
        /// vault for `_to` on Taiko. The message is not delivered. Returns on Ethereum.
        function _sendToTaiko(
            CanonicalERC1155Token _token,
            address _from,
            address _to,
            uint256[] memory _tokenIds,
            uint256[] memory _amounts
        )
            internal
            returns (IBridge.Message memory message_)
        {
            vm.chainId(ethereumChainId);
            for (uint256 i; i < _tokenIds.length; ++i) {
                _token.mint(_from, _tokenIds[i], _amounts[i]);
            }

            vm.startPrank(_from);
            _token.setApprovalForAll(address(eVault), true);
            message_ = eVault.sendToken(
                _op(taikoChainId, _to, address(_token), _tokenIds, _amounts)
            );
            vm.stopPrank();
        }

        /// @dev Bridges `_amounts` of `_tokenIds` of `_token` from `_from` on Ethereum to `_to` on
        /// Taiko through both vaults and both bridges. Returns on Taiko.
        /// @return btoken_ The bridged token on Taiko.
        function _bridgeIn(
            CanonicalERC1155Token _token,
            address _from,
            address _to,
            uint256[] memory _tokenIds,
            uint256[] memory _amounts
        )
            internal
            returns (address btoken_)
        {
            _deliver(_sendToTaiko(_token, _from, _to, _tokenIds, _amounts));
            btoken_ = tVault.canonicalToBridged(ethereumChainId, address(_token));
        }

        function _bridgeIn(
            CanonicalERC1155Token _token,
            address _from,
            address _to,
            uint256 _tokenId,
            uint256 _amount
        )
            internal
            returns (address)
        {
            return _bridgeIn(_token, _from, _to, _toArray(_tokenId), _toArray(_amount));
        }

        /// @dev `_from` hands `_amount` of `_tokenId` of the bridged token `_btoken` to the Taiko
        /// vault, which burns it, for `_to` on Ethereum. The message is not delivered. Returns on
        /// Taiko.
        function _sendToEthereum(
            address _btoken,
            address _from,
            address _to,
            uint256 _tokenId,
            uint256 _amount
        )
            internal
            returns (IBridge.Message memory message_)
        {
            vm.chainId(taikoChainId);

            vm.startPrank(_from);
            IERC1155(_btoken).setApprovalForAll(address(tVault), true);
            message_ = tVault.sendToken(
                _op(ethereumChainId, _to, _btoken, _toArray(_tokenId), _toArray(_amount))
            );
            vm.stopPrank();
        }

        function _op(
            uint64 _destChainId,
            address _to,
            address _token,
            uint256[] memory _tokenIds,
            uint256[] memory _amounts
        )
            internal
            pure
            returns (BaseNFTVault.BridgeTransferOp memory)
        {
            return BaseNFTVault.BridgeTransferOp({
                destChainId: _destChainId,
                destOwner: _to,
                to: _to,
                fee: 0,
                token: _token,
                gasLimit: 0,
                tokenIds: _tokenIds,
                amounts: _amounts
            });
        }

        /// @dev Upgrades the Taiko vault, as its owner, to a new `ERC1155Vault` implementation that
        /// names `_bridgedTokenImpl`.
        /// @return vaultImpl_ The new vault implementation.
        function _upgradeVault(address _bridgedTokenImpl) internal returns (address vaultImpl_) {
            vaultImpl_ = address(new ERC1155Vault(address(resolver), _bridgedTokenImpl));
            address vaultOwner = tVault.owner();
            vm.prank(vaultOwner);
            tVault.upgradeTo(vaultImpl_);
        }

        /// @dev Deploys a bridged token for `_token` the way the Taiko vault did before it became a
        /// beacon: as an ERC-1967 proxy over `_legacyImpl`, owned by the vault owner and registered in
        /// the vault. The vault runs the same implementation before and after. Returns on Taiko.
        /// @return btoken_ The legacy bridged token.
        function _deployLegacyBridgedToken(
            CanonicalERC1155Token _token,
            address _legacyImpl
        )
            internal
            returns (address btoken_)
        {
            vm.chainId(taikoChainId);
            BaseNFTVault.CanonicalNFT memory ctoken = _canonical(_token);
            address vaultOwner = tVault.owner();
            address vaultImpl = tVault.impl();
            address oldVaultImpl = address(
                new ERC1155Vault_DeployingERC1967Proxies(address(resolver), tVault.implementation())
            );

            vm.startPrank(vaultOwner);
            tVault.upgradeTo(oldVaultImpl);
            btoken_ = ERC1155Vault_DeployingERC1967Proxies(address(tVault))
                .deployLegacyBridgedToken(ctoken, _legacyImpl);
            tVault.upgradeTo(vaultImpl);
            vm.stopPrank();
        }
    }
