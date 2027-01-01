import { ethers } from "ethers";
import { Result } from "./interface";
const path = require("path");
const ARTIFACTS_PATH = path.join(__dirname, "../../../out/shared");
const { computeStorageSlots, getStorageLayout } = require("./utils");

export const TOKEN_NAME = "RegularERC20";
export const TOKEN_SYMBOL = "RGL";
export const PREMINT_SEED_ACCOUNT_BALANCE = ethers.BigNumber.from(1024000);

// deployERC20 generates a L2 genesis alloc of an ERC-20 contract,
// and premints some tokens for the seed accounts given in the configurations.
export async function deployERC20(
    config: any,
    result: Result,
): Promise<Result> {
    const { seedAccounts } = config;

    const alloc: any = {};
    const storageLayouts: any = {};

    const artifact = require(
        path.join(ARTIFACTS_PATH, "./RegularERC20.sol/RegularERC20.json"),
    );

    artifact.contractName = "RegularERC20";

    const address = config.contractAddresses.RegularERC20;
    if (!ethers.utils.isAddress(address)) {
        throw new Error(
            "genesis config: contractAddresses.RegularERC20 must be an address",
        );
    }

    const variables = {
        _name: TOKEN_NAME,
        _symbol: TOKEN_SYMBOL,
        _totalSupply: PREMINT_SEED_ACCOUNT_BALANCE.mul(seedAccounts.length),
        _balances: {} as any,
    };

    for (const account of seedAccounts) {
        variables._balances[Object.keys(account)[0]] =
            PREMINT_SEED_ACCOUNT_BALANCE;
    }

    alloc[address] = {
        contractName: artifact.contractName,
        storage: {},
        code: artifact.deployedBytecode.object,
        balance: "0x0",
    };

    storageLayouts[artifact.contractName] = await getStorageLayout(
        artifact.contractName,
    );

    for (const slot of computeStorageSlots(
        storageLayouts[artifact.contractName],
        variables,
    )) {
        alloc[address].storage[slot.key] = slot.val;
    }

    result.alloc = Object.assign(result.alloc, alloc);
    result.storageLayouts = Object.assign(
        result.storageLayouts,
        storageLayouts,
    );

    return result;
}
