# Taiko Mainnet Contract Logs - L2

## Notes

1. Code used on mainnet must correspond to a commit on the main branch of the official repo: https://github.com/taikoxyz/taiko-mono.

## Shared

#### shared_address_manager (sam)

- proxy: `0x1670000000000000000000000000000000000006`
- impl: `0x0167000000000000000000000000000000000006`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- names:
  - taiko_token: `0xA9d23408b9bA935c230493c40C73824Df71A0975`
  - signal_service: `0x1670000000000000000000000000000000000005`
  - signal_service@1: `0x9e0a24964e5397B566c1ed39258e21aB5E35C77C`
  - bridge: `0x1670000000000000000000000000000000000001`
  - bridge@1: `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC`
  - erc20_vault: `0x1670000000000000000000000000000000000002`
  - erc20_vault@1: `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab`
  - erc721_vault: `0x1670000000000000000000000000000000000003`
  - erc721_vault@1: `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa`
  - erc1155_vault: `0x1670000000000000000000000000000000000004`
  - erc1155_vault@1: `0xaf145913EA4a56BE22E120ED9C24589659881702`
  - bridged_erc20: `0x98161D67f762A9E589E502348579FA38B1Ac47A8`
  - bridged_erc721: `0x0167000000000000000000000000000000010097`
  - bridged_erc1155: `0x0167000000000000000000000000000000010098`
  - quota_manager: `0x0000000000000000000000000000000000000000`
  - bridge_watchdog: `0x0000000000000000000000000000000000000000`
