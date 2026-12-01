// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proxy } from "@openzeppelin/contracts/proxy/Proxy.sol";
import { Address } from "@openzeppelin/contracts/utils/Address.sol";

/// @title IBridgedTokenImplProvider
/// @notice Implemented by the vaults to tell their bridged tokens which implementation to run.
/// @custom:security-contact security@taiko.xyz
interface IBridgedTokenImplProvider {
    /// @notice Returns the implementation shared by every bridged token this vault deploys.
    /// @return The address of the bridged token implementation.
    function bridgedTokenImpl() external view returns (address);
}

/// @title BridgedTokenProxy
/// @notice Proxy for a bridged token whose implementation is read from its vault on every call,
/// so that upgrading the vault upgrades all of its bridged tokens at once.
/// @dev Only the implementation is shared: storage, including the owner, stays per token.
/// The ERC-1967 implementation slot is never written, hence on a token behind this proxy
/// `impl()` returns zero and the UUPS `upgradeTo`/`upgradeToAndCall` functions revert. As all
/// tokens switch implementation together, a new implementation must work on the existing storage
/// as is: no per-token initializer can run as part of the switch.
/// @custom:security-contact security@taiko.xyz
contract BridgedTokenProxy is Proxy {
    address private immutable __vault;

    /// @param _vault The vault that provides the implementation.
    /// @param _data The call that initializes the token. It is always executed, so that a token
    /// can never be left uninitialized.
    constructor(address _vault, bytes memory _data) {
        __vault = _vault;
        Address.functionDelegateCall(IBridgedTokenImplProvider(_vault).bridgedTokenImpl(), _data);
    }

    /// @dev Returns the implementation currently provided by the vault.
    /// @return The address of the bridged token implementation.
    function _implementation() internal view override returns (address) {
        return IBridgedTokenImplProvider(__vault).bridgedTokenImpl();
    }
}
