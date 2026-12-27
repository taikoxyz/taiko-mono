// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Proposal0030Forwarders
/// @notice CREATE2 addresses and salt for the six Proposal0030 forwarders.
/// @dev Use Forge 1.4.2. Even a comment in `BridgedTokenForwarder.sol` can change the compiler
/// metadata and all six addresses. If the build changes the addresses, update them here and
/// regenerate all three action files before submission. The deploy scripts reject mismatches.
/// @custom:security-contact security@taiko.xyz
library Proposal0030Forwarders {
    bytes32 internal constant SALT = bytes32(0);

    address internal constant BRIDGED_ERC20_FORWARDER_L1 =
        0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c;

    address internal constant BRIDGED_ERC721_FORWARDER_L1 =
        0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff;

    /// @dev No batch uses this forwarder because Ethereum has no legacy ERC1155 proxies.
    address internal constant BRIDGED_ERC1155_FORWARDER_L1 =
        0x11Bfe3dAad918A2e93a62D892f21a76345dea77E;

    address internal constant BRIDGED_ERC20_FORWARDER_L2 =
        0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197;

    address internal constant BRIDGED_ERC721_FORWARDER_L2 =
        0xb9a8F8ef5dB30289bF83138A382dfeAa34eD4f0E;

    address internal constant BRIDGED_ERC1155_FORWARDER_L2 =
        0xc380e1422027D872D1C19DB65430307e04A5669B;
}
