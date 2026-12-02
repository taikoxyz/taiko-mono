// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title LibHistoricalBridgedTokens
/// @notice Bridged token implementations registered by Proposals 0024 (ERC20) and 0025 (NFTs).
/// @custom:security-contact security@taiko.xyz
library LibHistoricalBridgedTokens {
    address internal constant ERC20_L1 = 0x9ccB9eBa4335096c5B64f050C3c734632D497c3b;
    address internal constant ERC721_L1 = 0xD9c9dB7519011437C54BCD32495c0347A410bc4D;
    address internal constant ERC1155_L1 = 0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e;

    address internal constant ERC20_L2 = 0xD6601cdea5857338EbdEE4CF38298aff43f01431;
    address internal constant ERC721_L2 = 0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0;
    address internal constant ERC1155_L2 = 0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F;
}
