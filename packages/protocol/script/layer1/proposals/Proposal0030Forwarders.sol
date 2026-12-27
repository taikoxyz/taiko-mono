// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Proposal0030Forwarders
/// @notice The six `BridgedTokenForwarder`s Proposal0030 points the legacy bridged tokens at, one
/// per vault, and the salt they are deployed with.
/// @dev They are deployed with CREATE2 through the deterministic deployment proxy
/// `0x4e59b44847b379578588920cA78FbF26c0B4956C`, by `DeployProposal0030ForwardersL1` (Ethereum) and
/// `DeployProposal0030ForwardersL2` (Taiko). An address therefore depends only on the salt, the
/// vault and the forwarder's creation code, not on who deploys it or when, so the addresses are
/// known, and the proposals generated, before the forwarders exist. Only this repository's
/// forwarder for that vault can ever be deployed at one of them.
///
/// The creation code ends in the compiler's hash of the source text and settings, so editing
/// `BridgedTokenForwarder.sol`, even a comment, or building with another compiler setup changes
/// every address. `test_recordedForwarders_areTheCreate2AddressesOfThisBuild` fails when that
/// happens, and the deploy scripts refuse to deploy. Until the forwarders are deployed, record the
/// new addresses here and generate the action files again.
/// @custom:security-contact security@taiko.xyz
library Proposal0030Forwarders {
    /// @dev The CREATE2 salt of all six forwarders.
    bytes32 internal constant SALT = bytes32(0);

    /// @dev On Ethereum; `beacon()` = `LibL1Addrs.ERC20_VAULT`.
    address internal constant BRIDGED_ERC20_FORWARDER_L1 =
        0x90aDEc392B40019b910dC8F736520d5e1117be61;

    /// @dev On Ethereum; `beacon()` = `LibL1Addrs.ERC721_VAULT`.
    address internal constant BRIDGED_ERC721_FORWARDER_L1 =
        0x38d0A0C2837117200F610c14C97f32D4183373C6;

    /// @dev On Ethereum; `beacon()` = `LibL1Addrs.ERC1155_VAULT`. Ethereum has no bridged ERC1155
    /// proxy today, so no part upgrades to it. It is declared so that the six forwarders are
    /// deployed and reviewed together.
    address internal constant BRIDGED_ERC1155_FORWARDER_L1 =
        0x6063F573a7Bef1fA456f57314fe9552CFB24D902;

    /// @dev On Taiko; `beacon()` = `LibL2Addrs.ERC20_VAULT`.
    address internal constant BRIDGED_ERC20_FORWARDER_L2 =
        0x46DaC73DED459B5C0832d3339E990AD5367c3e38;

    /// @dev On Taiko; `beacon()` = `LibL2Addrs.ERC721_VAULT`.
    address internal constant BRIDGED_ERC721_FORWARDER_L2 =
        0x47b5202E738C170d2D20A1a832eb06CE98759Bca;

    /// @dev On Taiko; `beacon()` = `LibL2Addrs.ERC1155_VAULT`.
    address internal constant BRIDGED_ERC1155_FORWARDER_L2 =
        0x4Dd79b94A8ed71D1a729B4643791b5C056530Aa0;
}