- logs:
  - deployed on May 1, 2024 @commit`56dddf2b6`
  - redeployed on May 22, 2024 @commit`b955e0e`
  - set signal_service@1 to `0x9e0a24964e5397B566c1ed39258e21aB5E35C77C` @tx`0xc50b269f961973eafc2e39d4c668efa3f7457632940a2dc74fb627d6feba0680`
  - set bridge@1 to `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC` @tx`0xca295b7251c1e812e4d07145f061f18ccee62c6c4ee175483ec9f134c537a6e8`
  - set erc20_vault@1 to `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab` @tx`0x82e4550eadd0d255ab930ef2257d9b8eedf1cec0198eea628661d2a3e1d0c503`
  - set erc721_vault@1 to `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa` @tx`0x3b836123cd6073aff8d441ebf38b9133ba553c4625eb529811b855be67937d69`
  - set erc1155_vault@1 to `0xaf145913EA4a56BE22E120ED9C24589659881702` @tx`0x4a16a8a7d02f696b753208bbf8e7e3501d6b70b9a764fa2b4e115add46c13cb3`
  - changed owner to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0xf68861171c602e3e75ca69e950957fcb908c7949c6df9a9ea3026c238ebb1e9c`
  - register `taiko_token` to `0xA9d23408b9bA935c230493c40C73824Df71A0975` @tx`0xc77434f4e37959cdc0eac125303b78dd192d8727173373cc7a6158ca7d829dad`
  - register `bridged_erc20` to `0x98161D67f762A9E589E502348579FA38B1Ac47A8` @tx`0xf377885a94467d520bd765a186d3c3524099fe28e936d05656d0da2509628e65`
  - changed owner to delegate controller (`0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`) on Sep 6, 2025 @tx`0xea928b22a0eb60791e98c7af72d0d0533a7db93794f48a2fdfa574eb5ce4ab4c`

#### shared_resolver

- proxy: `0x2ea05A9CD06984Cf533a1829d8b0BE6289a43984`
- impl: `0x8Af4669E3068Bae96b92cD73603f5D86beD07a9a`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- names:
  - bridge: `0x1670000000000000000000000000000000000001`
  - bridge@1: `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC`
  - erc20_vault: `0x1670000000000000000000000000000000000002`
  - erc20_vault@1: `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab`
  - erc721_vault: `0x1670000000000000000000000000000000000003`
  - erc721_vault@1: `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa`
  - erc1155_vault: `0x1670000000000000000000000000000000000004`
  - erc1155_vault@1: `0xaf145913EA4a56BE22E120ED9C24589659881702`
- logs:
  - deployed on Sep 1, 2026 @commit`cd847999b` @tx`0x80c14fa5cece0c4e97331057fa7d72f915e58633315c555df68bd82d29d06174`
  - register `bridge@1` to `0xd60247c6848B7Ca29eDdF63AA924E53dB6Ddd8EC` on Oct 8, 2026 @tx`0xc61c925bbc9b815715c6bc009cfcb50c16e93904dc07e799c913953a2b6be095` (Proposal0024)
  - register `bridge` to `0x1670000000000000000000000000000000000001` on Oct 8, 2026 @tx`0xc61c925bbc9b815715c6bc009cfcb50c16e93904dc07e799c913953a2b6be095` (Proposal0024)
  - register `erc20_vault@1` to `0x996282cA11E5DEb6B5D122CC3B9A1FcAAD4415Ab` on Oct 8, 2026 @tx`0xc61c925bbc9b815715c6bc009cfcb50c16e93904dc07e799c913953a2b6be095` (Proposal0024)
  - register `erc20_vault` to `0x1670000000000000000000000000000000000002` on Oct 8, 2026 @tx`0xc61c925bbc9b815715c6bc009cfcb50c16e93904dc07e799c913953a2b6be095` (Proposal0024)
  - register `bridged_erc20` to `0xD6601cdea5857338EbdEE4CF38298aff43f01431` on Oct 8, 2026 @tx`0xc61c925bbc9b815715c6bc009cfcb50c16e93904dc07e799c913953a2b6be095` (Proposal0024)
  - register `erc721_vault@1` to `0x0b470dd3A0e1C41228856Fb319649E7c08f419Aa` on Oct 12, 2026 @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - register `erc1155_vault@1` to `0xaf145913EA4a56BE22E120ED9C24589659881702` on Oct 12, 2026 @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - register `erc721_vault` to `0x1670000000000000000000000000000000000003` on Oct 12, 2026 @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - register `erc1155_vault` to `0x1670000000000000000000000000000000000004` on Oct 12, 2026 @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - register `bridged_erc721` to `0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0` on Oct 12, 2026 @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - register `bridged_erc1155` to `0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F` on Oct 12, 2026 @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - remove `bridged_erc20` on Dec 21, 2026 @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)
  - remove `bridged_erc721` on Dec 21, 2026 @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)
  - remove `bridged_erc1155` on Dec 21, 2026 @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)

#### bridge

- proxy: `0x1670000000000000000000000000000000000001`
- impl: `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- logs:
  - deployed on May 1, 2024 @commit`56dddf2b6`
  - redeployed on May 22, 2024 @commit`b955e0e`
  - upgrade to `0xf961854D68368cFFc86d90AEe8a19E9781dACA3e` @tx`0x094dd9452d79cbd74711f2b8065566e4431a05d0727c56d2b38195e40fd62805`
  - upgraded from `0xf961854D68368cFFc86d90AEe8a19E9781dACA3e` to `0x98C5De7670aA7d47C6c0551fAD27Bfe464A6751a` in @tx`0x0b5d6acc9c5b8ef193920246081ec5ce7268111acfc1dce1f058bea06f3953c7`
  - changed owner to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0xf68861171c602e3e75ca69e950957fcb908c7949c6df9a9ea3026c238ebb1e9c`
  - upgrade impl to `0x0893c8821Fa358D5f3630695Ce062204814359A1` @commit`1bd3285` @tx`0x4605c4ce594e996bdbdb532a9aefe4fab1ea36f7e2ef63eef56a7e8033810df3`
  - upgrade impl to `0x8fb67c2c16dc8578b6d69bc668236924f4c1b0f7` @commit`3ae25fd` @tx`0xd95435c742c01B0E982913BcA252173Ae96DF61d`
  - upgrade impl to `0x4Ca6bE8C1Ec05beFB216bAEEF9EE36997e35E98E` @commit`a3e1cf7` @tx`0xdf0348394d5e58f801de917575aafdc1cb55533b14a6e46fd460d1437238dc02`
  - upgrade impl to `0x95ae2918dcbc6aFF8B4c1F1BCC1bf819b6e08B83` @commit`9345f14` @tx`0xdbe9caf2b1282d0fecf9a752f2c1aeade8820bb66bb5ad210f0081996504173b`
  - changed owner to delegate controller @tx`0x75ae517cf2b1e901b26180622ca9f44c7502ad007391c33f08630042df34a86e`
  - upgraded to `0xa200c2268d77737a8Fd2CA1698dA6eeab2a85CEb` on Oct 8, 2026 @commit`cd847999b` @tx`0xc61c925bbc9b815715c6bc009cfcb50c16e93904dc07e799c913953a2b6be095` (Proposal0024)
  - upgraded to `0xF372Db3F06AcaB3347697866d2047a54D1BA8eB3` on Oct 12, 2026 @commit`3ef2366f6` @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - upgraded to `0xdb627bfD79e81fE42138Eb875287F94FAd5BBc64` on Dec 21, 2026 @commit`bd48a19f2` @tx`0x536e63878f5a4884a9260f008198252822932b88d8075eb9d2e1713b577544a8` (Proposal0027)

#### erc20_vault

- proxy: `0x1670000000000000000000000000000000000002`
- impl: `0x94563F84f8B5Bb5d54695a4b875e64856b5e592A`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- logs:
  - deployed on May 1, 2024 @commit`56dddf2b6`
  - redeployed on May 22, 2024 @commit`b955e0e`
  - upgrade to `0x33fBcde27fBA21e90582Df31DFB427D4dbdBefC1` @tx`0x8a12626b2f2c9464b5f2525edc2010f371397ff12fe00cf49287a9b2a6b7ab99`
  - linked bridged TKO to `0xA9d23408b9bA935c230493c40C73824Df71A0975` @tx`0xe25d05320b95fbc3bffe0b7cbfe351dd5fa6413db307d5c28f7b70983567a43b`
  - linked bridged USDC to `0x07d83526730c7438048D55A4fc0b850e2aaB6f0b` @tx`0xf1752ac712779e9ae53d408abdc5eec70e63582433143d6d91a489a1e8fc4778`
  - changed owner to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0xf68861171c602e3e75ca69e950957fcb908c7949c6df9a9ea3026c238ebb1e9c`
  - upgrade impl to `0xb96AbB41b01E3ad519D00E80355a1c3801910F62` @commit`9345f14` @tx`0xdbe9caf2b1282d0fecf9a752f2c1aeade8820bb66bb5ad210f0081996504173b`
  - change owner to delegate controller @tx`0x777b65f0e1bbbc5555007b63a93a4881598c90ac73684f6ad850b737d46c2434`
  - upgraded to `0xa01d464ca3982DAa97B19fa7F8a232eB11A9DDb3` on Oct 8, 2026 @commit`fda424de5` @tx`0xc61c925bbc9b815715c6bc009cfcb50c16e93904dc07e799c913953a2b6be095` (Proposal0024)
  - upgraded to `0x25D8465fD0C8D89bfdE910E47c41f4E465672B5c` on Oct 12, 2026 @commit`3ef2366f6` @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - upgraded to `0x94563F84f8B5Bb5d54695a4b875e64856b5e592A` on Dec 21, 2026 @commit`d4396bbf8` @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)

