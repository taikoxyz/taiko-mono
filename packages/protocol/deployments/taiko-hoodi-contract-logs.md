# Taiko Hoodi network Contract Logs

## Notes

1. Code used on Taiko Hoodi must correspond to a commit on the main branch of the official repo: https://github.com/taikoxyz/taiko-mono.

## L1 Contracts

### shared_resolver

- proxy: `0x7bbacc9FFd29442DF3173b7685560fCE96E01b62`
- impl: `0xB2eAdD09D28bB9b21a3b31d6106d547989A333A0`
- owner: `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - cleared `bridged_erc20`, `bridged_erc721`, and `bridged_erc1155` on Dec 3, 2026 as part of Proposal0029
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026

### taiko_token

- proxy: `0xf3b83e226202ECf7E7bb2419a4C6e3eC99e963DA`
- impl: `0xc48387e71C38be79A30e904AaA139A6f1272df67`
- owner: `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded and initialized to version 2 on Dec 3, 2026 at commit `6f9f391483`
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026

### signal_service

- proxy: `0x4c70b7F5E153D497faFa0476575903F9299ed811`
- impl: `0x2D0DF6900fBe181bE5246268Aafd1ecb6c4C8B35`
- owner: `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Feb 4, 2026 at commit `a01f51c`
  - upgraded on Mar 4, 2026 at commit `a01f51c`
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026

### bridge

- proxy: `0x6a4cf607DaC2C4784B7D934Bcb3AD7F2ED18Ed80`
- impl: `0x9405EA1Df17d76da5EB2BBbA1199a10C74691cD4`
- owner: `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Nov 29, 2026 at commit `2ee89cf`
  - upgraded on Nov 29, 2026 at commit `bd48a19f29`
  - upgraded on Dec 28, 2026 at commit `cc7aef9dd` with `recallEnabled` set to `false`
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026
  - upgraded on Dec 29, 2026 at commit `cc7aef9dd` with `pauser` set to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`

### erc20_vault

- proxy: `0x0857cd029937E7a119e492434c71CB9a9Bb59aB0`
- impl: `0x57Dd64Bd6EFB3064eBFdF2f62b97e2A77929BA0c`
- owner: `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Dec 3, 2026 at commit `6f9f391483`
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026

### erc721_vault

- proxy: `0x4876e7993dD40C22526c8B01F2D52AD8FdbdF768`
- impl: `0x5eBEcb35a97ECAdb4c0aD2FB2728461a7EE26911`
- owner: `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Dec 3, 2026 at commit `6f9f391483`
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026

### erc1155_vault

- proxy: `0x81Ff6CcE1e5cFd6ebE83922F5A9608d1752C92c6`
- impl: `0xDe56e70adcB8875461736c02FD9de0B57Ba9098c`
- owner: `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Dec 3, 2026 at commit `6f9f391483`
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026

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
- impl: `0xEE84213e25407b8D4552217D239Ee21fC844C1f1`
- owner: `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Feb 2, 2026 at commit `392bfa0`
  - upgraded on Feb 4, 2026 at commit `a01f51c`
  - upgraded on Jul 9, 2026 at commit `a01f51c`
  - upgraded on Sep 21, 2026 at commit `a1a7bda`
  - upgraded on Dec 27, 2026 at commit `4d1c6c3e5` plus a final `revert();` in `saveForcedInclusion` (forced inclusion disabled)
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026

### preconf_whitelist

- proxy : `0x8B969Fcf37122bC5eCB4E0e5Ad65CEEC3f1393ba`
- impl : `0xeB614BE0Fe964A26B71D8CC02F9D7876352d7d15`
- owner : `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- logs:
  - deployed on Oct 20, 2025 at commit `2dfbeca`
  - upgraded on Feb 5, 2026 at commit `99429e4`
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026

### prover_whitelist

- proxy : `0xa9a84b6667A2c60BFdE8c239918d0d9a11c77E89`
- impl : `0x8bc913253BbB2EcCAf1F74C35cdeb4F5Eebe3785`
- owner : `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`
- provers:
  - taiko prover `0x0bc65a5144037DFD0cf7A5A9562ff490F7d5c7aA`
- logs:
  - deployed on Feb 2, 2026 at commit `392bfa0`
  - transferred ownership to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F` on Dec 29, 2026
  - replaced the taiko prover `0x7B399987D24FC5951f3E94A4cb16E87414bF2229` with `0x0bc65a5144037DFD0cf7A5A9562ff490F7d5c7aA` on Dec 29, 2026

## L2 Contracts

### delegate_controller

- proxy: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- impl: `0xAc7a8b0174c0497c1d345193eaD3F6eb151c7Cfa`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - upgraded on Dec 29, 2026 at commit `cc7aef9dd` with `daoController` set to `0x0185b821d398D6Bf7bB37Cc69BD4475Befd4E60F`

### bridge

- proxy: `0x1670130000000000000000000000000000000001`
- impl: `0x96635130cBE15fd368280eD5749D1e2969Cea55C`
- owner: `0xF7176c3aC622be8bab1B839b113230396E6877ab`
- logs:
  - transferred ownership to `0xF7176c3aC622be8bab1B839b113230396E6877ab` on Nov 26, 2025
  - upgraded on Feb 27, 2026 at commit `a8a3a06`
  - upgraded on Sep 3, 2026 at commit `dd6aad6`
  - upgraded on Nov 29, 2026 at commit `2ee89cf`
  - upgraded on Nov 29, 2026 at commit `bd48a19f29`
  - upgraded on Dec 28, 2026 at commit `cc7aef9dd` with `recallEnabled` set to `false`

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
  - cleared `bridged_erc20`, `bridged_erc721`, and `bridged_erc1155` on Dec 3, 2026 as part of Proposal0029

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
