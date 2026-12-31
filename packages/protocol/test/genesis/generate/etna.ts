import { ethers } from "ethers";
import { Config, Result } from "./interface";
import { getImmutableReference, replaceImmutableValues } from "./taikoAnchor";
const path = require("path");
const { computeStorageSlots, getStorageLayout } = require("./utils");
const ARTIFACTS_PATH = path.join(__dirname, "../../../out/layer2");

const { BigNumber } = ethers;

const IMPLEMENTATION_SLOT =
    "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";

const TAIKO_SUPPLY = BigNumber.from(10).pow(27);
// EtnaStaking's constructor and `init` bounds; a predeploy runs neither.
const MAX_SEATS = 128;
const MIN_VP_UNIT = 867_361_738;
const BPS = 10_000;
const MAX_MISS_LIMIT = 65_535;
const MAX_UNSETTLED_LIMIT = 262_144;
const PUBLIC_CHAIN_IDS = [167000, 167009, 167013];

// EtnaStaking calls HasClaim where the deterministic deployment proxy puts it with a zero salt.
const DEPLOYMENT_PROXY = "0x4e59b44847b379578588920cA78FbF26c0B4956C";

const STAKING_IMMUTABLES = [
    "token",
    "l1ChainId",
    "inbox",
    "vpUnit",
    "nMax",
    "missLimit",
    "missSlashBps",
    "missReleaseLimit",
    "withdrawalDelay",
    "slashBountyBps",
    "slashSink",
    "forfeitBps",
    "registrar",
];

// solc's storage layout omits ERC-7201 structs, so the offset of `StakingStorage.minStake` is
// counted by hand; EtnaStakingLayout.t.sol and GenerateGenesis.g.sol fail if the field moves.
const MIN_STAKE_SLOT = word(erc7201("taiko.etna.staking").add(400));

// Raw BridgedTaikoToken slots no variable name reaches: OZ's EIP-712 `_name` shares the ERC-20
// `_name` label, and `_totalSupplyCheckpoints` is an array.
const EIP712_NAME_SLOT = 353;
const EIP712_VERSION_SLOT = 354;
const TOTAL_SUPPLY_CHECKPOINTS_SLOT = 456;

const TOKEN_NAME = "Taiko Token";
const TOKEN_SYMBOL = "TAIKO";

interface EtnaParams {
    inbox: string;
    l1TaikoToken: string;
    stakingOwner: string;
    slashSink: string;
    registrar: string;
    minStake: ethers.BigNumber;
    vpUnit: ethers.BigNumber;
    nMax: ethers.BigNumber;
    missLimit: ethers.BigNumber;
    missSlashBps: ethers.BigNumber;
    missReleaseLimit: ethers.BigNumber;
    withdrawalDelay: ethers.BigNumber;
    slashBountyBps: ethers.BigNumber;
    forfeitBps: ethers.BigNumber;
    premint: Array<{ account: string; amount: ethers.BigNumber }>;
    premintTotal: ethers.BigNumber;
    addresses: {
        EtnaStaking: string;
        EtnaStakingImpl: string;
        BridgedTaikoToken: string;
        BridgedTaikoTokenImpl: string;
        ERC20Vault: string;
    };
}

