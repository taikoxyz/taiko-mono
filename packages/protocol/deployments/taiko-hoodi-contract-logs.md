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

### taiko_token

- proxy: `0xf3b83e226202ECf7E7bb2419a4C6e3eC99e963DA`
- impl: `0x791a16ed5D4728CAEC441DDDa38f1A2991349b6c`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`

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
- impl: `0x0F1d7ce7Bd5D3692963314dA199d9A37B2f586e1`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Nov 29, 2026 at commit [`2ee89cf`](https://github.com/taikoxyz/taiko-mono/commit/2ee89cf616e9ffedef53d043888770c0a23d4c91) ([upgrade tx](https://hoodi.etherscan.io/tx/0x953c8a5806f092d79d8cfcfa6219885feba8d17ecfc6d75e03a8d2607241725b))

### erc20_vault

- proxy: `0x0857cd029937E7a119e492434c71CB9a9Bb59aB0`
- impl: `0x4E385c0D2D285a790Af70786ED138E6e667719ea`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`

### erc721_vault

- proxy: `0x4876e7993dD40C22526c8B01F2D52AD8FdbdF768`
- impl: `0xd2751F9E5374a027E99E7a161d00cf220AD06312`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`

### erc1155_vault

- proxy: `0x81Ff6CcE1e5cFd6ebE83922F5A9608d1752C92c6`
- impl: `0x2288051cac7d137De4e571f45be6cBeF165D4293`
- owner: `0x1D2D1bb9D180541E88a6a682aCf3f61c1605B190`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`

### bridged_erc20

- impl: `0xC56b5528C7A26E39ea61c4D7A6BeE65ffc9459e1`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - deployed BridgedERC20V2 `0xC56b5528C7A26E39ea61c4D7A6BeE65ffc9459e1` on Sep 3, 2026 at commit `dd6aad6` and registered it as `bridged_erc20`

### bridged_erc721

- impl: `0x1f81E8503bf2Fe8F44053261ad5976C255455034`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`

### bridged_erc1155

- impl: `0xd763f72F20F62f6368D6a20bdeaE8f4A325f83c1`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`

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
- impl: `0x906a45e1F0275cD106BacA1909F5626C83F4Dd8F`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - upgraded on Feb 27, 2026 at commit `a8a3a06`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Nov 29, 2026 at commit [`2ee89cf`](https://github.com/taikoxyz/taiko-mono/commit/2ee89cf616e9ffedef53d043888770c0a23d4c91) ([L1 message tx](https://hoodi.etherscan.io/tx/0xfa0056f5c99988cee893c1fe25f6a276c54b267dfee9b780b32a6d111a3217ea), [L2 upgrade tx](https://hoodi.taikoscan.io/tx/0x33d2377ee16dd411a28969634ef80f754b2640b53f32e2145240ae1a810b46fa))

### erc20_vault

- proxy: `0x1670130000000000000000000000000000000002`
- impl: `0x9F147D8E70685E19119c33Bda7c9FBF59eCb75F3`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - updated on Feb 13, 2026 at commit `22ef025`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`

### erc721_vault

- proxy: `0x1670130000000000000000000000000000000003`
- impl: `0x0167013000000000000000000000000000000003`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025

### erc1155_vault

- proxy: `0x1670130000000000000000000000000000000004`
- impl: `0x0167013000000000000000000000000000000004`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025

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

- impl: `0xD7B40cff2Cd1f746246c50091653F1179e6Cd500`
- logs:
  - deployed BridgedERC20V2 `0xD7B40cff2Cd1f746246c50091653F1179e6Cd500` on Sep 3, 2026 at commit `dd6aad6` and registered it as `bridged_erc20`

### bridged_erc721

- impl: `0x0167013000000000000000000000000000010097`
- logs:

### bridged_erc1155

- impl: `0x0167013000000000000000000000000000010098`
- logs:
