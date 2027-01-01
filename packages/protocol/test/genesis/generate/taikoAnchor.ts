import { Config, EtnaConfig, Result } from "./interface";
const path = require("path");
const { ethers } = require("ethers");
const { computeStorageSlots, getStorageLayout, word } = require("./utils");
const ARTIFACTS_PATH = path.join(__dirname, "../../../out/layer2");

const IMPLEMENTATION_SLOT =
    "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";

// deployTaikoAnchor generates a L2 genesis alloc of the TaikoAnchor contract.
export async function deployTaikoAnchor(
    config: Config,
    result: Result,
): Promise<Result> {
    const { contractOwner, l1ChainId, usesBeaconRoots, chainId, seedAccounts } =
        config;

    // An Etna network's L2 SignalService is the `EtnaSignalService`, which stores only state roots,
    // and its `usesBeaconRoots` immutable must be set: false keeps checkpoints as its only root
    // source, and a new Etna network needs true. The immutable is a bool, patched as a 32-byte
    // word 0 or 1, so anything but a boolean is refused. Any other network keeps the
    // `SignalService`, which has no such flag.
    if (config.etna !== undefined) {
        if (typeof usesBeaconRoots !== "boolean") {
            throw new Error(
                "genesis config: usesBeaconRoots must be a boolean",
            );
        }
    }

    const alloc: any = {};

    // Premint 999_999_800 ethers to the bridge, current Ethereum's supply is ~120.27M.
    let bridgeInitialEtherBalance = ethers.utils.parseEther(`${999_999_800}`);

    for (const seedAccount of seedAccounts) {
        const accountAddress = Object.keys(seedAccount)[0];
        const balance = ethers.utils.parseEther(
            `${Object.values(seedAccount)[0]}`,
        );

        console.log(`seedAccountAddress: ${accountAddress}`);
        console.log(`premintBalance: ${balance}`);

        alloc[accountAddress] = { balance: balance.toHexString() };

        bridgeInitialEtherBalance = bridgeInitialEtherBalance.sub(balance);
    }

    console.log({ bridgeInitialEtherBalance });
    console.log("\n");

    const contractConfigs: any = await generateContractConfigs(
        contractOwner,
        l1ChainId,
        usesBeaconRoots,
        chainId,
        config.contractAddresses,
        config.remoteSignalService,
        config.etna,
    );

    const storageLayouts: any = {};

    for (const contractName of Object.keys(contractConfigs)) {
        console.log(`generating genesis.alloc for ${contractName}`);

        const contractConfig = contractConfigs[contractName];

        alloc[contractConfig.address] = {
            contractName,
            storage: {},
            code: contractConfig.deployedBytecode,
        };

        // pre-mint ETHs for Bridge contract
        alloc[contractConfig.address].balance =
            contractName === "Bridge"
                ? bridgeInitialEtherBalance.toHexString()
                : "0x0";

        let storageLayoutName = contractName;
        if (!contractConfig.isProxy)
            storageLayoutName = `${contractName.replace("Impl", "")}`;

        storageLayoutName = contractName.includes("Resolver")
            ? "DefaultResolver"
            : storageLayoutName;

        storageLayoutName =
            storageLayoutName === "TaikoAnchor" ? "Anchor" : storageLayoutName;

        storageLayouts[contractName] =
            await getStorageLayout(storageLayoutName);
        // initialize contract variables, we only care about the variables
        // that need to be initialized with non-zero value.
        const slots = computeStorageSlots(
            storageLayouts[contractName],
            contractConfigs[contractName].variables,
        );

        for (const slot of slots) {
            alloc[contractConfig.address].storage[slot.key] = slot.val;
        }

        if (contractConfigs[contractName].slots) {
            for (const [slot, val] of Object.entries(
                contractConfigs[contractName].slots,
            )) {
                alloc[contractConfig.address].storage[slot] = val;
            }
        }
    }

    result.alloc = Object.assign(result.alloc, alloc);
    result.storageLayouts = Object.assign(
        result.storageLayouts,
        storageLayouts,
    );

    return result;
}