export function checkEtnaConfig(config: Config): EtnaParams {
    const etna: any = config.etna;
    if (typeof etna !== "object" || etna === null) {
        throw new Error("genesis config: etna must be an object");
    }
    if (etna.devnet && PUBLIC_CHAIN_IDS.includes(config.chainId)) {
        throw new Error(
            `genesis config: etna.devnet is refused on chain ${config.chainId}`,
        );
    }

    const params: any = {
        inbox: nonZeroAddress(etna.inbox, "etna.inbox"),
        l1TaikoToken: nonZeroAddress(etna.l1TaikoToken, "etna.l1TaikoToken"),
        stakingOwner: nonZeroAddress(etna.stakingOwner, "etna.stakingOwner"),
        slashSink: nonZeroAddress(etna.slashSink, "etna.slashSink"),
        registrar: address(etna.registrar, "etna.registrar"),
        addresses: {},
    };
    const expected = Reflect.get(
        require("../data/genesis_config.js"),
        "contractAddresses",
        config,
    );
    for (const name of [
        "SignalService",
        "SignalServiceImpl",
        "EtnaStaking",
        "EtnaStakingImpl",
        "BridgedTaikoToken",
        "BridgedTaikoTokenImpl",
        "ERC20Vault",
    ]) {
        params.addresses[name] = nonZeroAddress(
            (config.contractAddresses as any)?.[name],
            `contractAddresses.${name}`,
        );
        if (params.addresses[name] !== expected[name]) {
            throw new Error(
                `genesis config: ${name} does not match chain ${config.chainId}`,
            );
        }
    }
    if (!Number.isInteger(config.l1ChainId) || config.l1ChainId <= 0) {
        throw new Error(
            "genesis config: l1ChainId must be a positive integer on an Etna network",
        );
    }

    for (const name of [
        "minStake",
        "vpUnit",
        "nMax",
        "missLimit",
        "missSlashBps",
        "missReleaseLimit",
        "withdrawalDelay",
        "slashBountyBps",
        "forfeitBps",
    ]) {
        params[name] = decimal(etna[name], `etna.${name}`);
    }
    const { minStake, vpUnit, nMax, withdrawalDelay } = params;
    const unsettledLimit = decimal(etna.unsettledLimit, "etna.unsettledLimit");
    const evidenceWindowBlocks = decimal(
        etna.evidenceWindowBlocks,
        "etna.evidenceWindowBlocks",
    );

    inRange(nMax, "etna.nMax", 1, MAX_SEATS);
    if (vpUnit.lt(MIN_VP_UNIT)) {
        throw new Error(
            `genesis config: etna.vpUnit ${vpUnit} is below ${MIN_VP_UNIT}`,
        );
    }
    if (minStake.lt(vpUnit)) {
        throw new Error(
            `genesis config: etna.minStake ${minStake} is below etna.vpUnit ${vpUnit}`,
        );
    }
    inRange(params.missLimit, "etna.missLimit", 1, MAX_MISS_LIMIT);
    inRange(
        params.missReleaseLimit,
        "etna.missReleaseLimit",
        params.missLimit,
        MAX_MISS_LIMIT,
    );
    inRange(params.missSlashBps, "etna.missSlashBps", 1, BPS);
    inRange(params.slashBountyBps, "etna.slashBountyBps", 0, BPS - 1);
    inRange(params.forfeitBps, "etna.forfeitBps", 1, BPS);
    inRange(unsettledLimit, "etna.unsettledLimit", 1, MAX_UNSETTLED_LIMIT);
    if (evidenceWindowBlocks.isZero()) {
        throw new Error(
            "genesis config: etna.evidenceWindowBlocks must be positive",
        );
    }
    const leastDelay = unsettledLimit.add(128 + 1).add(evidenceWindowBlocks);
    if (withdrawalDelay.lt(leastDelay)) {
        throw new Error(
            `genesis config: etna.withdrawalDelay ${withdrawalDelay} is below etna.unsettledLimit + 129 + etna.evidenceWindowBlocks = ${leastDelay}`,
        );
    }

    if (typeof etna.devnet !== "boolean") {
        throw new Error("genesis config: etna.devnet must be a boolean");
    }
    if (!Array.isArray(etna.premint)) {
        throw new Error("genesis config: etna.premint must be an array");
    }
    params.premint = [];
    params.premintTotal = BigNumber.from(0);
    for (const entry of etna.premint) {
        if (
            typeof entry !== "object" ||
            entry === null ||
            Object.keys(entry).length !== 1
        ) {
            throw new Error(
                "genesis config: each etna.premint entry must be one { address: amount } pair",
            );
        }
        const [key, value] = Object.entries(entry)[0];
        const account = nonZeroAddress(key, "an etna.premint account");
        if (params.premint.some((p: any) => p.account === account)) {
            throw new Error(
                `genesis config: etna.premint lists ${account} twice`,
            );
        }
        const amount = decimal(value, `etna.premint amount of ${account}`);
        if (amount.isZero()) {
            throw new Error(
                `genesis config: etna.premint amount of ${account} must be positive`,
            );
        }
        params.premint.push({ account, amount });
        params.premintTotal = params.premintTotal.add(amount);
    }
    if (params.premint.length !== 0 && etna.devnet !== true) {
        throw new Error(
            "genesis config: etna.premint needs etna.devnet true: it mints L2 TAIKO that no L1 TAIKO backs",
        );
    }
    if (params.premintTotal.gt(TAIKO_SUPPLY)) {
        throw new Error(
            `genesis config: etna.premint totals ${params.premintTotal}, above 10^27, TAIKO's supply`,
        );
    }

    return params as EtnaParams;
}

