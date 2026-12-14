// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title LibSP1Constants
/// @custom:security-contact security@taiko.xyz
library LibSP1Constants {
    bytes32 internal constant V0_6_0_PROPOSAL_PROGRAM_VKEY_BN254 =
        0x00ad090221a8fa0f09e1be7a53feb67be010f01310d4b2314a69d10152ee1ce0;
    bytes32 internal constant V0_6_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES =
        0x568481106a3e83c23c37cf4a3feb67be008780984352c8c514d3a20252ee1ce0;
    bytes32 internal constant V0_6_0_AGGREGATION_PROGRAM_VKEY_BN254 =
        0x000b11691352e55fcf64f62620cefaa700161600093f2751032fe71ea912264d;
    bytes32 internal constant V0_6_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES =
        0x0588b48954b957f36c9ec4c40cefaa7000b0b00024fc9d44065fce3d2912264d;

    bytes32 internal constant V0_8_0_RC1_PROPOSAL_PROGRAM_VKEY_BN254 =
        0x0025425c22e827507428a3d9c7b0f89635be5462f34bb6780563e3d6086be7c7;
    bytes32 internal constant V0_8_0_RC1_PROPOSAL_PROGRAM_VKEY_HASH_BYTES =
        0x12a12e113a09d41d05147b387b0f89632df2a3174d2ed9e00ac7c7ac086be7c7;
    bytes32 internal constant V0_8_0_RC1_AGGREGATION_PROGRAM_VKEY_BN254 =
        0x0051ac1d9e8cfd4196e37f9cfefd08e9b0f7ce653bad4634cd1ee84b71ca3be6;
    bytes32 internal constant V0_8_0_RC1_AGGREGATION_PROGRAM_VKEY_HASH_BYTES =
        0x28d60ecf233f50655c6ff39f6fd08e9b07be73296eb518d31a3dd09671ca3be6;

    bytes32 internal constant V0_9_0_PROPOSAL_PROGRAM_VKEY_BN254 =
        0x0012b97234e59f2319d44202c7b093fed9c9a51b2068e38d26625c139d668c97;
    bytes32 internal constant V0_9_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES =
        0x095cb91a3967c8c63a8840587b093fed4e4d28d901a38e344cc4b8271d668c97;
    bytes32 internal constant V0_9_0_AGGREGATION_PROGRAM_VKEY_BN254 =
        0x0017912dfd72308e2e2cd4211b05ed73a97eb7f576816adec2606a37507de51e;
    bytes32 internal constant V0_9_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES =
        0x0bc896fe5c8c238b459a8423305ed73a4bf5bfab5a05ab7b04c0d46e507de51e;

    bytes32 internal constant V0_10_0_PROPOSAL_PROGRAM_VKEY_BN254 =
        0x00c97a2da9129fdef9b18fae12db4aea5fb02dd90fa5a8999bee3b945d6c9aca;
    bytes32 internal constant V0_10_0_PROPOSAL_PROGRAM_VKEY_HASH_BYTES =
        0x64bd16d444a7f7be3631f5c22db4aea57d816ec83e96a26637dc77285d6c9aca;
    bytes32 internal constant V0_10_0_AGGREGATION_PROGRAM_VKEY_BN254 =
        0x0071ddf506df20dbdca08715774787e8736d01b20f40165be5097af5ce45300f;
    bytes32 internal constant V0_10_0_AGGREGATION_PROGRAM_VKEY_HASH_BYTES =
        0x38eefa8337c836f71410e2ae74787e871b680d903d00596f4a12f5eb4e45300f;
}