// generateContractConfigs returns all L2 contracts address, deployedBytecode,
// and initialized variables.
async function generateContractConfigs(
    contractOwner: string,
    l1ChainId: number,
    usesBeaconRoots: boolean | undefined,
    chainId: number,
    addressMap: any,
    remoteSignalService: string,
    etna: EtnaConfig | undefined,
): Promise<any> {
    const contractArtifacts: any = {
        // ============ Contracts ============
        // Shared Contracts
        BridgeImpl: require(
            path.join(ARTIFACTS_PATH, "./Bridge.sol/Bridge.json"),
        ),
        ERC20VaultImpl: require(
            path.join(ARTIFACTS_PATH, "./ERC20Vault.sol/ERC20Vault.json"),
        ),
        ERC721VaultImpl: require(
            path.join(ARTIFACTS_PATH, "./ERC721Vault.sol/ERC721Vault.json"),
        ),
        ERC1155VaultImpl: require(
            path.join(ARTIFACTS_PATH, "./ERC1155Vault.sol/ERC1155Vault.json"),
        ),
        SignalServiceImpl: require(
            path.join(
                ARTIFACTS_PATH,
                etna
                    ? "./EtnaSignalService.sol/EtnaSignalService.json"
                    : "./SignalService.sol/SignalService.json",
            ),
        ),
        SharedResolverImpl: require(
            path.join(
                ARTIFACTS_PATH,
                "./DefaultResolver.sol/DefaultResolver.json",
            ),
        ),
        // Bridged Token Contracts
        BridgedERC20Impl: require(
            path.join(ARTIFACTS_PATH, "./BridgedERC20.sol/BridgedERC20.json"),
        ),
        BridgedERC721Impl: require(
            path.join(ARTIFACTS_PATH, "./BridgedERC721.sol/BridgedERC721.json"),
        ),
        BridgedERC1155Impl: require(
            path.join(
                ARTIFACTS_PATH,
                "./BridgedERC1155.sol/BridgedERC1155.json",
            ),
        ),
        // Rollup Contracts
        TaikoAnchorImpl: require(
            path.join(ARTIFACTS_PATH, "./Anchor.sol/Anchor.json"),
        ),
        RollupResolverImpl: require(
            path.join(
                ARTIFACTS_PATH,
                "./DefaultResolver.sol/DefaultResolver.json",
            ),
        ),
    };

    const proxy = require(
        path.join(ARTIFACTS_PATH, "./ERC1967Proxy.sol/ERC1967Proxy.json"),
    );

    // Shared Contracts
    contractArtifacts.Bridge = proxy;
    contractArtifacts.ERC20Vault = proxy;
    contractArtifacts.ERC721Vault = proxy;
    contractArtifacts.ERC1155Vault = proxy;
    contractArtifacts.SignalService = proxy;
    contractArtifacts.SharedResolver = proxy;
    // Rollup Contracts
    contractArtifacts.TaikoAnchor = proxy;
    contractArtifacts.RollupResolver = proxy;

    for (const contractName of Object.keys(contractArtifacts)) {
        if (!ethers.utils.isAddress(addressMap?.[contractName])) {
            throw new Error(
                `genesis config: contractAddresses.${contractName} must be an address`,
            );
        }
    }

    const essentialContractReferencesMap: any = getImmutableReference(
        "EssentialContract",
        ["__resolver"],
    );
    const uupsImmutableReferencesMap: any = getImmutableReference(
        "UUPSUpgradeable",
        ["__self"],
    );
    const baseVaultReferencesMap: any = getImmutableReference("BaseVault", [
        "implementation",
    ]);
    const taikoAnchorReferencesMap: any = Object.assign(
        {},
        getImmutableReference("Anchor", ["checkpointStore", "l1ChainId"]),
    );
    const bridgeReferencesMap: any = getImmutableReference("Bridge", [
        "signalService",
    ]);
    const bridgedERC20ReferencesMap: any = getImmutableReference(
        "BridgedERC20",
        ["erc20Vault"],
    );
    const bridgedERC721ReferencesMap: any = getImmutableReference(
        "BridgedERC721",
        ["erc721Vault"],
    );
    const bridgedERC1155ReferencesMap: any = getImmutableReference(
        "BridgedERC1155",
        ["erc1155Vault"],
    );
    const signalServiceReferencesMap: any = getImmutableReference(
        "SignalService",
        ["_authorizedSyncer", "_remoteSignalService"],
    );
    // EtnaSignalService declares `usesBeaconRoots`; SignalService has no such immutable.
    const etnaSignalServiceImmutables: Array<[any, any]> = etna
        ? [
              [
                  getImmutableReference("EtnaSignalService", [
                      "usesBeaconRoots",
                  ]).usesBeaconRoots,
                  usesBeaconRoots ? 1 : 0,
              ],
          ]
        : [];

    // A predeploy's address and its code with the immutables patched, as [reference, value] pairs.
    const patched = (contractName: string, immutables: Array<[any, any]>) => ({
        address: addressMap[contractName],
        deployedBytecode: replaceImmutableValues(
            contractArtifacts[contractName],
            [
                [uupsImmutableReferencesMap.__self, addressMap[contractName]],
                ...immutables,
            ].map(([{ id }, value]) => ({ id, value: word(value) })),
        ).deployedBytecode.object,
    });
    const implementation = (
        contractName: string,
        immutables: Array<[any, any]> = [],
    ) => ({
        ...patched(contractName, immutables),
        variables: {
            _owner: contractOwner,
        },
    });
    const proxied = (contractName: string, variables: any = {}) => ({
        address: addressMap[contractName],
        deployedBytecode: proxy.deployedBytecode.object,
        variables: {
            // EssentialContract
            __reentry: 1, // _FALSE
            __paused: 1, // _FALSE
            // EssentialContract => UUPSUpgradeable => Initializable
            _initialized: 1,
            _initializing: false,
            // EssentialContract => Ownable2StepUpgradeable
            _owner: contractOwner,
            ...variables,
        },
        slots: {
            [IMPLEMENTATION_SLOT]: addressMap[`${contractName}Impl`],
        },
        isProxy: true,
    });
    const nameKey = (name: string) =>
        ethers.utils.hexlify(ethers.utils.toUtf8Bytes(name));
    const sharedResolver: [any, any] = [
        essentialContractReferencesMap.__resolver,
        addressMap.SharedResolver,
    ];

    return {
        // Shared Contracts
        SharedResolverImpl: implementation("SharedResolverImpl"),
        SharedResolver: proxied("SharedResolver", {
            __addresses: {
                [chainId]: {
                    [nameKey("bridge")]: addressMap.Bridge,
                    [nameKey("erc20_vault")]: addressMap.ERC20Vault,
                    [nameKey("erc721_vault")]: addressMap.ERC721Vault,
                    [nameKey("erc1155_vault")]: addressMap.ERC1155Vault,
                    [nameKey("signal_service")]: addressMap.SignalService,
                    [nameKey("taiko")]: addressMap.TaikoAnchor,
                },
            },
        }),
        BridgeImpl: implementation("BridgeImpl", [
            sharedResolver,
            [bridgeReferencesMap.signalService, addressMap.SignalService],
        ]),
        Bridge: proxied("Bridge"),
        ERC20VaultImpl: implementation("ERC20VaultImpl", [
            sharedResolver,
            [
                baseVaultReferencesMap.implementation,
                addressMap.BridgedERC20Impl,
            ],
        ]),
        ERC20Vault: proxied("ERC20Vault", {
            __paused: 2, // _TRUE
            // ERC20Vault: on a new Etna network, TAIKO from L1 bridges to the bridged TAIKO
            // predeploy, the staking token, instead of to a new BridgedERC20.
            ...(etna
                ? {
                      bridgedToCanonical: {
                          [addressMap.BridgedTaikoToken]: {
                              chainId: l1ChainId,
                              addr: etna.l1TaikoToken,
                              decimals: 18,
                              symbol: "TAIKO",
                              name: "Taiko Token",
                          },
                      },
                      canonicalToBridged: {
                          [l1ChainId]: {
                              [etna.l1TaikoToken]: addressMap.BridgedTaikoToken,
                          },
                      },
                  }
                : {}),
        }),
        ERC721VaultImpl: implementation("ERC721VaultImpl", [
            sharedResolver,
            [
                baseVaultReferencesMap.implementation,
                addressMap.BridgedERC721Impl,
            ],
        ]),
        ERC721Vault: proxied("ERC721Vault"),
        ERC1155VaultImpl: implementation("ERC1155VaultImpl", [
            sharedResolver,
            [
                baseVaultReferencesMap.implementation,
                addressMap.BridgedERC1155Impl,
            ],
        ]),
        ERC1155Vault: proxied("ERC1155Vault"),
        // The bridged token implementations have no owner.
        BridgedERC20: patched("BridgedERC20Impl", [
            [bridgedERC20ReferencesMap.erc20Vault, addressMap.ERC20Vault],
        ]),
        BridgedERC721: patched("BridgedERC721Impl", [
            [bridgedERC721ReferencesMap.erc721Vault, addressMap.ERC721Vault],
        ]),
        BridgedERC1155: patched("BridgedERC1155Impl", [
            [bridgedERC1155ReferencesMap.erc1155Vault, addressMap.ERC1155Vault],
        ]),
        SignalServiceImpl: implementation("SignalServiceImpl", [
            sharedResolver,
            [
                signalServiceReferencesMap._authorizedSyncer,
                addressMap.TaikoAnchor,
            ],
            [
                signalServiceReferencesMap._remoteSignalService,
                remoteSignalService,
            ],
            ...etnaSignalServiceImmutables,
        ]),
        SignalService: proxied("SignalService"),
        TaikoAnchorImpl: implementation("TaikoAnchorImpl", [
            [
                taikoAnchorReferencesMap.checkpointStore,
                addressMap.SignalService,
            ],
            [taikoAnchorReferencesMap.l1ChainId, l1ChainId],
        ]),
        TaikoAnchor: proxied("TaikoAnchor", {
            // TaikoAnchor - _blockState will be initialized by first anchor call
            _blockState: {
                anchorBlockNumber: 0,
                ancestorsHash: ethers.constants.HashZero,
            },
        }),
        RollupResolverImpl: implementation("RollupResolverImpl"),
        RollupResolver: proxied("RollupResolver", {
            __addresses: {
                [chainId]: {
                    [nameKey("taiko")]: addressMap.TaikoAnchor,
                    [nameKey("bridge")]: addressMap.Bridge,
                    [nameKey("signal_service")]: addressMap.SignalService,
                },
            },
        }),
        // No contract calls this account. The devnet genesis of taiko-client-rs holds it.
        LibNetwork: {
            address: ethers.utils.getCreate2Address(
                contractOwner,
                ethers.utils.id(`${chainId}LibNetwork`),
                ethers.utils.id(""),
            ),
            deployedBytecode: require(
                path.join(ARTIFACTS_PATH, "./LibNetwork.sol/LibNetwork.json"),
            ).deployedBytecode.object,
        },
    };
}