export async function deployEtna(
    config: Config,
    result: Result,
): Promise<Result> {
    const params = checkEtnaConfig(config);
    const { addresses } = params;

    const proxy = require(
        path.join(ARTIFACTS_PATH, "./ERC1967Proxy.sol/ERC1967Proxy.json"),
    );
    const uupsReferences: any = getImmutableReference("UUPSUpgradeable", [
        "__self",
    ]);
    const essentialReferences: any = getImmutableReference(
        "EssentialContract",
        ["__resolver"],
    );
    const stakingReferences: any = getImmutableReference(
        "EtnaStaking",
        STAKING_IMMUTABLES,
    );
    const tokenReferences: any = getImmutableReference("BridgedTaikoToken", [
        "erc20Vault",
    ]);

    const stakingValues: any = {
        token: addresses.BridgedTaikoToken,
        l1ChainId: config.l1ChainId,
        inbox: params.inbox,
        vpUnit: params.vpUnit,
        nMax: params.nMax,
        missLimit: params.missLimit,
        missSlashBps: params.missSlashBps,
        missReleaseLimit: params.missReleaseLimit,
        withdrawalDelay: params.withdrawalDelay,
        slashBountyBps: params.slashBountyBps,
        slashSink: params.slashSink,
        forfeitBps: params.forfeitBps,
        registrar: params.registrar,
    };
    const stakingCode = patchImmutables("EtnaStaking", [
        { id: uupsReferences.__self.id, value: addresses.EtnaStakingImpl },
        { id: essentialReferences.__resolver.id, value: 0 },
        ...STAKING_IMMUTABLES.map((name) => ({
            id: stakingReferences[name].id,
            value: stakingValues[name],
        })),
    ]);
    const tokenCode = patchImmutables("BridgedTaikoToken", [
        {
            id: uupsReferences.__self.id,
            value: addresses.BridgedTaikoTokenImpl,
        },
        { id: essentialReferences.__resolver.id, value: 0 },
        { id: tokenReferences.erc20Vault.id, value: addresses.ERC20Vault },
    ]);

    const tokenLayout = await getStorageLayout("BridgedTaikoToken");
    checkTokenRawSlots(tokenLayout);

    const balances: any = {};
    for (const { account, amount } of params.premint) {
        balances[account] = amount;
    }
    const tokenSlots: any = {
        [IMPLEMENTATION_SLOT]: addresses.BridgedTaikoTokenImpl,
        [word(EIP712_NAME_SLOT)]: shortString(TOKEN_NAME),
        [word(EIP712_VERSION_SLOT)]: shortString("1"),
    };
    if (!params.premintTotal.isZero()) {
        // OZ Checkpoint: `votes` above the 32-bit `fromBlock`.
        tokenSlots[word(TOTAL_SUPPLY_CHECKPOINTS_SLOT)] = word(1);
        tokenSlots[
            ethers.utils.keccak256(word(TOTAL_SUPPLY_CHECKPOINTS_SLOT))
        ] = word(params.premintTotal.shl(32));
    }

    const initialized = (owner: string) => ({
        __paused: 1,
        _initialized: 1,
        _initializing: false,
        _owner: owner,
    });
    const implementation = { _initialized: 255 };

    const contracts: { [name: string]: any } = {
        BridgedTaikoTokenImpl: {
            address: addresses.BridgedTaikoTokenImpl,
            code: tokenCode,
            layout: "BridgedTaikoToken",
            variables: implementation,
        },
        BridgedTaikoToken: {
            address: addresses.BridgedTaikoToken,
            code: proxy.deployedBytecode.object,
            layout: "BridgedTaikoToken",
            variables: Object.assign(initialized(config.contractOwner), {
                _balances: balances,
                _totalSupply: params.premintTotal,
                _name: TOKEN_NAME,
                _symbol: TOKEN_SYMBOL,
            }),
            slots: tokenSlots,
        },
        EtnaStakingImpl: {
            address: addresses.EtnaStakingImpl,
            code: stakingCode,
            layout: "EtnaStaking",
            variables: implementation,
        },
        EtnaStaking: {
            address: addresses.EtnaStaking,
            code: proxy.deployedBytecode.object,
            layout: "EtnaStaking",
            variables: initialized(params.stakingOwner),
            slots: {
                [IMPLEMENTATION_SLOT]: addresses.EtnaStakingImpl,
                [MIN_STAKE_SLOT]: word(params.minStake),
            },
        },
    };

    for (const [contractName, contract] of Object.entries(contracts)) {
        console.log(`generating genesis.alloc for ${contractName}`);

        const storageLayout = await getStorageLayout(contract.layout);
        const storage: any = {};
        for (const slot of computeStorageSlots(
            storageLayout,
            contract.variables,
        )) {
            storage[slot.key] = slot.val;
        }
        for (const [key, val] of Object.entries(contract.slots ?? {})) {
            if (key in storage) {
                throw new Error(
                    `${contractName}: raw slot ${key} overlaps a variable`,
                );
            }
            storage[key] = val;
        }

        result.alloc[contract.address] = {
            contractName,
            storage,
            code: contract.code,
            balance: "0x0",
        };
        result.storageLayouts[contractName] = storageLayout;
    }

    console.log("generating genesis.alloc for HasClaim");

    const hasClaim = require(
        path.join(ARTIFACTS_PATH, "./HasClaim.yul/HasClaim.json"),
    );
    const hasClaimAddress = ethers.utils.getCreate2Address(
        DEPLOYMENT_PROXY,
        ethers.constants.HashZero,
        ethers.utils.keccak256(hasClaim.bytecode.object),
    );
    result.alloc[hasClaimAddress] = {
        contractName: "HasClaim",
        storage: {},
        code: hasClaim.deployedBytecode.object,
        balance: "0x0",
    };

    return result;
}

