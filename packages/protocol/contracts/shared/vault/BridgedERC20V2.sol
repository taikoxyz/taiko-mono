// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./BridgedERC20.sol";
import "@openzeppelin/contracts-upgradeable/interfaces/IERC5267Upgradeable.sol";
import "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/IERC20PermitUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/CountersUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";

import "./BridgedERC20V2_Layout.sol"; // DO NOT DELETE

/// @title BridgedERC20V2
/// @notice An upgradeable ERC20 contract that represents tokens bridged from
/// another chain. This implementation adds ERC20Permit support to BridgedERC20.
///
/// Most of the code were copied from OZ's ERC20PermitUpgradeable.sol contract.
///
/// @custom:security-contact security@taiko.xyz
contract BridgedERC20V2 is BridgedERC20, IERC20PermitUpgradeable, EIP712Upgradeable {
    using CountersUpgradeable for CountersUpgradeable.Counter;

    // solhint-disable-next-line var-name-mixedcase
    bytes32 private constant _PERMIT_TYPEHASH = keccak256(
        "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
    );

    /// @notice Whether permits are restricted to owners with empty code on this deployment.
    bool public immutable restrictECDSA;

    mapping(address account => CountersUpgradeable.Counter counter) private _nonces;
    uint256[49] private __gap;

    error BTOKEN_ALREADY_INITIALIZED();
    error BTOKEN_DEADLINE_EXPIRED();
    error BTOKEN_INVALID_SIG();

    /// @dev Limits a function to a proxy that has never been initialized.
    modifier onlyUninitialized() {
        if (_getInitializedVersion() != 0) revert BTOKEN_ALREADY_INITIALIZED();
        _;
    }

    /// @param _erc20Vault The local vault proxy.
    /// @param _restrictECDSA Reject ECDSA permits for accounts with code on this chain.
    constructor(address _erc20Vault, bool _restrictECDSA) BridgedERC20(_erc20Vault) {
        restrictECDSA = _restrictECDSA;
    }

    /// @inheritdoc IBridgedERC20Initializable
    /// @dev This function is called when the bridge deploys a new bridged ERC20 token, so this
    /// function must also cover the logic in init2(), we use
    /// `reinitializer(2)` instead of `initializer`. A proxy upgraded from `BridgedERC20` is
    /// already at version 1, so it reverts here and moves to version 2 through `init2()`.
    function init(
        address _owner,
        address _srcToken,
        uint256 _srcChainId,
        uint8 _decimals,
        string calldata _symbol,
        string calldata _name
    )
        external
        virtual
        override
        onlyUninitialized
        reinitializer(2)
    {
        // Check if provided parameters are valid
        LibBridgedToken.validateInputs(_srcToken, _srcChainId);
        __Essential_init(_owner);
        __ERC20_init(_name, _symbol);
        // Set contract properties
        srcToken = _srcToken;
        srcChainId = _srcChainId;
        __srcDecimals = _decimals;

        // Cover logics from `init2()`
        __EIP712_init_unchained(_name, "1");
    }

    /// @notice This function shall be called by previously deployed contracts.
    /// @dev Call it in the upgrade transaction itself, through `upgradeToAndCall`.
    function init2() external reinitializer(2) {
        __EIP712_init_unchained(name(), "1");
    }

    /// @inheritdoc IERC20PermitUpgradeable
    // solhint-disable-next-line func-name-mixedcase
    function DOMAIN_SEPARATOR() external view override returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @inheritdoc IERC20PermitUpgradeable
    /// @dev When restricted, delegated accounts must approve directly. Their current validation
    /// rules may no longer authorize the original ECDSA key.
    function permit(
        address owner,
        address spender,
        uint256 value,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    )
        public
        virtual
        override
    {
        if (block.timestamp > deadline) revert BTOKEN_DEADLINE_EXPIRED();
        if (restrictECDSA && owner.code.length != 0) revert BTOKEN_INVALID_SIG();

        bytes memory encoded =
            abi.encode(_PERMIT_TYPEHASH, owner, spender, value, _useNonce(owner), deadline);

        /// forge-lint: disable-next-line(asm-keccak256)
        bytes32 hash = _hashTypedDataV4(keccak256(encoded));

        address signer = ECDSAUpgradeable.recover(hash, v, r, s);
        if (signer != owner) revert BTOKEN_INVALID_SIG();

        _approve(owner, spender, value);
    }

    /// @inheritdoc IERC20PermitUpgradeable
    function nonces(address owner) public view virtual override returns (uint256) {
        return _nonces[owner].current();
    }

    function supportsInterface(bytes4 _interfaceId) public pure virtual override returns (bool) {
        return _interfaceId == type(IERC20PermitUpgradeable).interfaceId
            || _interfaceId == type(IERC5267Upgradeable).interfaceId
            || super.supportsInterface(_interfaceId);
    }

    /// @dev "Consume a nonce": return the current value and increment.
    function _useNonce(address owner) internal virtual returns (uint256 current) {
        CountersUpgradeable.Counter storage nonce = _nonces[owner];
        current = nonce.current();
        nonce.increment();
    }
}
