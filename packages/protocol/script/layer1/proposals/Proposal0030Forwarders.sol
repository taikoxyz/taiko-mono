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
        0x90aDEc392B40019b910dC8F736520d5e1117be61;

    address internal constant BRIDGED_ERC721_FORWARDER_L1 =
        0x38d0A0C2837117200F610c14C97f32D4183373C6;

    /// @dev No batch uses this forwarder because Ethereum has no legacy ERC1155 proxies.
    address internal constant BRIDGED_ERC1155_FORWARDER_L1 =
        0x6063F573a7Bef1fA456f57314fe9552CFB24D902;

    address internal constant BRIDGED_ERC20_FORWARDER_L2 =
        0x46DaC73DED459B5C0832d3339E990AD5367c3e38;

    address internal constant BRIDGED_ERC721_FORWARDER_L2 =
        0x47b5202E738C170d2D20A1a832eb06CE98759Bca;

    address internal constant BRIDGED_ERC1155_FORWARDER_L2 =
        0x4Dd79b94A8ed71D1a729B4643791b5C056530Aa0;
}
