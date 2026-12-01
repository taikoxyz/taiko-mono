// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../bridge/IBridge.sol";
import "../common/EssentialResolverContract.sol";
import { LibBytes as LibBytesInternal } from "../libs/LibBytes.sol";
import "../libs/LibNames.sol";
import { BridgedTokenProxy, IBridgedTokenImplProvider } from "./BridgedTokenProxy.sol";
import "@openzeppelin/contracts-upgradeable/utils/introspection/IERC165Upgradeable.sol";

/// @title INameSymbol
/// @notice Interface for contracts that provide name() and symbol()
/// functions. These functions may not be part of the official interface but are
/// used by some contracts.
/// @custom:security-contact security@taiko.xyz
interface INameSymbol {
    function name() external view returns (string memory);
    function symbol() external view returns (string memory);
}

/// @title BaseVault
/// @notice This abstract contract provides a base implementation for vaults.
/// @custom:security-contact security@taiko.xyz
abstract contract BaseVault is
    EssentialResolverContract,
    IRecallableSender,
    IMessageInvocable,
    IERC165Upgradeable,
    IBridgedTokenImplProvider
{
    using LibBytesInternal for bytes;

    /// @inheritdoc IBridgedTokenImplProvider
    /// @dev Being an immutable, it only changes by upgrading the vault, which switches every
    /// bridged token behind a `BridgedTokenProxy` to the new implementation at once. Bridged tokens
    /// deployed earlier as ERC-1967 proxies are not affected.
    address public immutable override bridgedTokenImpl;

    uint256[50] private __gap;

    error VAULT_INSUFFICIENT_FEE();
    error VAULT_INVALID_BTOKEN_IMPL();
    error VAULT_INVALID_TO_ADDR();
    error VAULT_PERMISSION_DENIED();

    /// @param _resolver The address resolver.
    /// @param _bridgedTokenImpl The implementation of the bridged tokens deployed by this vault.
    constructor(
        address _resolver,
        address _bridgedTokenImpl
    )
        EssentialResolverContract(_resolver)
    {
        // A proxy delegating to an address without code would succeed without doing anything.
        if (_bridgedTokenImpl.code.length == 0) revert VAULT_INVALID_BTOKEN_IMPL();
        bridgedTokenImpl = _bridgedTokenImpl;
    }

    /// @notice Checks if the contract supports the given interface.
    /// @param _interfaceId The interface identifier.
    /// @return true if the contract supports the interface, false otherwise.
    function supportsInterface(bytes4 _interfaceId) public view virtual override returns (bool) {
        return _interfaceId == type(IRecallableSender).interfaceId
            || _interfaceId == type(IMessageInvocable).interfaceId
            || _interfaceId == type(IERC165Upgradeable).interfaceId;
    }

    /// @notice Returns the name of the vault.
    /// @return The name of the vault.
    function name() public pure virtual returns (bytes32);

    function checkProcessMessageContext()
        internal
        view
        onlyFromNamed(LibNames.B_BRIDGE)
        returns (IBridge.Context memory ctx_)
    {
        ctx_ = IBridge(msg.sender).context();
        address selfOnSourceChain = resolve(ctx_.srcChainId, name(), false);
        if (ctx_.from != selfOnSourceChain) revert VAULT_PERMISSION_DENIED();
    }

    function checkToAddressOnDestChain(address _to) internal view {
        if (_to == address(0) || _to == address(this)) revert VAULT_INVALID_TO_ADDR();
    }

    function checkToAddressOnSrcChain(address _to, uint64 _destChainId) internal view {
        if (_to == address(0) || _to == resolve(_destChainId, name(), true)) {
            revert VAULT_INVALID_TO_ADDR();
        }
    }

    /// @dev Deploys and initializes a bridged token that runs `bridgedTokenImpl`.
    /// @param _data The call that initializes the bridged token.
    /// @return The address of the deployed bridged token.
    function _deployBridgedTokenProxy(bytes memory _data) internal returns (address) {
        return address(new BridgedTokenProxy(address(this), _data));
    }

    function safeSymbol(address _token) internal view returns (string memory symbol_) {
        (bool success, bytes memory data) =
            address(_token).staticcall(abi.encodeCall(INameSymbol.symbol, ()));
        return success ? data.toString() : "";
    }

    function safeName(address _token) internal view returns (string memory) {
        (bool success, bytes memory data) =
            address(_token).staticcall(abi.encodeCall(INameSymbol.name, ()));
        return success ? data.toString() : "";
    }
}
