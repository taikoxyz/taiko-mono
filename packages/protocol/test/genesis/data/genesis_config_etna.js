"use strict";
// Example new Etna devnet L2. Generate it with
// `GENESIS_CONFIG=test/genesis/data/genesis_config_etna.js pnpm genesis:gen`.
const base = require("./genesis_config.js");

const CHAIN_ID = 167001;

const PREMINT_PER_SEED_ACCOUNT = "1000000000000000000000000";

module.exports = Object.assign({}, base, {
  chainId: CHAIN_ID,
  // Required on a new Etna network; script/layer2/build_etna_genesis.py refuses false.
  usesBeaconRoots: true,
  contractAddresses: Object.getOwnPropertyDescriptor(
    base,
    "contractAddresses",
  ).get.call({ chainId: CHAIN_ID }),
  etna: {
    // Replace with the deployed L1 Inbox proxy.
    inbox: "0x00000000000000000000000000000000000100bb",
    l1TaikoToken: "0x00000000000000000000000000000000000100cc",
    stakingOwner: base.contractOwner,
    minStake: "1000000000000000000000000",
    vpUnit: "1000000000",
    nMax: "128",
    missLimit: "3600",
    missSlashBps: "1000",
    missReleaseLimit: "10800",
    withdrawalDelay: "302529",
    unsettledLimit: "151200",
    evidenceWindowBlocks: "151200",
    slashBountyBps: "1000",
    slashSink: base.contractOwner,
    forfeitBps: "1000",
    // Admits validator keys, as a multisig does on mainnet.
    registrar: base.contractOwner,
    devnet: true,
    premint: base.seedAccounts.map((seedAccount) => ({
      [Object.keys(seedAccount)[0]]: PREMINT_PER_SEED_ACCOUNT,
    })),
  },
});