function patchImmutables(
    contractName: string,
    values: Array<{ id: number; value: any }>,
): string {
    const artifact = require(
        path.join(ARTIFACTS_PATH, `./${contractName}.sol/${contractName}.json`),
    );
    const { immutableReferences, linkReferences } = artifact.deployedBytecode;
    if (Object.keys(linkReferences ?? {}).length !== 0) {
        throw new Error(`${contractName} links a library`);
    }
    const expected = Object.keys(immutableReferences ?? {}).sort();
    const patched = values.map(({ id }) => `${id}`).sort();
    if (JSON.stringify(expected) !== JSON.stringify(patched)) {
        throw new Error(
            `${contractName} has immutables ${expected}, but the generator patches ${patched}`,
        );
    }
    return replaceImmutableValues(
        artifact,
        values.map(({ id, value }) => ({ id, value: word(value) })),
    ).deployedBytecode.object;
}

function checkTokenRawSlots(layout: any) {
    const slotsOf = (label: string) =>
        layout.storage
            .filter((entry: any) => entry.label === label)
            .map((entry: any) => Number(entry.slot));
    const [, eip712Name] = slotsOf("_name");
    if (
        eip712Name !== EIP712_NAME_SLOT ||
        `${slotsOf("_version")}` !== `${EIP712_VERSION_SLOT}` ||
        `${slotsOf("_totalSupplyCheckpoints")}` !==
            `${TOTAL_SUPPLY_CHECKPOINTS_SLOT}`
    ) {
        throw new Error(
            "BridgedTaikoToken's EIP-712 or checkpoint slots moved; update etna.ts",
        );
    }
}

function shortString(value: string): string {
    const bytes = ethers.utils.toUtf8Bytes(value);
    if (bytes.length > 31) throw new Error(`"${value}" is not a short string`);
    const slot = new Uint8Array(32);
    slot.set(bytes);
    slot[31] = bytes.length * 2;
    return ethers.utils.hexlify(slot);
}

function erc7201(namespace: string): ethers.BigNumber {
    const id = BigNumber.from(
        ethers.utils.keccak256(ethers.utils.toUtf8Bytes(namespace)),
    ).sub(1);
    return BigNumber.from(ethers.utils.keccak256(word(id)))
        .shr(8)
        .shl(8);
}

function word(value: any): string {
    return ethers.utils.hexZeroPad(BigNumber.from(value).toHexString(), 32);
}

function decimal(value: any, label: string): ethers.BigNumber {
    if (typeof value !== "string" || !/^(0|[1-9][0-9]*)$/.test(value)) {
        throw new Error(`genesis config: ${label} must be a decimal string`);
    }
    return BigNumber.from(value);
}

function inRange(
    value: ethers.BigNumber,
    label: string,
    min: ethers.BigNumberish,
    max: ethers.BigNumberish,
) {
    if (value.lt(min) || value.gt(max)) {
        throw new Error(
            `genesis config: ${label} ${value} is not in [${min}, ${max}]`,
        );
    }
}

function address(value: any, label: string): string {
    if (!ethers.utils.isAddress(value)) {
        throw new Error(
            `genesis config: ${label} must be an address; zero for none`,
        );
    }
    return ethers.utils.getAddress(value);
}

function nonZeroAddress(value: any, label: string): string {
    if (!ethers.utils.isAddress(value) || BigNumber.from(value).isZero()) {
        throw new Error(`genesis config: ${label} must be a non-zero address`);
    }
    return ethers.utils.getAddress(value);
}