export function getImmutableReference(
    contractName: string,
    immutableValueNames: Array<string>,
) {
    const artifactPath = path.join(
        ARTIFACTS_PATH,
        `./${contractName}.sol/${contractName}.json`,
    );

    console.log(`Loading artifact from: ${artifactPath}`);
    const artifact = require(artifactPath);

    if (!artifact.ast?.nodes) {
        throw new Error(`No AST found in artifact for ${contractName}`);
    }

    const contract = artifact.ast.nodes.find(
        (node: any) =>
            node.nodeType === "ContractDefinition" &&
            node.name === contractName,
    );
    const references: any = {};
    for (const name of immutableValueNames) {
        const id = contract.nodes.find((node: any) => node.name === name)?.id;
        if (id === undefined) {
            throw new Error(
                `Could not find immutable reference for ${name} in ${contractName}`,
            );
        }
        references[name] = { id };
    }

    return references;
}

export function replaceImmutableValues(artifact: any, maps: Array<any>): any {
    for (let i = 0; i < maps.length; i++) {
        artifact = replaceImmutableValue(artifact, maps[i].id, maps[i].value);
    }

    return artifact;
}

function replaceImmutableValue(artifact: any, id: any, value: string): any {
    const offsets = artifact.deployedBytecode.immutableReferences[`${id}`];

    let deployedBytecodeWithoutPrefix =
        artifact.deployedBytecode.object.substring(2);
    if (value.startsWith("0x")) value = value.substring(2);

    for (const { start, length } of offsets) {
        const prefix = deployedBytecodeWithoutPrefix.substring(0, start * 2);
        const suffix = deployedBytecodeWithoutPrefix.substring(
            start * 2 + length * 2,
        );
        deployedBytecodeWithoutPrefix = `${prefix}${value}${suffix}`;
    }

    artifact.deployedBytecode.object = `0x${deployedBytecodeWithoutPrefix}`;
    return artifact;
}
