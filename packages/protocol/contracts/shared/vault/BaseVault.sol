// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../bridge/IBridge.sol";
import "../common/EssentialResolverContract.sol";
import { LibBytes as LibBytesInternal } from "../libs/LibBytes.sol";
import "../libs/LibNames.sol";
import "@openzeppelin/contracts-upgradeable/utils/introspection/IERC165Upgradeable.sol";
import { IERC1822Proxiable } from "@openzeppelin/contracts/interfaces/draft-IERC1822.sol";
import { BeaconProxy } from "@openzeppelin/contracts/proxy/beacon/BeaconProxy.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";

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
/// @dev A vault is the ERC-1967 beacon of the bridged tokens it deploys: they are `BeaconProxy`
/// instances that read their implementation from the vault's `implementation()` on every call.
/// @custom:security-contact security@taiko.xyz
abstract contract BaseVault is
    EssentialResolverContract,
    IRecallableSender,
    IMessageInvocable,
    IERC165Upgradeable,
    IBeacon
{
    using LibBytesInternal for bytes;

    /// @notice The implementation of the bridged tokens deployed by this vault. This is not the
    /// vault's own implementation, which `impl()` returns.
    /// @dev Being an immutable, it only changes by upgrading the vault, which switches every
    /// bridged token deployed as a beacon proxy to the new implementation at once. As no per-token
    /// initializer can run as part of that switch, a new implementation must work on the existing
    /// token storage as is. Each token keeps its own owner, and bridged tokens deployed earlier as
    /// ERC-1967 proxies with their own implementation are not affected.
    address public immutable override implementation;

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
        // A proxy delegating to an address that does not run the token logic, such as an address
        // without code or another proxy, could succeed without doing anything. Only a UUPS logic
        // contract answers `proxiableUUID()` when called directly.
        if (
            _bridgedTokenImpl.code.length == 0
                || IERC1822Proxiable(_bridgedTokenImpl).proxiableUUID() != _IMPLEMENTATION_SLOT
        ) revert VAULT_INVALID_BTOKEN_IMPL();
        implementation = _bridgedTokenImpl;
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

    /// @dev Deploys and initializes a bridged token as a beacon proxy that follows this vault.
    /// @param _data The call that initializes the bridged token.
    /// @return The address of the deployed bridged token.
    function _deployBridgedTokenProxy(bytes memory _data) internal returns (address) {
        return address(new BeaconProxy(address(this), _data));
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
