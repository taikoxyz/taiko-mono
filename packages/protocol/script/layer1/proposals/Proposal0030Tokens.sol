// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title Proposal0030Tokens
/// @notice Every bridged-token proxy Proposal0030 upgrades, grouped by chain, token standard and,
/// for ERC20, by the initializer version the proxy is at.
/// @dev Enumerated from every `BridgedTokenDeployed` event the six vaults have emitted, and checked
/// against every contract the vaults have created (internal `create` transactions), through the
/// blocks in which Proposal0029 took effect: Ethereum block 26,677,009 and Taiko block 15,595,306.
/// From those blocks on, every token a vault deploys is a beacon proxy and needs no upgrade. Out of
/// scope, and absent from every list:
/// - Taiko native USDC `0x07d83526730c7438048D55A4fc0b850e2aaB6f0b` (Circle `FiatTokenProxy`);
/// - Taiko bridged TAIKO `0xA9d23408b9bA935c230493c40C73824Df71A0975` (`BridgedTaikoToken`, whose
///   storage layout is not `BridgedERC20V2`'s).
/// Both were linked through `ERC20Vault.changeBridgedToken`; the vaults deployed neither. Ethereum
/// has no bridged ERC1155.
/// The comments carry each canonical token's symbol and name as the vault event emitted them,
/// except for three the repository's typo check rejects.
/// @custom:security-contact security@taiko.xyz
library Proposal0030Tokens {
    /// @dev Ethereum BridgedERC20 proxies still at initializer version 1 (they run the May 2024
    /// `BridgedERC20` and have never had `BridgedERC20V2.init2()` called). They upgrade through
    /// `upgradeToAndCall(forwarder, init2())`.
    /// @return tokens_ The bridged-token proxies, in deployment order.
    function l1Erc20V1() internal pure returns (address[] memory tokens_) {
        tokens_ = new address[](4);
        tokens_[0] = 0xeb7DB5A01a56E5A207d18Ef345bB9D61280896cc; // MAGA: MAGA
        tokens_[1] = 0xb4f8Eb14481Ae4ef29653eDe4CF0653573eA0055; // WETH: Wrapped Ether
        tokens_[2] = 0x51392cFe1dBE0fB779e7CCAE4322d5bB73528A66; // USDC.e: Bridged USDC (Stargate)
        tokens_[3] = 0x51455b8743ac2DD663CF685C8EFd34aDA6D60E00; // tUSD: T Bucks
    }

    /// @dev Ethereum BridgedERC20V2 proxies already at initializer version 2. They upgrade through
    /// `upgradeTo(forwarder)`; `init2()` would revert on them.
    /// @return tokens_ The bridged-token proxies, in deployment order.
    function l1Erc20V2() internal pure returns (address[] memory tokens_) {
        tokens_ = new address[](9);
        tokens_[0] = 0x8610e4a6c9937335A70f08F8C69F9107d4A0e4C2; // wsxETH: Wrapped sxETH
        tokens_[1] = 0x858A382Ef781c46B919623E55422E263ca835817; // AVL: AVL
        tokens_[2] = 0x63E0C387e9FC1B2271157971a3d2fc1509f131B0; // DINO: Dino
        tokens_[3] = 0x07d08b0954f6054c80f321C057E6D58E41cF728A; // DINO: Dino
        tokens_[4] = 0xd29Bd1e4406d60a5eAACf73dEa10B6453561f79c; // cbBTC: Coinbase Wrapped BTC
        tokens_[5] = 0xf750014288DDAaF6fdc7b4B3fAAb1712DE0148a9; // SolvBTC: Solv BTC
        tokens_[6] = 0x226Ab0D533C03624019EE6675e3c17F8e1C77c53; // ezETH: Renzo Restaked ETH
        tokens_[7] = 0xB84ddA5a026E7E754C88E426e7c9be3659892245; // TKU: Taiku
        tokens_[8] = 0xcA00B8D8f73b76FDEA56D31488F4b550618f549F; // USDT: Tether USD
    }

    /// @dev Ethereum BridgedERC721 proxies.
    /// @return tokens_ The bridged-token proxies, in deployment order.
    function l1Erc721() internal pure returns (address[] memory tokens_) {
        tokens_ = new address[](9);
        tokens_[0] = 0xb899d483CA67bc3cEc8B6e9d3295a2871cb3051f; // TKN: Taikonauts
        tokens_[1] = 0xf50cffb00C05127382535fe9C29Da3c5D9d7D2DD; // TBB: Trailblazers Badges
        tokens_[2] = 0xe740D74374D0869CEA6236b0584c3Cf0b6d9D17e;
        tokens_[3] = 0x3ff594d042796C9efE7ff98B44339716870039f9; // IZISWAP-LIQUIDITY-NFT: iZiSwap Liquidity NFT
        tokens_[4] = 0xA46D13391C2a16a0485e4ded1a178659aa895360; // TKOON: Taikoon
        tokens_[5] = 0xD3F7cec7fbAC6Ea350dFF7128F199a002C8Df00B; // hMERK: Merkly Hyperlane NFT
        tokens_[6] = 0x611375e695F3459f457D9520B40BAd6d8D448675; // RTT: rhino.fi Taiko Trader
        tokens_[7] = 0x77D511FDCBD5497567473ebCdb6659e56b303b61; // UNI-V3-POS: Uniswap V3 Positions NFT-V1
        tokens_[8] = 0x21bfCDD0B0B10C91e1e4F0D5C904b3a0312D8a8D; // TBZ: Trailblazer
    }

    /// @dev Taiko BridgedERC20 proxies still at initializer version 1 (they run the genesis
    /// `BridgedERC20` predeploy `0x0167…010096`). They upgrade through
    /// `upgradeToAndCall(forwarder, init2())`.
    /// @return tokens_ The bridged-token proxies, in deployment order.
    function l2Erc20V1() internal pure returns (address[] memory tokens_) {
        tokens_ = new address[](15);
        tokens_[0] = 0xd347949F8C85d9f3d6B06bfc4F8c2E07c161f064; // LRC: LoopringCoin V2
        tokens_[1] = 0x2DEF195713CF4a606B49D07E520e22C17899a736; // USDT: Tether USD
        tokens_[2] = 0x3177805389A9d9EE25C8551818C4523C06F51a18; // BITCOIN: HarryPotterObamaSonic10Inu
        tokens_[3] = 0x0038cbAC16db1E2EA27f976784235090d9751CD4; // WETH: Wrapped Ether
        tokens_[4] = 0x407009AB3692B4e6e4ed7261F4B36ed0942c7195; // UNI: Uniswap
        tokens_[5] = 0xc4C410459fbaF8f7F86b6cEE52b4fA1282FF9704; // WBTC: Wrapped BTC
        tokens_[6] = 0xDC77038cc2B7365898d34806D7c7C98c9f3be2E4; // SIS: Symbiosis
        tokens_[7] = 0x7d02A3E0180451B17e5D7f29eF78d06F8117106C; // DAI: Dai Stablecoin
        tokens_[8] = 0xa2FbA3fDe6c9E7386716B577e1258577CB9b5Bf7; // iZi: izumi Token
        tokens_[9] = 0x2572cbEf4942DD220253D6C2E8EA962Ab9b6E9Df; // APE: ApeCoin
        tokens_[10] = 0x473C58b748156D3249cA31Baa3cAd9781EB6d97e; // rETH: Rocket Pool ETH
        tokens_[11] = 0xB0908E01879790269363ea9c5b41687115fD9085; // RPL: Rocket Pool Protocol
        tokens_[12] = 0x1406952bB5CC7AC9f2905FE71169bbcc14774E75; // DERI: Deri
        tokens_[13] = 0xA3B4A1838293A42B87b47b3078AF6595676eB53D; // ARPA: ARPA Token
        tokens_[14] = 0xfBe95b410d1E856273147F72Bf73B0d27985b042; // wstETH: Wrapped liquid staked Ether 2.0
    }

    /// @dev Taiko BridgedERC20V2 proxies already at initializer version 2.
    /// @return tokens_ The bridged-token proxies, in deployment order.
    function l2Erc20V2() internal pure returns (address[] memory tokens_) {
        tokens_ = new address[](18);
        tokens_[0] = 0x09413312b263fD252C16e592A45f4689F26cb79d; // CRV: Curve DAO Token
        tokens_[1] = 0xDd639497E324F326b2F97AF7F446c6d1989dCa3c; // MAGA: MAGA
        tokens_[2] = 0x4930B391698DB2E7627e4Ebb0fCA3f5F02032438; // sxETH: sxETH
        tokens_[3] = 0xc8F4518ed4bAB9a972808a493107926cE8237068; // crvUSD: Curve.Fi USD Stablecoin
        tokens_[4] = 0x8c74d11da5E6cE0498cd280F9209dFB0C5e048A7; // scrvUSD: Savings crvUSD
        tokens_[5] = 0xfe93132C6015bDf9d0b0F4329CB4cAE8e6819a8d; // BLOB: SirBlobby
        tokens_[6] = 0xDf77bcC181545832b619be92B2b8aA23856eA5ed; // sUSDa: USDa saving token
        tokens_[7] = 0x6609eF1634fDB36c044a3e0Efd28ED6b717AC72d; // AVL: AVL
        tokens_[8] = 0x756B6574b3162077A630895995B443aA68cD2015; // weETH: Wrapped eETH
        tokens_[9] = 0x6B3DFC9bFadaef550E006d1940b59EC237ff4b56; // uniBTC: uniBTC
        tokens_[10] = 0xABE0a8afcA51F5E760385Cb7883E15ADbb3D386f; // M-BTC: Merlin BTC
        tokens_[11] = 0x0d6e390090dA28878DF6ffBD083ec7e088A9de24; // RUBY: RubyToken
        tokens_[12] = 0x291b348546b67Ede321714b4f65a7c20B888cA6A; // ezETH: Renzo Restaked ETH
        tokens_[13] = 0x98f0C7c7452f56Aa25552BD419019ab3da7f399e; // cbBTC: Coinbase Wrapped BTC
        tokens_[14] = 0xC284A781072442cC1882a8Db4573990B7B49DaC4; // ZKC: ZK Coin
        tokens_[15] = 0xC9cc4f088947082DeEe3bd42b40C1bB2B4392cE7; // XOR: Sora Token
        tokens_[16] = 0x69170474A3AC9d1f3526Db62Ea79cD4Cf2fFd290; // PORT3: Port3 Network
        tokens_[17] = 0x573DE408BF57511dF1c15A53e29C81d6e9232BE5; // TBCD: SORA TBC Dollar
    }

    /// @dev Taiko BridgedERC721 proxies.
    /// @return tokens_ The bridged-token proxies, in deployment order.
    function l2Erc721() internal pure returns (address[] memory tokens_) {
        tokens_ = new address[](61);
        tokens_[0] = 0x50a0829b0c4919a00527550a4897678275BbC144; // ARS: ARCStellars
        tokens_[1] = 0xe92FA87BFc487142D05247373601B852B4536A34; // CARELLA: Memes & Myths
        tokens_[2] = 0x6F6a637378c79143E4C80Bbdf2B575D9C425327b; // LTIGRZ: Lost Tigerz
        tokens_[3] = 0x29Aa5f6621BEb73cEe13D6D0702157b014be8A84; // UD: .crypto
        tokens_[4] = 0x4f98c28610591D2a4B6A755BCC36A3177bAAdAc6; // goblinjump: goblinjump
        tokens_[5] = 0x8cE00983aCBC61415A902Da9d5593c2853cE05F6; // FIRE: Fire
        tokens_[6] = 0xB81134E8cbF560e1341b3d02f330b967A7B97F33; // Mainnet Alpha: Mainnet Alpha
        tokens_[7] = 0x51634c7B923f3a98eC71549452F70EDce728d95A; // BNB: Bones and Bananas
        tokens_[8] = 0x77E17d8d73E3414Fe33055F13e3B0dCDC961BAe9; // EIGENWORLDS: EigenWorlds
        tokens_[9] = 0xfD71b52E12c693B152ef5A01362923dfe3E6f841; // ZORB: Zorbs
        tokens_[10] = 0xfd2e6d61De1825cC43F56359C6437b55eBD65Aeb; // SVB: SiliconValleyBankers
        tokens_[11] = 0x19D1Cc802ED09De9684bAb44172D1937Fd2f8f8F; // art_of_mob_ladies_first: Art of Mob Ladies First
        tokens_[12] = 0x5d50fBB6aB29E6839887DC4ABC5bDF832AFE1532; // DNA: Zerion DNA 1.0
        tokens_[13] = 0x0822539e5c3812DF0BbcDA8149e9438F3d0cB46B; // $WORLDBUILDERS: EigenLayer World Builders
        tokens_[14] = 0xBfde279ae0C075C6F5D2d87298fa4f6AEDF626d8; // SHAPELLA: ShapellaUpgrade
        tokens_[15] = 0x7727B15FA3203bA408C227d80d063D5C6a9462d5; // OGPN: Probably Nothing Genesis NFT
        tokens_[16] = 0x551d77c0cBeA23d4cD67629635C04071Eb39DdD7; // Polyhedra 2024: Polyhedra 2024
        tokens_[17] = 0xb877276187bcae9AA59e9A296DfFb9eF2983ac82; // BTC: BTC_GRK
        tokens_[18] = 0x1Db76079bC95f862a4865Fa117260cB3c2F21258; // R8: RO8ONAUT
        tokens_[19] = 0x5102E5a1F2449CA233f1f734057C0eB328092aC9; // WLDAPP: Introducing World App
        tokens_[20] = 0xF57C8Bc78Ec553B27C3bBEebeA1544f17FCA618B; // UNI-V3-POS: Uniswap V3 Positions NFT-V1
        tokens_[21] = 0x2521f59f28F34503A7AFA5763b1aF21a467b689E; // RBZGS: Rainbow Zorb Noggles
        tokens_[22] = 0x2a5E1ac01ea59Ee2c786c9440Bf004Ef8562B750; // ENJOY: breathe in. breathe out. enjoy.
        tokens_[23] = 0x02c8553Ec5db49540472FB8a9F3AFf8fC094B0F8; // LAX: 3am in LA
        tokens_[24] = 0xb2F49220Fb5E82C9E305Ce1CCd0F03D06Ae3Addd; // AOFE: Anticipation (of a future event)
        tokens_[25] = 0x733Db51f7Df8c0E33FD7A3895ad702cB6759b24a; // Standa: Standametti
        tokens_[26] = 0x61C227eeA2b110B7678943bC74C1CB0870fC494a; // LZE: Layer Zero Expedition
        tokens_[27] = 0xDD206060036FF397A6899fbCE9819dA6A53f317c; // JML: John McAfee Legacy
        tokens_[28] = 0x3C62d059Ba99bE3569e2279Ad8deE19916ad4af6; // NOTDOODLECATSNFT: Not a Doodle Cats NFT Project
        tokens_[29] = 0x179209A913b8D8b377D5A5C0731e94B5602390b0; // MERGE: TheMerge
        tokens_[30] = 0x459fA51b3c7Aa09f0b3d7463A2Efd8928431d4c6; // HOL: Holidays
        tokens_[31] = 0x7a4509141992327836ebeaF745b37b5DC3b17c24; // FLCKR: Flckrs (Official)
        tokens_[32] = 0x34cFf18Cf88f4Ab33429bB7F8A829260B3A1a0e3; // FT Gang: Friend Tech Gang
        tokens_[33] = 0x7cF62aD42D3D145600c1584dD335343dB79b6C49; // aimc: Ai Mooncatz
        tokens_[34] = 0xaFbeB75Ff90E4cFDA4a01FABC2301990895B054B; // DELTABIRD: deltabirdswtf
        tokens_[35] = 0xF847A0C4450277772A5E424DC4a9D8A3101eDd52; // BTC: BTC spyrz34
        tokens_[36] = 0xf1Eff36d36894666Df71c8bFA1Ed9FA5d806BE8A; // TT: TopToads
        tokens_[37] = 0x5fCC561FaFBC78347ccEc07FF349be11eA39601b;
        tokens_[38] = 0x3359579B1D3a6d45B846DC0e799bAc9fD96023F4; // Fight: Trump Fight
        tokens_[39] = 0xCD1994d630d21bF6ff91640436FF8056137D58fD; // LAM: Lambo
        tokens_[40] = 0x3D1b731347e04Eb8023468DC37929042De06fcFb; // DRIPS: Nice Drips
        tokens_[41] = 0x446Bd20b302FB35af5cfB7C4ACF04f4Ee840d0c3; // LUN: lunoskilaki
        tokens_[42] = 0xAA869bbe38cDcb3032563249E27e879D4D111ba0; // ETHCHI: ETHChicago
        tokens_[43] = 0x31317Ea9e702b79E39a1287b895c6418ba7d2bA9; // N2MOwners: NFTs2Me Owners
        tokens_[44] = 0xeF370BE01e0cE5C176269dC91A891126c8275e15; // BS: Baby Skeletons
        tokens_[45] = 0xDC661a12CA833f65B00Ef58a379ff1c7FBAeE9E6; // QMC: Quantum Milady Cats
        tokens_[46] = 0xD9ac86763815f2BB73890dB84219f9439f1Cbab1; // BASEINTRODUCED: Base, Introduced
        tokens_[47] = 0xbCD0D789107d195a5B13693db27c5aa4626d7bFA; // MMS: MiladMigos
        tokens_[48] = 0x23Ee1F5cb7aFE88EE5DDb8B3b3E7736243E9207d; // BIR: bird dance
        tokens_[49] = 0xa31B66c6f6eC0eC0287B60C2866C7896d0Bc6400; // VITALIKS: VitalikPunks
        tokens_[50] = 0x22E2BCA80e8010858A66355cB244d28a76938c28; // ddd: ddd
        tokens_[51] = 0x3acD891C751591bf136F5DB46A1a0bDECc30C62e; // BEB: BEB
        tokens_[52] = 0xB50725dFEAe10aDB92fd188d02aa14a0B38A6D97;
        tokens_[53] = 0xbB50765eB9B9fEF0A5aBA4141B4B16B030C7ee73; // BMHRR: Bored Mummy Halloween Royal Rumble
        tokens_[54] = 0x1530aA673669F3843BE1e47C53D8e1C3F85D2D18; // MOF: Milady Of Future
        tokens_[55] = 0xc78ee5Ac92FeCe83c2601140e1A805Ec6e287f9F; // RASTA: Cryptorastas
        tokens_[56] = 0x587e588d862Be465C4d75932954Fe5F45023d867; // PStack: Pepe Stack
        tokens_[57] = 0x12488FbA9b1D32D40F7d8D22dDf8f493fA90D14b; // AfroStyle: AfroStyle
        tokens_[58] = 0x59638Aef43073d70Fc3eF292520Ab2cDdc3C1222; // NLG: Nito Labs Genesis
        tokens_[59] = 0xEE6d60Eb2Bf6b1B8ED3e0a97bf9f93EEB39D9206; // RubyNFT: RubyTokenNFT
        tokens_[60] = 0x2c3DA555D758472739deF4D2805A54492132ea8b; // DOODLEPENGS: Doodles Penguin
    }

    /// @dev Taiko BridgedERC1155 proxies.
    /// @return tokens_ The bridged-token proxies, in deployment order.
    function l2Erc1155() internal pure returns (address[] memory tokens_) {
        tokens_ = new address[](19);
        tokens_[0] = 0x3832379150EAcaf2230dB0Fcf55E390F82008F92; // ZPR NFT: Zapper NFT V2
        tokens_[1] = 0xb9b0710A706F72ADB087b0485618d9fDe4526378; // (empty): !fundrop Stickers
        tokens_[2] = 0xa2ec7ea00e620c17035d54a49CD543018cFd2d96; // (empty): NameWrapper
        tokens_[3] = 0x480d9F1Db320E5fb73843277BC751d197Ed08498; // ZPR_NFT: Zapper NFT
        tokens_[4] = 0x4531c7f5d6E5b4D96D3d5531a9d20C3e3715749a; // LL: parallel
        tokens_[5] = 0x63AEE09AC7abA08bCf0311ba919418D2da723045; // (empty): (empty)
        tokens_[6] = 0xDa26d1F2C4F9F9A49Dfc228cEBe36fe907696b53; // BKAN: The Art of Kanizay
        tokens_[7] = 0x3DD7812F601cF0da7Ace545302a78E45b0642448; // WEBB3: James Webb Space Telescope NFTs
        tokens_[8] = 0x69Cb6e6551986EFB18da6369bED34b31F6Db3d68; // CORGI: Crypto Corgis Breeder
        tokens_[9] = 0x27474453AB414aE14b33B521e4147ABe977b9Af4; // M-NFTS: Mirror Community NFTs
        tokens_[10] = 0xd4365ff83e91bbD0CEe0352b0Fbd5E66E7f8E828; // CREW: SwapShip Crew
        tokens_[11] = 0x967AdE3bb835F0B4c03B4d749e98fCbeA447d3fB; // GBC: GBC Artworks
        tokens_[12] = 0xE422D8ac948E661B12Fd407508561EBb61074536; // RSRC: LVCIDIA// RESOURCES
        tokens_[13] = 0x78C96a4e3D068428EB013e8917083681f173d3ea; // (empty): (empty)
        tokens_[14] = 0xc295Aba6679b517BB6939A6827626b9ca97da102; // (empty): (empty)
        tokens_[15] = 0x6448313034485E2078C74051c3E046468975b2cf; // (empty): (empty)
        tokens_[16] = 0xcF0E03826A17899309665b2d33923771953215f6; // (empty): (empty)
        tokens_[17] = 0x10C73F58B3Aa341dE9CADD95D600fcB84e857221; // (empty): (empty)
        tokens_[18] = 0x5555AD4E3D3fDE454b77923209492669Afd28Acd; // (empty): (empty)
    }
}
