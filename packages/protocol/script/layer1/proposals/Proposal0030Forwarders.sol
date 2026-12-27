// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Proposal0030Forwarders
/// @notice CREATE2 addresses and salt for the six Proposal0030 forwarders.
/// @dev Use Forge 1.4.2. Even a comment in `BridgedTokenForwarder.sol` can change the compiler
/// metadata and all six addresses. If the build changes the addresses, update them here and
/// regenerate all three action files before submission. The deploy scripts reject mismatches.
/// The codediff links compare each forwarder with every implementation that it replaces.
/// @custom:security-contact security@taiko.xyz
library Proposal0030Forwarders {
    bytes32 internal constant SALT = bytes32(0);

    /// @dev https://codediff.taiko.xyz/?addr=0x79BC0Aada00fcF6E7AB514Bfeb093b5Fae3653e3&newimpl=0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c&chainid=1
    /// https://codediff.taiko.xyz/?addr=0x65666141a541423606365123Ed280AB16a09A2e1&newimpl=0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c&chainid=1
    /// https://codediff.taiko.xyz/?addr=0x9ccB9eBa4335096c5B64f050C3c734632D497c3b&newimpl=0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c&chainid=1
    address internal constant BRIDGED_ERC20_FORWARDER_L1 =
        0xC298AbBD8B866d5E1Bf438eF4881443F0F58eC3c;

    /// @dev https://codediff.taiko.xyz/?addr=0xC3310905E2BC9Cfb198695B75EF3e5B69C6A1Bf7&newimpl=0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff&chainid=1
    /// https://codediff.taiko.xyz/?addr=0xD9c9dB7519011437C54BCD32495c0347A410bc4D&newimpl=0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff&chainid=1
    address internal constant BRIDGED_ERC721_FORWARDER_L1 =
        0x2AaB17BdB8a13aC014dA73170dbc309DB1546aff;

    /// @dev No batch uses this forwarder because Ethereum has no legacy ERC1155 proxies.
    /// The link compares it with the token implementation used before Proposal0029.
    /// https://codediff.taiko.xyz/?addr=0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e&newimpl=0x11Bfe3dAad918A2e93a62D892f21a76345dea77E&chainid=1
    address internal constant BRIDGED_ERC1155_FORWARDER_L1 =
        0x11Bfe3dAad918A2e93a62D892f21a76345dea77E;

    /// @dev https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010096&newimpl=0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197&chainid=167000
    /// https://codediff.taiko.xyz/?addr=0x98161D67f762A9E589E502348579FA38B1Ac47A8&newimpl=0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197&chainid=167000
    /// https://codediff.taiko.xyz/?addr=0xD6601cdea5857338EbdEE4CF38298aff43f01431&newimpl=0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197&chainid=167000
    address internal constant BRIDGED_ERC20_FORWARDER_L2 =
        0xf656EEBbb5bef280d7cEe7073e9ea1c94c2ce197;

    /// @dev https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010097&newimpl=0xb9a8F8ef5dB30289bF83138A382dfeAa34eD4f0E&chainid=167000
    address internal constant BRIDGED_ERC721_FORWARDER_L2 =
        0xb9a8F8ef5dB30289bF83138A382dfeAa34eD4f0E;

    /// @dev https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010098&newimpl=0xc380e1422027D872D1C19DB65430307e04A5669B&chainid=167000
    /// https://codediff.taiko.xyz/?addr=0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F&newimpl=0xc380e1422027D872D1C19DB65430307e04A5669B&chainid=167000
    address internal constant BRIDGED_ERC1155_FORWARDER_L2 =
        0xc380e1422027D872D1C19DB65430307e04A5669B;
}