#### erc721_vault

- proxy: `0x1670000000000000000000000000000000000003`
- impl: `0x10050d29cD19a7B18D0A34106965FAf318694ABF`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- logs:
  - deployed on May 1, 2024 @commit`56dddf2b6`
  - redeployed on May 22, 2024 @commit`b955e0e`
  - upgrade to `0xD68BFe63E0f2983D89cbB225BEd068a8f19f5e08` @`0x8705703a93cb4cfc1ae69d1277f4464f807c7615237f2b04ff010c6e45708d34`
  - changed owner to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0xf68861171c602e3e75ca69e950957fcb908c7949c6df9a9ea3026c238ebb1e9c`
  - upgrade impl to `0xd532f20a4751156C566Da7745db95E7f80145B36` @commit`9345f14` @tx`0xdbe9caf2b1282d0fecf9a752f2c1aeade8820bb66bb5ad210f0081996504173b`
  - change owner to delegate controller @tx`0x777b65f0e1bbbc5555007b63a93a4881598c90ac73684f6ad850b737d46c2434`
  - upgraded to `0x4cAb75DBE321084fD15c7AA9f7398e073A7EaBd0` on Oct 12, 2026 @commit`3ef2366f6` @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - upgraded to `0x10050d29cD19a7B18D0A34106965FAf318694ABF` on Dec 21, 2026 @commit`d4396bbf8` @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)

#### erc1155_vault

- proxy: `0x1670000000000000000000000000000000000004`
- impl: `0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- logs:
  - deployed on May 1, 2024 @commit`56dddf2b6`
  - redeployed on May 22, 2024 @commit`b955e0e`
  - upgrade to `0x3918a2910C393A1A2EF7AAc807970EFE47A54b7e` @tx`0x264a2a553672a5480141638c3ca00a7bdf2c54e48c53f41867ca4f64703e16d7`
  - changed owner to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0xf68861171c602e3e75ca69e950957fcb908c7949c6df9a9ea3026c238ebb1e9c`
  - upgrade impl to `0xBBBC4ad39488b990E095042fa6c59A90d3817846` @commit`9345f14` @tx`0xdbe9caf2b1282d0fecf9a752f2c1aeade8820bb66bb5ad210f0081996504173b`
  - change owner to delegate controller @tx`0x777b65f0e1bbbc5555007b63a93a4881598c90ac73684f6ad850b737d46c2434`
  - upgraded to `0xe148CceFFcd5494301c20e047634995C60611e57` on Oct 12, 2026 @commit`3ef2366f6` @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - upgraded to `0x035D3Ae28fE53e064775F1BBb46be716b8D09C8D` on Dec 21, 2026 @commit`d4396bbf8` @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)

#### bridged_erc20

- impl: `0x9A871574295b07d00afDbC3c4cFe26D230fa7810`
- logs:
  - `BridgedERC20V2` `0xD6601cdea5857338EbdEE4CF38298aff43f01431` registered as `bridged_erc20` on shared_resolver on Oct 8, 2026 @commit`fda424de5` @tx`0xc61c925bbc9b815715c6bc009cfcb50c16e93904dc07e799c913953a2b6be095` (Proposal0024)
  - `BridgedERC20V2` `0x9A871574295b07d00afDbC3c4cFe26D230fa7810` became the token logic of erc20_vault and `bridged_erc20` was removed from shared_resolver on Dec 21, 2026 @commit`d4396bbf8` @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)

#### bridged_erc721

- impl: `0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB`
- logs:
  - `BridgedERC721` `0x71c2f41AEDe913AAEf2c62596E03702E348D6Cd0` registered as `bridged_erc721` on shared_resolver on Oct 12, 2026 @commit`3ef2366f6` @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - `BridgedERC721` `0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB` became the token logic of erc721_vault and `bridged_erc721` was removed from shared_resolver on Dec 21, 2026 @commit`d4396bbf8` @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)

#### bridged_erc1155

- impl: `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9`
- logs:
  - `BridgedERC1155` `0x7dF8bfBf0f09e94200b6a158b421e2CCaCc4830F` registered as `bridged_erc1155` on shared_resolver on Oct 12, 2026 @commit`3ef2366f6` @tx`0xe8c9d02693ed235dce16a36685a7d07f2929b6927054e07be41293cec00d194d` (Proposal0025)
  - `BridgedERC1155` `0xA51B040b4E6eBB1c484131eF42589b26deCe74B9` became the token logic of erc1155_vault and `bridged_erc1155` was removed from shared_resolver on Dec 21, 2026 @commit`d4396bbf8` @tx`0xf9ef02a1defd0015d5b7c88d433738b06aca23aec8e54da6c82a31102acfd9d8` (Proposal0029)

#### signal_service

- proxy: `0x1670000000000000000000000000000000000005`
- impl: `0x18B27428cce679DFf84D09D6b07DF1E9EBb6fE28`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- logs:
  - deployed on May 1, 2024 @commit`56dddf2b6`
  - redeployed on May 22, 2024 @commit`b955e0e`
  - changed owner to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0xf68861171c602e3e75ca69e950957fcb908c7949c6df9a9ea3026c238ebb1e9c`
  - upgrade impl to `0xaea51c413Bd15bBee72737C8094BE942B5208762` @commit`879fda0` @tx`0x0ae99d24b294622e3d3868c8dca911a5936231ce1f97254ec0c6a6f65f7aa81c`
  - change owner to delegate controller @tx`0x75ae517cf2b1e901b26180622ca9f44c7502ad007391c33f08630042df34a86e`
  - upgrade impl to `0x18B27428cce679DFf84D09D6b07DF1E9EBb6fE28` on Apr 30, 2026 @tx`0xb09a7ea021566fa65e0891d3f45b369f61b639c6ef9b16b0d2a3bd52289bf3de` (Proposal0011)

