# Taiko Hoodi network Contract Logs

## Notes

1. Code used on Taiko Hoodi must correspond to a commit on the main branch of the official repo: https://github.com/taikoxyz/taiko-mono.

## L1 Contracts

### shared_resolver

- proxy: `0x7bbacc9FFd29442DF3173b7685560fCE96E01b62`
- impl: `0xB2eAdD09D28bB9b21a3b31d6106d547989A333A0`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - cleared `bridged_erc20`, `bridged_erc721`, and `bridged_erc1155` on Dec 3, 2026 as part of Proposal0029 ([ERC20](https://hoodi.etherscan.io/tx/0x345595ff97744b09d21999e2741b5c3a81d3a9c0ab495c9938113a87a2b4f54e), [ERC721](https://hoodi.etherscan.io/tx/0x191d202b18aafa70128dc3d21f2c12102c5a18807c1ba792cd6f1bf8a8cd1fef), [ERC1155](https://hoodi.etherscan.io/tx/0xb00bb4884e1684fac4a8b7e7bb7ff91f20030e375454e096f0f5e75ed2b9f7b3))

### taiko_token

- proxy: `0xf3b83e226202ECf7E7bb2419a4C6e3eC99e963DA`
- impl: `0xc48387e71C38be79A30e904AaA139A6f1272df67`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded and initialized to version 2 on Dec 3, 2026 at commit `6f9f391483` ([tx](https://hoodi.etherscan.io/tx/0x4bf06a4c9a0f1b35c1d02dc7f8435c37b04fcec28d3d6b677dea65c1edb60104))

### signal_service

- proxy: `0x4c70b7F5E153D497faFa0476575903F9299ed811`
- impl: `0x2D0DF6900fBe181bE5246268Aafd1ecb6c4C8B35`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Feb 4, 2026 at commit `a01f51c`
  - upgraded on Mar 4, 2026 at commit `a01f51c`

### bridge

- proxy: `0x6a4cf607DaC2C4784B7D934Bcb3AD7F2ED18Ed80`
- impl: `0x73494Eb5231873A52c864f59A3FdD3Bb7FcE26dF`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Nov 29, 2026 at commit `2ee89cf`
  - upgraded on Nov 29, 2026 at commit `bd48a19f29`

### erc20_vault

- proxy: `0x0857cd029937E7a119e492434c71CB9a9Bb59aB0`
- impl: `0x57Dd64Bd6EFB3064eBFdF2f62b97e2A77929BA0c`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Dec 3, 2026 at commit `6f9f391483` ([tx](https://hoodi.etherscan.io/tx/0x588cbe713f0ecbe2350758169546b6f85e888bcb2135b94e1deb0e0ae87c76a4))

### erc721_vault

- proxy: `0x4876e7993dD40C22526c8B01F2D52AD8FdbdF768`
- impl: `0x5eBEcb35a97ECAdb4c0aD2FB2728461a7EE26911`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Dec 3, 2026 at commit `6f9f391483` ([tx](https://hoodi.etherscan.io/tx/0x234d014103c90f51d63e3b966c3ebaeabd49f45e2b519b684f771c141fa34686))

### erc1155_vault

- proxy: `0x81Ff6CcE1e5cFd6ebE83922F5A9608d1752C92c6`
- impl: `0xDe56e70adcB8875461736c02FD9de0B57Ba9098c`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Dec 3, 2026 at commit `6f9f391483` ([tx](https://hoodi.etherscan.io/tx/0xa050df45bc37d930227013a943a788e8ab51c2fe6ae3f0b0b2afa1fc29822d31))

### bridged_erc20

- vault beacon impl: `0x60F14cBc44856B62bDB197AA290808F6B81D41eA`
- former resolver impl: `0xC56b5528C7A26E39ea61c4D7A6BeE65ffc9459e1`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - deployed BridgedERC20V2 `0xC56b5528C7A26E39ea61c4D7A6BeE65ffc9459e1` on Sep 3, 2026 at commit `dd6aad6` and registered it as `bridged_erc20`
  - installed as the ERC20 vault beacon implementation on Dec 3, 2026 at commit `6f9f391483`

### bridged_erc721

- vault beacon impl: `0x7F8d2Fb188099CD8f5e3A2cF2DAE379f3Ad1Fd36`
- former resolver impl: `0x1f81E8503bf2Fe8F44053261ad5976C255455034`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - installed as the ERC721 vault beacon implementation on Dec 3, 2026 at commit `6f9f391483`

### bridged_erc1155

- vault beacon impl: `0x4E6835EeB82411973b80B2023313B08f69ab0e88`
- former resolver impl: `0xd763f72F20F62f6368D6a20bdeaE8f4A325f83c1`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - installed as the ERC1155 vault beacon implementation on Dec 3, 2026 at commit `6f9f391483`

### inbox

- proxy: `0xeF4bB7A442Bd68150A3aa61A6a097B86b91700BF`
- impl: `0x15B304bab39CD34e043136328E48A14AdB9ea46e`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Feb 2, 2026 at commit `392bfa0`
  - upgraded on Feb 4, 2026 at commit `a01f51c`
  - upgraded on Jul 9, 2026 at commit `a01f51c`
  - upgraded on Sep 21, 2026 at commit `a1a7bda`

### preconf_whitelist

- proxy : `0x8B969Fcf37122bC5eCB4E0e5Ad65CEEC3f1393ba`
- impl : `0xeB614BE0Fe964A26B71D8CC02F9D7876352d7d15`
- owner : `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Feb 5, 2026 at commit `99429e4`

### prover_whitelist

- proxy : `0xa9a84b6667A2c60BFdE8c239918d0d9a11c77E89`
- impl : `0x8bc913253BbB2EcCAf1F74C35cdeb4F5Eebe3785`
- owner : `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- provers:
  - taiko prover `0x7B399987D24FC5951f3E94A4cb16E87414bF2229`
- logs:
  - deployed on Feb 2, 2026 at commit `392bfa0`

## L2 Contracts

### delegate_controller

- proxy: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- impl: `0xEe9E92E8C237B22c8bddA6FBfeFe941876d21887`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`

### bridge

- proxy: `0x1670130000000000000000000000000000000001`
- impl: `0x342D0d96dCd01e275e9F07E601f97c87e5cDf018`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - upgraded on Feb 27, 2026 at commit `a8a3a06`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Nov 29, 2026 at commit `2ee89cf`
  - upgraded on Nov 29, 2026 at commit `bd48a19f29`

### erc20_vault

- proxy: `0x1670130000000000000000000000000000000002`
- impl: `0xeDa4627FE4A86798FaBC56D27C5ab5B4AEAE3B36`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - updated on Feb 13, 2026 at commit `22ef025`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Dec 3, 2026 at commit `6f9f391483`

### erc721_vault

- proxy: `0x1670130000000000000000000000000000000003`
- impl: `0x4b92f7dC062DD9E6B25E21f5990192120b8bfD4b`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - upgraded on Dec 3, 2026 at commit `6f9f391483`

### erc1155_vault

- proxy: `0x1670130000000000000000000000000000000004`
- impl: `0xA3c340551704Eba400E51eBA4899f0fc25cde45F`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - upgraded on Dec 3, 2026 at commit `6f9f391483`

### signal_service

- proxy: `0x1670130000000000000000000000000000000005`
- impl: `0x22efa1915629712320C60E90E44CD412F0Ee98FE`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - upgraded on Feb 4, 2026 at commit `a01f51c`
  - upgraded on Mar 2, 2026 at commit `a01f51c`

### shared_resolver

- proxy: `0x1670130000000000000000000000000000000006`
- impl: `0x0167013000000000000000000000000000000006`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - cleared `bridged_erc20`, `bridged_erc721`, and `bridged_erc1155` on Dec 3, 2026 as part of Proposal0029 ([L2 governance execution](https://hoodi.taikoscan.io/tx/0xa2003996aa5a10bf01aff972554fa8239ea31591082313a1b43d8b6eef17cb86))

### taiko_anchor

- proxy: `0x1670130000000000000000000000000000010001`
- impl: `0x70A65dDf64960b9901Df488825c1CBFBc9AE9685`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - updated on Dec 19, 2025 at commit `7492388`
  - upgraded on Feb 4, 2026 at commit `a01f51c`
  - upgraded on Mar 2, 2026 at commit `a01f51c`

### bridged_erc20

- vault beacon impl: `0xF65E6F32E280fba76c685b85f8F5866DE6F55386`
- former resolver impl: `0xD7B40cff2Cd1f746246c50091653F1179e6Cd500`
- logs:
  - deployed BridgedERC20V2 `0xD7B40cff2Cd1f746246c50091653F1179e6Cd500` on Sep 3, 2026 at commit `dd6aad6` and registered it as `bridged_erc20`
  - installed as the ERC20 vault beacon implementation on Dec 3, 2026 at commit `6f9f391483`

### bridged_erc721

- vault beacon impl: `0xEC08e6131B89D35AbF0Ff10f10Eb55714E874059`
- former resolver impl: `0x0167013000000000000000000000000000010097`
- logs:
  - installed as the ERC721 vault beacon implementation on Dec 3, 2026 at commit `6f9f391483`

### bridged_erc1155

- vault beacon impl: `0x4b8B88d644C75CC587b067d39A5500F3fa9B8483`
- former resolver impl: `0x0167013000000000000000000000000000010098`
- logs:
  - installed as the ERC1155 vault beacon implementation on Dec 3, 2026 at commit `6f9f391483`
