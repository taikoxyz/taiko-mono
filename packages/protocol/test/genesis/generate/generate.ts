import { createHash } from "crypto";
import { Config } from "./interface";
const fs = require("fs");
const path = require("path");
const { ethers } = require("ethers");
const { deployTaikoAnchor } = require("./taikoAnchor");
const { deployERC20 } = require("./erc20");
const { checkEtnaConfig, deployEtna } = require("./etna");
// GENESIS_CONFIG names another configuration file; genesis.test.sh uses it to generate an Etna
// alloc for script/layer2/build_etna_genesis.py.
const config: Config = require(
    process.env.GENESIS_CONFIG
        ? path.resolve(process.env.GENESIS_CONFIG)
        : "../data/genesis_config.js",
);

// Generate a L2 genesis JSON based on the given configurations.
// ref: https://docs.soliditylang.org/en/latest/internals/layout_in_storage.html
async function main() {
    const contractOwner = config.contractOwner;
    const chainId = config.chainId;
    const seedAccounts = config.seedAccounts;
    const predeployERC20 = config.predeployERC20;

    if (
        !ethers.utils.isAddress(contractOwner) ||
        !Number.isInteger(chainId) ||
        !Array.isArray(seedAccounts) ||
        !seedAccounts.every((seedAccount) => {
            return (
                Object.keys(seedAccount).length === 1 &&
                ethers.utils.isAddress(Object.keys(seedAccount)[0]) &&
                Number.isInteger(Object.values(seedAccount)[0])
            );
        }) ||
        typeof predeployERC20 !== "boolean"
    ) {
        throw new Error(
            `invalid input: ${JSON.stringify({
                contractOwner,
                chainId,
                seedAccounts,
            })}`,
        );
    }

    // Refuse a bad Etna block before generating anything.
    if (config.etna !== undefined) checkEtnaConfig(config);

    console.log("config: %o", config);

    console.log("start deploy TaikoAnchor contract");

    let result = await deployTaikoAnchor(config, {
        alloc: {},
        storageLayouts: {},
    });

    if (config.predeployERC20) {
        console.log("start deploy an ERC-20 token");

        result = await deployERC20(config, result);
    }

    if (config.etna !== undefined) {
        console.log("start deploy the EtnaStaking and bridged TAIKO contracts");

        result = await deployEtna(config, result);
    }

    const allocSavedPath = path.join(__dirname, "../data/genesis_alloc.json");

    const alloc = JSON.stringify(result.alloc, null, 2);
    fs.writeFileSync(allocSavedPath, alloc);

    const layoutSavedPath = path.join(
        __dirname,
        "../data/genesis_storage_layout.json",
    );

    fs.writeFileSync(
        layoutSavedPath,
        JSON.stringify(result.storageLayouts, null, 2),
    );

    const configJsonSavedPath = path.join(
        __dirname,
        "../data/genesis_config.json",
    );
    const allocSha256 = config.etna
        ? createHash("sha256").update(alloc).digest("hex")
        : undefined;
    fs.writeFileSync(
        configJsonSavedPath,
        JSON.stringify(Object.assign({}, config, { allocSha256 })),
    );

    console.log("done");
    console.log(`alloc JSON saved to ${allocSavedPath}`);
    console.log(`layout JSON saved to ${layoutSavedPath}`);
    console.log(`config JSON saved to ${configJsonSavedPath}`);
}

main().catch((error) => {
    console.error(error);
    process.exitCode = 1;
});