## Rollup Specific

#### Anchor

- proxy: `0x1670000000000000000000000000000000010001`
- impl: `0x7e83Af941FDcf90EB44ED7dc8754a201B156E0BA`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- logs:
  - deployed on May 1, 2024 @commit`56dddf2b6`
  - redeployed on May 22, 2024 @commit`b955e0e`
  - changed owner to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0xf68861171c602e3e75ca69e950957fcb908c7949c6df9a9ea3026c238ebb1e9c`
  - upgrade impl to `0x75E76c367D6be621bD90e4b1e32fBB3fF59150b6` @commit`9345f14` @tx`0xdbe9caf2b1282d0fecf9a752f2c1aeade8820bb66bb5ad210f0081996504173b`
  - upgrade impl to `0x3cfe9b8E0e12289D78c91295c8353aB1731F06E1` @commit`879fda0` @tx`0x0ae99d24b294622e3d3868c8dca911a5936231ce1f97254ec0c6a6f65f7aa81c`
  - upgrade impl to `0x1e3fa8ad01327d891ab89b13091f93e4eaf7e8a5` @commit`c2a941e` @tx`0x2f0b5bd30b1cfc929bb03518ce19a588d431bba847ae7c84daedcc2ddf521bf2`
  - upgrade impl to `0xE6d1efcC6AC8969474308C99a3805c332D33a1E0` @commit`d6d33eb` @tx`0xf9f899beb269bd2cb1b74001493ec9ac41d83191b79b71878422c3f5a8fdb15b`
  - upgrade impl to `0x7e83Af941FDcf90EB44ED7dc8754a201B156E0BA` on Apr 30, 2026 @tx`0x6bc7fae08d5d6fc05f83322bde9b61e6e7458db3d2243fdde6888878f1537649` (Proposal0011)
  - changed owner to delegate controller (`0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`) on Sep 6, 2025 @tx`0x718e17744f06b4aed8c594a764a337c63b68e2af2894da096b36b9c46dc912a5`

#### bridged_taiko_token

- proxy: `0xA9d23408b9bA935c230493c40C73824Df71A0975`
- impl: `0x71583f1Ba66F292f6C626f37e25c438b152DD917`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- logs:
  - deployed @tx`0x3e0c2c3f7593b8af888c2b8fe3af79152426bdf2d0529f058722ae08c80c8991`
  - changed owner to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0xf68861171c602e3e75ca69e950957fcb908c7949c6df9a9ea3026c238ebb1e9c`
  - change owner to `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C` @tx`https://taikoscan.io/tx/0x9c41e10e3764f350deea1a15f4b22ceb0c927b83a9601a8e357ece9ed473de71`
  - impl corrected to `0x71583f1Ba66F292f6C626f37e25c438b152DD917` (live EIP-1967 value; prior logged `0x473dBf07…` was never the on-chain impl) @tx`0x2af7f602d10ff17bcb4588ea3bd8f4dc313537f4f9362bb6633a5b99a501b1e6` (May 29, 2024)

#### bridged_usdc_token (native)

- proxy: `0x07d83526730c7438048D55A4fc0b850e2aaB6f0b`
- impl: `0x996a7A32C387Fd83e127A358fBc192e110459f2d`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- master minter: `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8`
- logs:
  - deployed @tx`0xbd87fc07b1accbce04174c479cf9af6bb9c50b7e4677ec7417c4c6b327c30d01`
  - set erc20_vault as a minter @tx`0x71cc56f3209b375f5734fb5041e425ce2ba445baa407e0a7019598f46b32993b`
  - updated master minter to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0x6d8019683b10e59259610d57063c19d7a38b6f3de51eb94cce97818a7e0b9cc4`
  - transferred ownership to `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8` @tx`0x55ed56d6c30e366566436f8341cd2f54d14c94790398a24633068d08c8972d45`

## Other EOAs/Contracts

- safe-singleton-factory: `0x914d7Fec6aaC8cd542e72Bca78B30650d45643d7`
- WETH9: `0xA51894664A773981C6C112C43ce576f315d5b1B6`
- `davidcai.eth`:`0x56706F118e42AE069F20c5636141B844D1324AE1`
- `admin.l2.taiko.eth (label)`: `0xCa5b76Cc7A38b86Db11E5aE5B1fc9740c3bA3DE8`

#### delegate_controller

- proxy: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- impl: `0x6900f893Fb1dcf2868c7799Ac9a2dAf1c046c6bF`
- owner: `0xfA06E15B8b4c5BF3FC5d9cfD083d45c53Cbe8C7C`
- logs:
  - https://taikoscan.io/tx/0x2d60398c8f22ebccc3e3dfc5771f95cb104b2ea003230444879b08d0649d01af
