// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029Harness } from "./Proposal0029Harness.sol";
import {
    Proposal0030AHarness,
    Proposal0030BHarness,
    Proposal0030CHarness,
    Proposal0030HarnessBase
} from "./Proposal0030Harness.sol";
import { IERC1967 } from "@openzeppelin/contracts/interfaces/IERC1967.sol";
import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Test } from "forge-std/src/Test.sol";
import { Vm, VmSafe } from "forge-std/src/Vm.sol";
import { console2 } from "forge-std/src/console2.sol";
import {
    DeployProposal0030ForwardersL1
} from "script/layer1/mainnet/DeployProposal0030ForwardersL1.s.sol";
import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { Proposal0030Base } from "script/layer1/proposals/Proposal0030Base.sol";
import { Proposal0030Tokens as Tokens } from "script/layer1/proposals/Proposal0030Tokens.sol";
import {
    DeployProposal0030ForwardersL2
} from "script/layer2/mainnet/DeployProposal0030ForwardersL2.s.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { Bridge } from "src/shared/bridge/Bridge.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { ISignalService } from "src/shared/signal/ISignalService.sol";
import { BaseNFTVault } from "src/shared/vault/BaseNFTVault.sol";
import { BaseVault } from "src/shared/vault/BaseVault.sol";
import { BridgedERC1155 } from "src/shared/vault/BridgedERC1155.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedERC721 } from "src/shared/vault/BridgedERC721.sol";
import { BridgedTokenBase } from "src/shared/vault/BridgedTokenBase.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";
import { ERC1155Vault } from "src/shared/vault/ERC1155Vault.sol";
import { ERC20Vault } from "src/shared/vault/ERC20Vault.sol";
import { ERC721Vault } from "src/shared/vault/ERC721Vault.sol";

/// @dev Answered only by the marked implementations below.
interface IProposal0030Marked {
    function proposal0030Marker() external view returns (uint256);
}

/// @dev A later `BridgedERC20V2`: same storage, one more function. Its answer is chosen at
/// deployment, so that a test can tell two of them apart.
contract Proposal0030MarkedERC20 is BridgedERC20V2, IProposal0030Marked {
    uint256 public immutable override proposal0030Marker;

    constructor(address _erc20Vault, uint256 _marker) BridgedERC20V2(_erc20Vault) {
        proposal0030Marker = _marker;
    }
}

    /// @dev The ERC721 counterpart of `Proposal0030MarkedERC20`.
    contract Proposal0030MarkedERC721 is BridgedERC721, IProposal0030Marked {
        uint256 public immutable override proposal0030Marker;

        constructor(address _erc721Vault, uint256 _marker) BridgedERC721(_erc721Vault) {
            proposal0030Marker = _marker;
        }
    }

        /// @dev The ERC1155 counterpart of `Proposal0030MarkedERC20`.
        contract Proposal0030MarkedERC1155 is BridgedERC1155, IProposal0030Marked {
            uint256 public immutable override proposal0030Marker;

            constructor(address _erc1155Vault, uint256 _marker) BridgedERC1155(_erc1155Vault) {
                proposal0030Marker = _marker;
            }
        }

            /// @dev Measures the gas of calls from inside one transaction. The gas tests run with
            /// `isolate = true`, where every call the test contract makes is a transaction of its own, so
            /// nothing the test did earlier is warm when a measurement starts.
            contract Proposal0030GasMeter {
                Vm private constant _VM = Vm(
                    address(uint160(uint256(keccak256("hevm cheat code"))))
                );

                /// @dev Written by every function, so that none of them can be called statically: forge
                /// isolates calls, not static calls.
                uint256 public measurements;

                error NotAContract(address account);

                /// @notice Calls `_target` with `_data` as `_sender` and returns the gas the call used.
                /// Reverts as the call does.
                /// @param _warm Contracts the rehearsed transaction has touched before it makes this call.
                function measure(
                    address _sender,
                    address _target,
                    bytes calldata _data,
                    address[] calldata _warm
                )
                    external
                    returns (uint256 used_)
                {
                    ++measurements;
                    for (uint256 i; i < _warm.length; ++i) {
                        // Reading the code size warms the account. The branch keeps the read from being
                        // optimized away.
                        if (_warm[i].code.length == 0) revert NotAContract(_warm[i]);
                    }
                    return _measure(_sender, _target, _data);
                }

                /// @notice As `measure`, twice in a row: the second call finds warm whatever the first
                /// touched.
                function measureTwice(
                    address _sender,
                    address _target,
                    bytes calldata _data,
                    address[] calldata _warm
                )
                    external
                    returns (uint256 first_, uint256 second_)
                {
                    ++measurements;
                    for (uint256 i; i < _warm.length; ++i) {
                        if (_warm[i].code.length == 0) revert NotAContract(_warm[i]);
                    }
                    first_ = _measure(_sender, _target, _data);
                    second_ = _measure(_sender, _target, _data);
                }

                /// @notice The gas of the first read of `_account`'s code size in this transaction: 2,600
                /// (EIP-2929) plus a few opcodes if nothing has touched the account, 100 if something has.
                function accountAccessGas(address _account) external returns (uint256 used_) {
                    uint256 gasBefore = gasleft();
                    uint256 size = _account.code.length;
                    used_ = gasBefore - gasleft();
                    measurements += size == 0 ? 1 : 2;
                }

                function _measure(
                    address _sender,
                    address _target,
                    bytes memory _data
                )
                    private
                    returns (uint256 used_)
                {
                    _VM.prank(_sender);
                    bool ok;
                    uint256 gasBefore = gasleft();
                    assembly {
                        ok := call(gas(), _target, 0, add(_data, 0x20), mload(_data), 0, 0)
                    }
                    used_ = gasBefore - gasleft();
                    if (!ok) {
                        assembly {
                            returndatacopy(0, 0, returndatasize())
                            revert(0, returndatasize())
                        }
                    }
                }
            }

            /// @notice What every Proposal0030 fork test shares: fork selection, the Proposal0029
            /// prerequisite, the forwarders, delivery of a batch through the real controllers and bridge,
            /// token state snapshots and the analysis of a batch's recorded storage accesses.
            /// `Proposal0030Fork.t.sol` holds the scenarios.
            /// @custom:security-contact security@taiko.xyz
            abstract contract Proposal0030ForkBase is Test {
                enum Kind {
                    ERC20,
                    ERC721,
                    ERC1155
                }

                /// @dev One chain as the rehearsal sees it. Arrays are ordered ERC20, ERC721, ERC1155, the
                /// order of `Kind`.
                struct Network {
                    string name;
                    bool isL1;
                    uint64 peerChainId;
                    // Owner of the vaults and of every listed proxy; executes the batches.
                    address controller;
                    address bridge;
                    address[3] vaults;
                    address[3] peerVaults;
                }

                /// @dev One listed proxy and how its batch moves it: `init2` marks the version-1 ERC20s, which
                /// go through `upgradeToAndCall(forwarder, init2())`.
                struct Proxy {
                    address addr;
                    Kind kind;
                    bool init2;
                }

                /// @dev Live values read before a batch executes, compared against afterwards.
                struct TokenState {
                    address implementation;
                    address owner;
                    bool paused;
                    address srcToken;
                    uint256 srcChainId;
                    string name;
                    string symbol;
                    uint8 decimals;
                    uint256 totalSupply;
                    address migratingAddress;
                    bool migratingInbound;
                    uint8 initVersion;
                }

                /// @dev One storage slot whose value after a recorded call differs from before it.
                struct SlotChange {
                    address account;
                    bytes32 slot;
                    bytes32 valueBefore;
                    bytes32 valueAfter;
                }

                /// @dev What one relayed `processMessage` did.
                struct Delivery {
                    bytes32 msgHash;
                    IBridge.Status status;
                    IBridge.StatusReason reason;
                    uint256 gasUsed;
                    Vm.AccountAccess[] accesses;
                }

                /// @dev OpenZeppelin `Initializable`.
                event Initialized(uint8 version);

                bytes32 internal constant _IMPL_SLOT =
                    0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
                bytes32 internal constant _BEACON_SLOT =
                    0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;
                uint256 internal constant _TX_GAS_CAP = 16_777_216; // EIP-7825

                // Storage slots of every bridged token (`Bridged*_Layout.sol`). The forwarder reads the
                // owner from slot 51.
                uint256 internal constant _SLOT_INITIALIZED = 0;
                uint256 internal constant _SLOT_OWNER = 51;
                uint256 internal constant _SLOT_PENDING_OWNER = 101;
                // Storage slots of `BridgedERC20V2` (`BridgedERC20V2_Layout.sol`): the ERC20 name, and the
                // EIP-712 name and version `init2()` writes.
                uint256 internal constant _SLOT_ERC20_NAME = 254;
                uint256 internal constant _SLOT_EIP712_NAME = 353;
                uint256 internal constant _SLOT_EIP712_VERSION = 354;
                // The string "1" as Solidity stores a short string: the bytes, then twice the length.
                bytes32 internal constant _STORED_VERSION_1 =
                    0x3100000000000000000000000000000000000000000000000000000000000002;

                // For how long the tests of one run keep forking the block the first of them took. Ethereum
                // endpoints without archive state serve about 128 blocks, some 25 minutes.
                uint256 internal constant _FORK_REUSE_MS = 8 minutes * 1000;

                bytes32 internal constant _PERMIT_TYPEHASH = keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                );
                bytes32 internal constant _EIP712_DOMAIN_TYPEHASH = keccak256(
                    "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                );

                uint256 internal constant _PERMIT_VALUE = 7;
                address internal constant _STRANGER = address(0xBEEF);
                // Ids for the rehearsed L1 to L2 messages, far above the live bridge's counter.
                uint64 internal constant _MESSAGE_ID = 9_300_000;

                // Scratch space of `_netStorageChanges`, keyed by (run, account, slot).
                mapping(bytes32 key => bytes32 value) private _firstValue;
                mapping(bytes32 key => uint256 state) private _slotState;
                uint256 private _diffRun;

                // ---------------------------------------------------------------
                // Forks and chains
                // ---------------------------------------------------------------

                /// @dev Forks Ethereum at the latest block, or skips the test when no endpoint is configured.
                function _selectL1() internal returns (bool forked_) {
                    return _select("L1_FORK_URL", 1);
                }

                /// @dev Forks Taiko at the latest block, or skips the test when no endpoint is configured.
                function _selectL2() internal returns (bool forked_) {
                    return _select("L2_FORK_URL", 167_000);
                }

                function _l1() internal pure returns (Network memory) {
                    return Network({
                        name: "Ethereum",
                        isL1: true,
                        peerChainId: 167_000,
                        controller: L1.DAO_CONTROLLER,
                        bridge: L1.BRIDGE,
                        vaults: [L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT],
                        peerVaults: [L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT]
                    });
                }

                function _l2() internal pure returns (Network memory) {
                    return Network({
                        name: "Taiko",
                        isL1: false,
                        peerChainId: 1,
                        controller: L2.DELEGATE_CONTROLLER,
                        bridge: L2.BRIDGE,
                        vaults: [L2.ERC20_VAULT, L2.ERC721_VAULT, L2.ERC1155_VAULT],
                        peerVaults: [L1.ERC20_VAULT, L1.ERC721_VAULT, L1.ERC1155_VAULT]
                    });
                }

                // ---------------------------------------------------------------
                // The listed proxies, per batch
                // ---------------------------------------------------------------

                /// @dev The 22 proxies part A's Ethereum batch moves, in the order of `Proposal0030Tokens`.
                function _l1Proxies() internal pure returns (Proxy[] memory proxies_) {
                    proxies_ = _append(proxies_, Tokens.l1Erc20V1(), Kind.ERC20, true);
                    proxies_ = _append(proxies_, Tokens.l1Erc20V2(), Kind.ERC20, false);
                    proxies_ = _append(proxies_, Tokens.l1Erc721(), Kind.ERC721, false);
                }

                /// @dev The proxies one part's Taiko batch moves: part 0 (A) the 19 ERC1155, part 1 (B) the
                /// 32 ERC20, part 2 (C) the 61 ERC721.
                function _l2Proxies(uint256 _part) internal pure returns (Proxy[] memory proxies_) {
                    if (_part == 0) return _append(
                        proxies_, Tokens.l2Erc1155(), Kind.ERC1155, false
                    );
                    if (_part == 1) {
                        proxies_ = _append(proxies_, Tokens.l2Erc20V1(), Kind.ERC20, true);
                        return _append(proxies_, Tokens.l2Erc20V2(), Kind.ERC20, false);
                    }
                    return _append(proxies_, Tokens.l2Erc721(), Kind.ERC721, false);
                }

                /// @dev The Taiko part (0 A, 1 B, 2 C) that moves the tokens of one standard.
                function _l2PartOf(Kind _kind) internal pure returns (uint256) {
                    if (_kind == Kind.ERC1155) return 0;
                    return _kind == Kind.ERC20 ? 1 : 2;
                }

                function _partName(uint256 _part) internal pure returns (string memory) {
                    if (_part == 0) return "A";
                    return _part == 1 ? "B" : "C";
                }

                /// @dev The proxies of `_proxies` that are of one standard.
                function _ofKind(
                    Proxy[] memory _proxies,
                    Kind _kind
                )
                    internal
                    pure
                    returns (Proxy[] memory filtered_)
                {
                    filtered_ = new Proxy[](_proxies.length);
                    uint256 n;
                    for (uint256 i; i < _proxies.length; ++i) {
                        if (_proxies[i].kind == _kind) filtered_[n++] = _proxies[i];
                    }
                    assembly {
                        mstore(filtered_, n)
                    }
                }

                // ---------------------------------------------------------------
                // Prerequisite: Proposal0029
                // ---------------------------------------------------------------

                /// @dev Whether the chain's vaults are beacons, which Proposal0029 makes them.
                function _proposal0029Executed(Network memory _c)
                    internal
                    view
                    returns (bool executed_)
                {
                    uint256 beacons;
                    for (uint256 k; k < 3; ++k) {
                        (bool answers,) = _beaconImplementation(_c.vaults[k]);
                        if (answers) ++beacons;
                    }
                    assertTrue(
                        beacons == 0 || beacons == 3, "some vaults are beacons and some are not"
                    );
                    return beacons == 3;
                }

                /// @dev Brings the fork to the state Proposal0030 requires. Where Proposal0029 has executed,
                /// the live vaults are used. Where it has not, its own batch is executed first, through the
                /// controller that will execute it.
                /// @return applied_ True if this call executed Proposal0029.
                function _ensureProposal0029(Network memory _c) internal returns (bool applied_) {
                    if (_proposal0029Executed(_c)) {
                        console2.log(
                            string.concat(
                                _c.name,
                                ": Proposal0029 has executed; rehearsing on the live vaults"
                            )
                        );
                    } else {
                        _executeProposal0029(_c);
                        applied_ = true;
                        console2.log(
                            string.concat(
                                _c.name,
                                ": Proposal0029 has not executed; executed its batch on the fork"
                            )
                        );
                    }
                    _assertVaultsAreBeacons(_c, applied_);
                }

                /// @dev Executes Proposal0029's actions for this chain: on Ethereum as the DAO through the
                /// DAO controller, on Taiko as a relayed L1 message through the bridge and the
                /// DelegateController.
                function _executeProposal0029(Network memory _c) internal {
                    Proposal0029Harness proposal = new Proposal0029Harness();
                    if (_c.isL1) {
                        MainnetDAOController controller =
                            MainnetDAOController(payable(L1.DAO_CONTROLLER));
                        assertEq(
                            controller.owner(), L1.DAO, "the DAO does not own the DAO controller"
                        );
                        bytes memory batch = abi.encode(proposal.l1Actions());
                        vm.prank(L1.DAO);
                        controller.execute(batch);
                        return;
                    }

                    (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
                        proposal.l2Actions();
                    IBridge.Message memory message;
                    message.id = _MESSAGE_ID - 1;
                    message.from = L1.DAO_CONTROLLER;
                    message.srcChainId = 1;
                    message.srcOwner = L1.DAO_CONTROLLER;
                    message.destOwner = L2.PERMISSIONLESS_EXECUTOR;
                    message.destChainId = 167_000;
                    message.gasLimit = gasLimit;
                    message.to = L2.DELEGATE_CONTROLLER;
                    message.data = abi.encodeCall(
                        IMessageInvocable.onMessageInvocation,
                        (abi.encodePacked(executionId, abi.encode(actions)))
                    );
                    Delivery memory delivery = _relay(message, false);
                    assertEq(
                        uint8(delivery.status),
                        uint8(IBridge.Status.DONE),
                        "Proposal0029's L2 batch failed"
                    );
                }

                /// @dev Every vault names a deployed token implementation built for that vault: Proposal0029's
                /// when this test executed Proposal0029.
                function _assertVaultsAreBeacons(
                    Network memory _c,
                    bool _applied
                )
                    internal
                {
                    Proposal0029Harness proposal = new Proposal0029Harness();
                    Proposal0029.VaultImplementations memory impls =
                        _c.isL1 ? proposal.configuredL1() : proposal.configuredL2();
                    address[3] memory configured =
                        [impls.bridgedERC20, impls.bridgedERC721, impls.bridgedERC1155];
                    string[3] memory kinds = ["ERC20Vault", "ERC721Vault", "ERC1155Vault"];

                    for (uint256 k; k < 3; ++k) {
                        string memory id = string.concat(_c.name, " ", kinds[k]);
                        (bool answers, address impl) = _beaconImplementation(_c.vaults[k]);
                        assertTrue(answers, string.concat(id, ": does not answer implementation()"));
                        assertGt(
                            impl.code.length,
                            0,
                            string.concat(id, ": names an address without code")
                        );
                        if (_applied) {
                            assertEq(
                                impl, configured[k], string.concat(id, ": not Proposal0029's token")
                            );
                        } else if (impl != configured[k]) {
                            console2.log(
                                string.concat(id, " names a later implementation than 0029's:"),
                                impl
                            );
                        }
                        assertEq(
                            _vaultOf(impl, Kind(k)),
                            _c.vaults[k],
                            string.concat(id, ": names an implementation built for another vault")
                        );
                    }
                }

                /// @dev What `_vault.implementation()` answers, if it answers.
                function _beaconImplementation(address _vault)
                    internal
                    view
                    returns (bool answers_, address impl_)
                {
                    (bool ok, bytes memory ret) =
                        _vault.staticcall(abi.encodeCall(IBeacon.implementation, ()));
                    if (!ok || ret.length != 32) return (false, address(0));
                    return (true, abi.decode(ret, (address)));
                }

                /// @dev The vault a bridged-token implementation, or a token running it, was built for.
                function _vaultOf(address _token, Kind _kind) internal view returns (address) {
                    if (_kind == Kind.ERC20) return BridgedERC20V2(_token).erc20Vault();
                    if (_kind == Kind.ERC721) return BridgedERC721(_token).erc721Vault();
                    return BridgedERC1155(_token).erc1155Vault();
                }

                // ---------------------------------------------------------------
                // Forwarders
                // ---------------------------------------------------------------

                /// @dev The chain's three forwarders: the `BRIDGED_*_FORWARDER_*` constants once they are
                /// recorded, otherwise deployed on the fork by the deploy script. Either way each must follow
                /// the vault of its chain and standard.
                function _forwarders(Network memory _c)
                    internal
                    returns (address[3] memory forwarders_)
                {
                    Proposal0030HarnessBase harness = new Proposal0030AHarness();
                    forwarders_ =
                        _byKind(
                        _c.isL1 ? harness.exposedL1Forwarders() : harness.exposedL2Forwarders()
                    );
                    uint256 recorded;
                    for (uint256 k; k < 3; ++k) {
                        if (forwarders_[k] != address(0)) ++recorded;
                    }

                    if (recorded == 0) {
                        forwarders_ = _deployForwarders(_c);
                        console2.log(
                            string.concat(
                                _c.name, ": forwarders deployed on the fork by the script"
                            )
                        );
                    } else {
                        assertEq(recorded, 3, "only some forwarder constants are set");
                        console2.log(
                            string.concat(_c.name, ": using the recorded forwarder constants")
                        );
                    }
                    _assertForwarders(_c, forwarders_);
                }

                /// @dev Runs the script that will deploy the chain's forwarders.
                function _deployForwarders(Network memory _c) internal returns (address[3] memory) {
                    return _byKind(
                        _c.isL1
                            ? new DeployProposal0030ForwardersL1().run()
                            : new DeployProposal0030ForwardersL2().run()
                    );
                }

                /// @dev A forwarder recorded under the wrong standard would run its tokens on another
                /// standard's implementation, so each one's vault is checked, with the UUPS answer the legacy
                /// implementations require before they accept it.
                function _assertForwarders(
                    Network memory _c,
                    address[3] memory _forwarders_
                )
                    internal
                {
                    for (uint256 k; k < 3; ++k) {
                        string memory id =
                            string.concat(_c.name, " forwarder ", vm.toString(_forwarders_[k]));
                        BridgedTokenForwarder forwarder = BridgedTokenForwarder(
                            payable(_forwarders_[k])
                        );
                        assertGt(address(forwarder).code.length, 0, string.concat(id, ": no code"));
                        assertEq(
                            forwarder.beacon(),
                            _c.vaults[k],
                            string.concat(id, ": follows another vault")
                        );
                        assertEq(
                            forwarder.proxiableUUID(),
                            _IMPL_SLOT,
                            string.concat(id, ": proxiableUUID")
                        );
                        for (uint256 j = k + 1; j < 3; ++j) {
                            assertTrue(
                                _forwarders_[k] != _forwarders_[j],
                                string.concat(id, ": used twice")
                            );
                        }

                        // Called directly it would run token logic on its own storage; it refuses.
                        vm.expectRevert(BridgedTokenForwarder.BTF_NOT_DELEGATED.selector);
                        EssentialContract(address(forwarder)).owner();

                        // The guard every batch starts with refuses the vaults of the other standards.
                        for (uint256 j; j < 3; ++j) {
                            if (j == k) continue;
                            vm.expectRevert(BridgedTokenForwarder.BTF_BEACON_MISMATCH.selector);
                            forwarder.checkBeacon(_c.vaults[j]);
                        }
                    }
                }

                function _byKind(Proposal0030Base.Forwarders memory _forwarders_)
                    internal
                    pure
                    returns (address[3] memory)
                {
                    return [_forwarders_.erc20, _forwarders_.erc721, _forwarders_.erc1155];
                }

                function _asStruct(address[3] memory _forwarders_)
                    internal
                    pure
                    returns (Proposal0030Base.Forwarders memory)
                {
                    return Proposal0030Base.Forwarders({
                        erc20: _forwarders_[0], erc721: _forwarders_[1], erc1155: _forwarders_[2]
                    });
                }

                // ---------------------------------------------------------------
                // Building and delivering the batches
                // ---------------------------------------------------------------

                function _harness(uint256 _part) internal returns (Proposal0030HarnessBase) {
                    if (_part == 0) return new Proposal0030AHarness();
                    if (_part == 1) return new Proposal0030BHarness();
                    return new Proposal0030CHarness();
                }

                /// @dev Everything the DAO controller executes for part A: the Ethereum batch and the
                /// `sendMessage` carrying the Taiko batch. On an Ethereum fork the Taiko forwarders are only
                /// encoded into that message: the recorded constants, or stand-ins while they are placeholders.
                function _l1PartAActions(address[3] memory _forwarders_)
                    internal
                    returns (Controller.Action[] memory)
                {
                    Proposal0030HarnessBase harness = _harness(0);
                    return harness.exposedBuildAllActions(
                        _asStruct(_forwarders_), _l2ForwardersToEncode()
                    );
                }

                /// @dev The Taiko forwarders an Ethereum fork encodes into part A's message.
                function _l2ForwardersToEncode()
                    internal
                    returns (Proposal0030Base.Forwarders memory l2_)
                {
                    l2_ = _harness(0).exposedL2Forwarders();
                    if (l2_.erc20 == address(0)) l2_.erc20 = address(0x20);
                    if (l2_.erc721 == address(0)) l2_.erc721 = address(0x721);
                    if (l2_.erc1155 == address(0)) l2_.erc1155 = address(0x1155);
                }

                /// @dev Executes a batch as the DAO does, through the DAO controller, recording every account
                /// and storage access it makes.
                function _executeAsDao(Controller.Action[] memory _actions)
                    internal
                    returns (Vm.AccountAccess[] memory accesses_)
                {
                    bytes memory batch = abi.encode(_actions);
                    vm.startStateDiffRecording();
                    vm.prank(L1.DAO);
                    MainnetDAOController(payable(L1.DAO_CONTROLLER)).execute(batch);
                    accesses_ = vm.stopAndReturnStateDiff();
                }

                /// @dev As `_executeAsDao`, for a batch that is expected to fail: returns what the DAO
                /// controller reverted with instead of reverting.
                function _tryExecuteAsDao(Controller.Action[] memory _actions)
                    internal
                    returns (bool ok_, bytes memory ret_, Vm.AccountAccess[] memory accesses_)
                {
                    bytes memory call = abi.encodeCall(
                        MainnetDAOController.execute, (abi.encode(_actions))
                    );
                    vm.startStateDiffRecording();
                    vm.prank(L1.DAO);
                    (ok_, ret_) = L1.DAO_CONTROLLER.call(call);
                    accesses_ = vm.stopAndReturnStateDiff();
                }

                /// @dev Calls the DelegateController the way the Taiko bridge does while it invokes
                /// `_message`, without the bridge around it: the bridge reports a failed invocation as a
                /// status, and this returns what the DelegateController reverted with. The bridge context
                /// the DelegateController reads back is mocked.
                function _tryInvokeAsBridge(IBridge.Message memory _message)
                    internal
                    returns (bool ok_, bytes memory ret_, Vm.AccountAccess[] memory accesses_)
                {
                    vm.mockCall(
                        L2.BRIDGE,
                        abi.encodeCall(IBridge.context, ()),
                        abi.encode(
                            IBridge.Context(
                                keccak256("Proposal0030"), _message.from, _message.srcChainId
                            )
                        )
                    );
                    vm.startStateDiffRecording();
                    vm.prank(L2.BRIDGE);
                    (ok_, ret_) = _message.to.call(_message.data);
                    accesses_ = vm.stopAndReturnStateDiff();
                    vm.clearMockedCalls();
                }

                /// @dev The message a part's `sendMessage` action sends, as the Taiko bridge receives it.
                function _l2Message(
                    uint256 _part,
                    address[3] memory _forwarders_
                )
                    internal
                    returns (IBridge.Message memory message_)
                {
                    message_ = _harness(_part).exposedBuildL2Message(_asStruct(_forwarders_));
                    message_.id = _MESSAGE_ID + uint64(_part);
                    message_.from = L1.DAO_CONTROLLER;
                    message_.srcChainId = 1;
                }

                /// @dev Delivers a message on Taiko as a relayer: `processMessage` from an address other than
                /// `destOwner`, so the invocation receives exactly `gasLimit - getMessageMinGasLimit`. Only
                /// the signal proof is mocked, since a valid proof cannot be synthesised against a fork. A
                /// failed invocation leaves the message RETRIABLE without reverting, so callers assert the
                /// status.
                /// @param _record Whether to record the account and storage accesses of `processMessage`.
                function _relay(
                    IBridge.Message memory _message,
                    bool _record
                )
                    internal
                    returns (Delivery memory delivery_)
                {
                    address[3] memory none;
                    return _relay(_message, _record, new Proxy[](0), none);
                }

                /// @dev As `_relay`, and requires `processMessage` to emit the upgrade events of `_upgraded`,
                /// in order.
                function _relay(
                    IBridge.Message memory _message,
                    bool _record,
                    Proxy[] memory _upgraded,
                    address[3] memory _forwarders_
                )
                    internal
                    returns (Delivery memory delivery_)
                {
                    Bridge bridge = Bridge(payable(L2.BRIDGE));
                    delivery_.msgHash = bridge.hashMessage(_message);
                    _mockSignalProof(delivery_.msgHash);

                    // Expected events are matched against the next call, so they are queued last.
                    _expectUpgradeEvents(_upgraded, _forwarders_);
                    if (_record) vm.startStateDiffRecording();
                    vm.prank(_STRANGER);
                    uint256 gasBefore = gasleft();
                    (delivery_.status, delivery_.reason) = bridge.processMessage(_message, "");
                    delivery_.gasUsed = gasBefore - gasleft();
                    if (_record) delivery_.accesses = vm.stopAndReturnStateDiff();

                    vm.clearMockedCalls();
                    assertEq(
                        uint8(bridge.messageStatus(delivery_.msgHash)),
                        uint8(delivery_.status),
                        "the bridge did not record the returned status"
                    );
                }

                /// @dev Relays one part's Taiko batch and requires it to have executed, emitting the upgrade
                /// events of every proxy of the part.
                function _relayPart(
                    uint256 _part,
                    address[3] memory _forwarders_,
                    bool _record
                )
                    internal
                    returns (Delivery memory delivery_)
                {
                    delivery_ = _relay(
                        _l2Message(_part, _forwarders_), _record, _l2Proxies(_part), _forwarders_
                    );
                    assertEq(
                        uint8(delivery_.status), uint8(IBridge.Status.DONE), "message not DONE"
                    );
                    assertEq(
                        uint8(delivery_.reason),
                        uint8(IBridge.StatusReason.INVOCATION_OK),
                        "invocation failed"
                    );
                    assertLt(
                        delivery_.gasUsed,
                        _TX_GAS_CAP / 2,
                        "processMessage too close to the EIP-7825 cap"
                    );
                }

                /// @dev Makes the signal service accept any proof for `_msgHash` while still rejecting the
                /// zero app, as the deployed and the latest bridge both require.
                function _mockSignalProof(bytes32 _msgHash) internal {
                    address signalService = L2.SIGNAL_SERVICE;
                    vm.mockCall(
                        signalService,
                        abi.encodeWithSelector(ISignalService.proveSignalReceived.selector),
                        abi.encode(uint256(0))
                    );
                    vm.mockCall(
                        signalService,
                        abi.encodeWithSelector(ISignalService.verifySignalReceived.selector),
                        ""
                    );
                    vm.mockCallRevert(
                        signalService,
                        abi.encodeCall(
                            ISignalService.verifySignalReceived, (1, address(0), _msgHash, "")
                        ),
                        ""
                    );
                }

                /// @dev Queues, in batch order, the events every proxy emits when its batch moves it:
                /// `Upgraded(forwarder)`, then `Initialized(2)` from the version-1 ERC20s.
                function _expectUpgradeEvents(
                    Proxy[] memory _proxies,
                    address[3] memory _forwarders_
                )
                    internal
                {
                    for (uint256 i; i < _proxies.length; ++i) {
                        vm.expectEmit(_proxies[i].addr);
                        emit IERC1967.Upgraded(_forwarders_[uint256(_proxies[i].kind)]);
                        if (_proxies[i].init2) {
                            vm.expectEmit(_proxies[i].addr);
                            emit Initialized(2);
                        }
                    }
                }

                /// @dev Delivers an inbound transfer of `_canonical`, a token of the peer chain, to the vault,
                /// which mints the bridged token and deploys it first if this is the canonical token's first
                /// transfer. The transfer starts at the vault with an accepted bridge context.
                /// @param _id The token id (NFTs); ERC20 has none.
                /// @param _amount The amount (ERC20, ERC1155); an ERC721 transfer moves one token.
                /// @return bridged_ The bridged token the vault holds for `_canonical`.
                function _bridgeIn(
                    Network memory _c,
                    Kind _kind,
                    address _canonical,
                    address _to,
                    uint256 _id,
                    uint256 _amount
                )
                    internal
                    returns (address bridged_)
                {
                    address vault = _c.vaults[uint256(_kind)];
                    bytes memory payload;
                    if (_kind == Kind.ERC20) {
                        ERC20Vault.CanonicalERC20 memory erc20 = ERC20Vault.CanonicalERC20(
                            _c.peerChainId, _canonical, 6, "P30", "Proposal0030 Rehearsal"
                        );
                        payload = abi.encode(erc20, _to, _to, _amount);
                    } else {
                        BaseNFTVault.CanonicalNFT memory nft = BaseNFTVault.CanonicalNFT(
                            _c.peerChainId, _canonical, "P30", "Proposal0030 Rehearsal"
                        );
                        payload = _kind == Kind.ERC721
                            ? abi.encode(nft, _to, _to, _one(_id))
                            : abi.encode(nft, _to, _to, _one(_id), _one(_amount));
                    }

                    vm.mockCall(
                        _c.bridge,
                        abi.encodeCall(IBridge.context, ()),
                        abi.encode(
                            IBridge.Context(
                                keccak256("Proposal0030 rehearsal"),
                                _c.peerVaults[uint256(_kind)],
                                _c.peerChainId
                            )
                        )
                    );
                    vm.prank(_c.bridge);
                    IMessageInvocable(vault).onMessageInvocation(payload);
                    vm.clearMockedCalls();

                    return _kind == Kind.ERC20
                        ? ERC20Vault(vault).canonicalToBridged(_c.peerChainId, _canonical)
                        : BaseNFTVault(vault).canonicalToBridged(_c.peerChainId, _canonical);
                }

                /// @dev A vault implementation built from this tree that names `_tokenImpl`, with the resolver
                /// and, for the ERC20Vault, the quota manager of the live vault.
                function _deployVaultImplementation(
                    Network memory _c,
                    Kind _kind,
                    address _tokenImpl
                )
                    internal
                    returns (address)
                {
                    address vault = _c.vaults[uint256(_kind)];
                    address resolver = BaseVault(vault).resolver();
                    if (_kind == Kind.ERC20) {
                        address quotaManager = address(ERC20Vault(vault).quotaManager());
                        return address(new ERC20Vault(resolver, quotaManager, _tokenImpl));
                    }
                    if (_kind == Kind.ERC721) return address(new ERC721Vault(resolver, _tokenImpl));
                    return address(new ERC1155Vault(resolver, _tokenImpl));
                }

                /// @dev A token implementation for `_vault` that answers `proposal0030Marker()` with `_marker`.
                function _deployMarked(
                    Kind _kind,
                    address _vault,
                    uint256 _marker
                )
                    internal
                    returns (address)
                {
                    if (_kind == Kind.ERC20) {
                        return address(new Proposal0030MarkedERC20(_vault, _marker));
                    }
                    if (_kind == Kind.ERC721) return address(
                        new Proposal0030MarkedERC721(_vault, _marker)
                    );
                    return address(new Proposal0030MarkedERC1155(_vault, _marker));
                }

                /// @dev Whether `_token` answers `proposal0030Marker()`, and with what.
                function _markerOf(address _token)
                    internal
                    view
                    returns (bool answers_, uint256 marker_)
                {
                    (bool ok, bytes memory ret) = _token.staticcall(
                        abi.encodeCall(IProposal0030Marked.proposal0030Marker, ())
                    );
                    if (!ok || ret.length != 32) return (false, 0);
                    return (true, abi.decode(ret, (uint256)));
                }

                // ---------------------------------------------------------------
                // Token state
                // ---------------------------------------------------------------

                /// @dev Reads every proxy's state and checks the storage the forwarder will rely on.
                function _snapshot(Proxy[] memory _proxies)
                    internal
                    view
                    returns (TokenState[] memory states_)
                {
                    states_ = new TokenState[](_proxies.length);
                    for (uint256 i; i < _proxies.length; ++i) {
                        states_[i] = _read(_proxies[i].addr, _proxies[i].kind);
                        _assertOwnerStorage(_proxies[i].addr);
                    }
                }

                function _read(
                    address _token,
                    Kind _kind
                )
                    internal
                    view
                    returns (TokenState memory s_)
                {
                    s_.implementation = _implementationOf(_token);
                    s_.owner = abi.decode(_view(_token, "owner()"), (address));
                    s_.paused = abi.decode(_view(_token, "paused()"), (bool));
                    (s_.srcToken, s_.srcChainId) = abi.decode(
                        _view(_token, "canonical()"), (address, uint256)
                    );
                    s_.name = abi.decode(_view(_token, "name()"), (string));
                    s_.symbol = abi.decode(_view(_token, "symbol()"), (string));
                    s_.initVersion = uint8(uint256(vm.load(_token, bytes32(_SLOT_INITIALIZED))));
                    if (_kind == Kind.ERC20) {
                        s_.decimals = abi.decode(_view(_token, "decimals()"), (uint8));
                        s_.totalSupply = abi.decode(_view(_token, "totalSupply()"), (uint256));
                        s_.migratingAddress = abi.decode(
                            _view(_token, "migratingAddress()"), (address)
                        );
                        s_.migratingInbound = abi.decode(
                            _view(_token, "migratingInbound()"), (bool)
                        );
                    }
                }

                /// @dev The forwarder authorises `upgradeTo` and `upgradeToAndCall` against storage slot 51,
                /// read directly, not through the implementation. So slot 51 must hold exactly what `owner()`
                /// answers, a real owner, on every token, and no ownership transfer may be pending in slot
                /// 101.
                function _assertOwnerStorage(address _token) internal view {
                    string memory id = vm.toString(_token);
                    address owner = abi.decode(_view(_token, "owner()"), (address));
                    assertTrue(owner != address(0), string.concat(id, ": no owner"));
                    assertEq(
                        vm.load(_token, bytes32(_SLOT_OWNER)),
                        bytes32(uint256(uint160(owner))),
                        string.concat(id, ": storage slot 51 is not owner()")
                    );
                    assertEq(
                        vm.load(_token, bytes32(_SLOT_PENDING_OWNER)),
                        bytes32(0),
                        string.concat(id, ": pending owner in storage slot 101")
                    );
                }

                /// @dev Everything but the implementation, which the caller checks.
                function _assertSameState(
                    TokenState memory _expected,
                    TokenState memory _actual,
                    string memory _id
                )
                    internal
                    pure
                {
                    assertEq(_actual.owner, _expected.owner, string.concat(_id, ": owner"));
                    assertEq(_actual.paused, _expected.paused, string.concat(_id, ": paused"));
                    assertEq(_actual.srcToken, _expected.srcToken, string.concat(_id, ": srcToken"));
                    assertEq(
                        _actual.srcChainId, _expected.srcChainId, string.concat(_id, ": srcChainId")
                    );
                    assertEq(_actual.name, _expected.name, string.concat(_id, ": name"));
                    assertEq(_actual.symbol, _expected.symbol, string.concat(_id, ": symbol"));
                    assertEq(_actual.decimals, _expected.decimals, string.concat(_id, ": decimals"));
                    assertEq(
                        _actual.totalSupply,
                        _expected.totalSupply,
                        string.concat(_id, ": totalSupply")
                    );
                    assertEq(
                        _actual.migratingAddress,
                        _expected.migratingAddress,
                        string.concat(_id, ": migrating")
                    );
                    assertEq(
                        _actual.migratingInbound,
                        _expected.migratingInbound,
                        string.concat(_id, ": inbound")
                    );
                }

                /// @dev What a batch must leave behind for each proxy it moves: the implementation slot at
                /// the forwarder of its standard, still no beacon, the state read before the batch, the
                /// owner where the forwarder reads it, every ERC20 at initializer version 2 with an EIP-712
                /// domain named after the token, and the mint and burn permissions of normal operation.
                function _assertForwarded(
                    Network memory _c,
                    Proxy[] memory _proxies,
                    TokenState[] memory _before,
                    address[3] memory _forwarders_
                )
                    internal
                {
                    for (uint256 i; i < _proxies.length; ++i) {
                        address token = _proxies[i].addr;
                        Kind kind = _proxies[i].kind;
                        string memory id = vm.toString(token);
                        assertEq(
                            _implementationOf(token),
                            _forwarders_[uint256(kind)],
                            string.concat(id, ": implementation")
                        );
                        assertEq(
                            vm.load(token, _BEACON_SLOT),
                            bytes32(0),
                            string.concat(id, ": has a beacon")
                        );

                        TokenState memory state = _read(token, kind);
                        _assertSameState(_before[i], state, id);
                        _assertOwnerStorage(token);

                        if (kind == Kind.ERC20) {
                            assertEq(state.initVersion, 2, string.concat(id, ": init version"));
                            _assertPermitDomain(token, state.name);
                        } else {
                            assertEq(
                                state.initVersion,
                                _before[i].initVersion,
                                string.concat(id, ": init version")
                            );
                        }
                        if (!state.paused) {
                            _assertMintAndBurnPermissions(token, kind, _c.vaults[uint256(kind)]);
                        }
                    }
                }

                /// @dev The EIP-712 domain `permit` signs against names the token, as `init` sets it for a
                /// token deployed behind `BridgedERC20V2` and `init2()` for one upgraded from version 1.
                function _assertPermitDomain(
                    address _token,
                    string memory _name
                )
                    internal
                    view
                {
                    (
                        ,
                        string memory name,
                        string memory version,
                        uint256 chainId,
                        address verifyingContract,,
                    ) = BridgedERC20V2(_token).eip712Domain();
                    string memory id = vm.toString(_token);
                    assertEq(name, _name, string.concat(id, ": EIP-712 name"));
                    assertEq(version, "1", string.concat(id, ": EIP-712 version"));
                    assertEq(chainId, block.chainid, string.concat(id, ": EIP-712 chain id"));
                    assertEq(verifyingContract, _token, string.concat(id, ": EIP-712 contract"));
                }

                /// @dev During normal operation, the vault and ERC20 contract owner are authorised to mint
                /// and burn. An unauthorised holder must fail the permission check even with tokens to burn.
                /// @param _token The upgraded bridged token proxy.
                /// @param _kind The token standard.
                /// @param _vault The vault authorised for this token.
                function _assertMintAndBurnPermissions(
                    address _token,
                    Kind _kind,
                    address _vault
                )
                    internal
                {
                    address holder = makeAddr("Proposal0030 unauthorised holder");
                    uint256 tokenId = uint256(keccak256(abi.encode("Proposal0030", _token)));
                    if (_kind == Kind.ERC20) {
                        BridgedERC20V2 token = BridgedERC20V2(_token);
                        // Outbound migration allows holders to burn and disables normal minting.
                        if (token.isMigratingOut()) return;

                        uint256 vaultBalance = token.balanceOf(_vault);
                        uint256 holderBalance = token.balanceOf(holder);

                        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
                        vm.prank(holder);
                        token.mint(holder, 1);

                        vm.prank(_vault);
                        token.mint(holder, 1);
                        assertEq(token.balanceOf(holder), holderBalance + 1);

                        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
                        vm.prank(holder);
                        token.burn(1);

                        vm.prank(holder);
                        assertTrue(token.transfer(_vault, 1));
                        vm.prank(_vault);
                        token.burn(1);
                        assertEq(token.balanceOf(_vault), vaultBalance);

                        address owner = token.owner();
                        uint256 ownerBalance = token.balanceOf(owner);
                        vm.prank(owner);
                        token.mint(owner, 1);
                        assertEq(token.balanceOf(owner), ownerBalance + 1);
                        vm.prank(owner);
                        token.burn(1);
                        assertEq(token.balanceOf(owner), ownerBalance);
                    } else if (_kind == Kind.ERC721) {
                        BridgedERC721 token = BridgedERC721(_token);
                        uint256 vaultBalance = token.balanceOf(_vault);

                        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
                        vm.prank(holder);
                        token.mint(holder, tokenId);

                        vm.prank(_vault);
                        token.mint(holder, tokenId);
                        assertEq(token.ownerOf(tokenId), holder);

                        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
                        vm.prank(holder);
                        token.burn(tokenId);

                        vm.prank(holder);
                        token.transferFrom(holder, _vault, tokenId);
                        vm.prank(_vault);
                        token.burn(tokenId);
                        assertEq(token.balanceOf(_vault), vaultBalance);
                    } else {
                        BridgedERC1155 token = BridgedERC1155(_token);
                        uint256 vaultBalance = token.balanceOf(_vault, tokenId);
                        uint256 holderBalance = token.balanceOf(holder, tokenId);
                        uint256[] memory tokenIds = _one(tokenId);
                        uint256[] memory amounts = _one(1);

                        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
                        vm.prank(holder);
                        token.mintBatch(holder, tokenIds, amounts);

                        vm.prank(_vault);
                        token.mintBatch(holder, tokenIds, amounts);
                        assertEq(token.balanceOf(holder, tokenId), holderBalance + 1);

                        vm.expectRevert(EssentialContract.ACCESS_DENIED.selector);
                        vm.prank(holder);
                        token.burn(tokenId, 1);

                        vm.prank(holder);
                        token.safeTransferFrom(holder, _vault, tokenId, 1, "");
                        vm.prank(_vault);
                        token.burn(tokenId, 1);
                        assertEq(token.balanceOf(_vault, tokenId), vaultBalance);
                    }
                }

                function _assertInitVersion(Proxy[] memory _proxies) internal view {
                    for (uint256 i; i < _proxies.length; ++i) {
                        if (_proxies[i].kind != Kind.ERC20) continue;
                        assertEq(
                            uint8(uint256(vm.load(_proxies[i].addr, bytes32(_SLOT_INITIALIZED)))),
                            _proxies[i].init2 ? 1 : 2,
                            string.concat(
                                vm.toString(_proxies[i].addr), ": misfiled initializer version"
                            )
                        );
                    }
                }

                function _implementations(Proxy[] memory _proxies)
                    internal
                    view
                    returns (address[] memory impls_)
                {
                    impls_ = new address[](_proxies.length);
                    for (uint256 i; i < _proxies.length; ++i) {
                        impls_[i] = _implementationOf(_proxies[i].addr);
                    }
                }

                function _assertImplementations(
                    Proxy[] memory _proxies,
                    address[] memory _expected,
                    string memory _what
                )
                    internal
                    view
                {
                    for (uint256 i; i < _proxies.length; ++i) {
                        assertEq(
                            _implementationOf(_proxies[i].addr),
                            _expected[i],
                            string.concat(vm.toString(_proxies[i].addr), ": ", _what)
                        );
                    }
                }

                /// @dev Every proxy's implementation slot holds the forwarder of its standard.
                function _assertAtForwarders(
                    Proxy[] memory _proxies,
                    address[3] memory _forwarders_
                )
                    internal
                    view
                {
                    for (uint256 i; i < _proxies.length; ++i) {
                        assertEq(
                            _implementationOf(_proxies[i].addr),
                            _forwarders_[uint256(_proxies[i].kind)],
                            string.concat(vm.toString(_proxies[i].addr), ": not at its forwarder")
                        );
                    }
                }

                // ---------------------------------------------------------------
                // Forwarded tokens
                // ---------------------------------------------------------------

                /// @dev Moves every legacy proxy of one standard on the chain to its forwarder, by the batch
                /// that does so: part A on Ethereum, the standard's part on Taiko.
                /// @return proxies_ The proxies of that standard, now behind their forwarder.
                function _moveLegacyProxies(
                    Network memory _c,
                    Kind _kind,
                    address[3] memory _forwarders_
                )
                    internal
                    returns (Proxy[] memory proxies_)
                {
                    if (_c.isL1) {
                        _executeAsDao(_l1PartAActions(_forwarders_));
                        proxies_ = _ofKind(_l1Proxies(), _kind);
                    } else {
                        _relayPart(_l2PartOf(_kind), _forwarders_, false);
                        proxies_ = _l2Proxies(_l2PartOf(_kind));
                    }
                    assertGt(proxies_.length, 1, "no legacy proxies of this standard on this chain");
                    _assertAtForwarders(proxies_, _forwarders_);
                }

                /// @dev Behind its forwarder, each token runs the implementation its vault names: a call to
                /// the token reaches that implementation's code, the token knows the vault it belongs to, and
                /// it has `upgradeBeaconTo`, which no legacy implementation had and which tells the owner
                /// that this token is not a beacon proxy. ERC20s also take a signed `permit`.
                function _assertRunTheVaultsImplementation(
                    Network memory _c,
                    Proxy[] memory _proxies,
                    address[3] memory _forwarders_
                )
                    internal
                {
                    for (uint256 i; i < _proxies.length; ++i) {
                        address token = _proxies[i].addr;
                        uint256 k = uint256(_proxies[i].kind);
                        address vault = _c.vaults[k];
                        string memory id = vm.toString(token);

                        // Answered by the forwarder itself, in the token's context.
                        assertEq(
                            BridgedTokenForwarder(payable(token)).beacon(),
                            vault,
                            string.concat(id, ": beacon")
                        );
                        // `impl()` reads the token's implementation slot, which holds the forwarder.
                        assertEq(
                            EssentialContract(token).impl(),
                            _forwarders_[k],
                            string.concat(id, ": impl()")
                        );

                        // Forwarded: the call is executed by the code of the vault's implementation.
                        vm.expectCall(
                            IBeacon(vault).implementation(), abi.encodeWithSignature("symbol()")
                        );
                        _view(token, "symbol()");
                        assertEq(
                            _vaultOf(token, _proxies[i].kind),
                            vault,
                            string.concat(id, ": built for its vault")
                        );

                        vm.expectRevert(BridgedTokenBase.BTOKEN_NOT_BEACON_PROXY.selector);
                        vm.prank(_c.controller);
                        BridgedTokenBase(token).upgradeBeaconTo(vault);

                        if (_proxies[i].kind == Kind.ERC20) _assertPermitEndToEnd(token, vault);
                    }
                }

                /// @dev A `permit` signed off-chain against a domain separator computed here, from the
                /// token's name, version "1", the chain and the token's address, is accepted from a third
                /// party, grants exactly the signed allowance, cannot be replayed, and the allowance moves
                /// tokens. The token's supply is left as it was.
                function _assertPermitEndToEnd(address _token, address _vault) internal {
                    BridgedERC20V2 token = BridgedERC20V2(_token);
                    string memory id = vm.toString(_token);
                    (address signer, uint256 key) = makeAddrAndKey("Proposal0030 permit signer");
                    address spender = makeAddr("Proposal0030 permit spender");
                    uint256 deadline = block.timestamp + 1 hours;
                    uint256 nonce = token.nonces(signer);

                    (uint8 v, bytes32 r, bytes32 s) =
                        _signPermit(_token, key, spender, nonce, deadline);

                    vm.expectEmit(_token);
                    emit IERC20.Approval(signer, spender, _PERMIT_VALUE);
                    vm.prank(_STRANGER);
                    token.permit(signer, spender, _PERMIT_VALUE, deadline, v, r, s);
                    assertEq(
                        token.allowance(signer, spender),
                        _PERMIT_VALUE,
                        string.concat(id, ": allowance")
                    );
                    assertEq(token.nonces(signer), nonce + 1, string.concat(id, ": permit nonce"));

                    // The signature is spent.
                    vm.expectRevert(BridgedERC20V2.BTOKEN_INVALID_SIG.selector);
                    token.permit(signer, spender, _PERMIT_VALUE, deadline, v, r, s);

                    // A token that is migrating out mints nothing, so the allowance cannot be exercised.
                    if (token.paused() || token.isMigratingOut()) return;

                    uint256 supply = token.totalSupply();
                    vm.prank(_vault);
                    token.mint(signer, _PERMIT_VALUE);
                    vm.prank(spender);
                    assertTrue(token.transferFrom(signer, spender, _PERMIT_VALUE), "transferFrom");
                    assertEq(
                        token.balanceOf(spender),
                        _PERMIT_VALUE,
                        string.concat(id, ": spender balance")
                    );
                    assertEq(
                        token.allowance(signer, spender), 0, string.concat(id, ": allowance left")
                    );

                    vm.prank(spender);
                    assertTrue(token.transfer(_vault, _PERMIT_VALUE), "transfer");
                    vm.prank(_vault);
                    token.burn(_PERMIT_VALUE);
                    assertEq(token.totalSupply(), supply, string.concat(id, ": supply"));
                }

                /// @dev Signs a permit of `_PERMIT_VALUE` to `_spender` by the holder of `_key`.
                function _signPermit(
                    address _token,
                    uint256 _key,
                    address _spender,
                    uint256 _nonce,
                    uint256 _deadline
                )
                    internal
                    view
                    returns (uint8 v_, bytes32 r_, bytes32 s_)
                {
                    bytes32 domainSeparator = keccak256(
                        abi.encode(
                            _EIP712_DOMAIN_TYPEHASH,
                            keccak256(bytes(BridgedERC20V2(_token).name())),
                            keccak256("1"),
                            block.chainid,
                            _token
                        )
                    );
                    assertEq(
                        BridgedERC20V2(_token).DOMAIN_SEPARATOR(),
                        domainSeparator,
                        string.concat(vm.toString(_token), ": domain separator")
                    );
                    bytes32 structHash = keccak256(
                        abi.encode(
                            _PERMIT_TYPEHASH,
                            vm.addr(_key),
                            _spender,
                            _PERMIT_VALUE,
                            _nonce,
                            _deadline
                        )
                    );
                    return vm.sign(
                        _key, keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash))
                    );
                }

                /// @dev The forwarder's own upgrade path, on every proxy given: nobody but the owner can use
                /// it; the owner moves the token to the implementation its vault names today, where the token
                /// answers as before; and the owner moves it back behind the forwarder.
                function _assertEveryProxyCanLeaveAndReturn(
                    Network memory _c,
                    Proxy[] memory _proxies,
                    address[3] memory _forwarders_
                )
                    internal
                {
                    for (uint256 i; i < _proxies.length; ++i) {
                        address token = _proxies[i].addr;
                        Kind kind = _proxies[i].kind;
                        address forwarder = _forwarders_[uint256(kind)];
                        address direct = IBeacon(_c.vaults[uint256(kind)]).implementation();
                        string memory id = vm.toString(token);
                        TokenState memory stateBefore = _read(token, kind);
                        assertEq(
                            stateBefore.implementation,
                            forwarder,
                            string.concat(id, ": not forwarded")
                        );
                        assertEq(stateBefore.owner, _c.controller, string.concat(id, ": owner"));

                        _assertUpgradeDenied(token, _STRANGER, direct);

                        vm.expectEmit(token);
                        emit IERC1967.Upgraded(direct);
                        vm.prank(_c.controller);
                        UUPSUpgradeable(token).upgradeTo(direct);
                        assertEq(
                            _implementationOf(token), direct, string.concat(id, ": did not leave")
                        );
                        _assertSameState(stateBefore, _read(token, kind), id);
                        _assertOwnerStorage(token);

                        vm.expectEmit(token);
                        emit IERC1967.Upgraded(forwarder);
                        vm.prank(_c.controller);
                        UUPSUpgradeable(token).upgradeTo(forwarder);
                        assertEq(
                            _implementationOf(token),
                            forwarder,
                            string.concat(id, ": did not return")
                        );
                        _assertSameState(stateBefore, _read(token, kind), id);
                        _assertOwnerStorage(token);
                    }
                }

                /// @dev `_sender` can use neither upgrade function of a forwarded token, and the token stays
                /// where it is.
                function _assertUpgradeDenied(
                    address _token,
                    address _sender,
                    address _newImpl
                )
                    internal
                {
                    address implBefore = _implementationOf(_token);

                    vm.expectRevert(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector);
                    vm.prank(_sender);
                    UUPSUpgradeable(_token).upgradeTo(_newImpl);

                    vm.expectRevert(BridgedTokenForwarder.BTF_ACCESS_DENIED.selector);
                    vm.prank(_sender);
                    UUPSUpgradeable(_token).upgradeToAndCall(_newImpl, "");

                    assertEq(
                        _implementationOf(_token),
                        implBefore,
                        string.concat(vm.toString(_token), ": moved without its owner")
                    );
                }

                /// @dev What `_holder` holds of a token: the balance (ERC20), the number of tokens (ERC721),
                /// or the balance of `_id` (ERC1155).
                function _balanceOf(
                    address _token,
                    Kind _kind,
                    address _holder,
                    uint256 _id
                )
                    internal
                    view
                    returns (uint256)
                {
                    if (_kind == Kind.ERC20) return BridgedERC20V2(_token).balanceOf(_holder);
                    if (_kind == Kind.ERC721) return BridgedERC721(_token).balanceOf(_holder);
                    return BridgedERC1155(_token).balanceOf(_holder, _id);
                }

                /// @dev Mints to `_to` as the vault does: `_amount` (ERC20), token `_id` (ERC721), or
                /// `_amount` of `_id` (ERC1155).
                function _mintAsVault(
                    address _token,
                    Kind _kind,
                    address _vault,
                    address _to,
                    uint256 _id,
                    uint256 _amount
                )
                    internal
                {
                    uint256[] memory ids = _one(_id);
                    uint256[] memory amounts = _one(_amount);
                    vm.prank(_vault);
                    if (_kind == Kind.ERC20) BridgedERC20V2(_token).mint(_to, _amount);
                    else if (_kind == Kind.ERC721) BridgedERC721(_token).mint(_to, _id);
                    else BridgedERC1155(_token).mintBatch(_to, ids, amounts);
                }

                /// @dev Calls `_target` as `_sender` and returns the outcome instead of reverting, for
                /// assertions on the exact revert data.
                function _callAs(
                    address _sender,
                    address _target,
                    bytes memory _data
                )
                    internal
                    returns (bool ok_, bytes memory ret_)
                {
                    vm.prank(_sender);
                    (ok_, ret_) = _target.call(_data);
                }

                // ---------------------------------------------------------------
                // Recorded storage accesses
                // ---------------------------------------------------------------

                /// @dev What a batch may have written, from the accesses recorded while it ran:
                /// - per listed proxy, the only slots left with another value are the implementation slot
                ///   and, for a version-1 ERC20, what `init2()` sets: the initializer version and the EIP-712
                ///   name and version;
                /// - each of those slots did change, to exactly the expected value;
                /// - no storage of a forwarder, a vault or a vault's token implementation was written at all;
                /// - nothing else changed anywhere, except in `_infrastructure`, the contracts that carry the
                ///   batch (the bridge and its signal service);
                /// - no Ether moved and nothing was created or destroyed.
                /// @return carried_ The slots that changed in `_infrastructure`, for the caller to pin.
                function _assertOnlyForwardingWrites(
                    Vm.AccountAccess[] memory _accesses,
                    Network memory _c,
                    Proxy[] memory _proxies,
                    TokenState[] memory _before,
                    address[3] memory _forwarders_,
                    address[] memory _infrastructure
                )
                    internal
                    returns (SlotChange[] memory carried_)
                {
                    _assertNoWritesToLogicOrVaults(_accesses, _c, _forwarders_);
                    _assertNoValueMovedOrCodeCreated(_accesses);

                    SlotChange[] memory changes = _netStorageChanges(_accesses);
                    uint256[] memory changed = new uint256[](_proxies.length);
                    carried_ = new SlotChange[](changes.length);
                    uint256 carried;
                    for (uint256 i; i < changes.length; ++i) {
                        uint256 at = _indexOf(_proxies, changes[i].account);
                        if (at == _proxies.length) {
                            assertTrue(
                                _contains(_infrastructure, changes[i].account),
                                string.concat(
                                    "storage changed outside the batch's proxies: ",
                                    vm.toString(changes[i].account),
                                    " slot ",
                                    vm.toString(changes[i].slot)
                                )
                            );
                            carried_[carried++] = changes[i];
                            continue;
                        }
                        _assertExpectedChange(
                            _proxies[at],
                            _before[at],
                            _forwarders_[uint256(_proxies[at].kind)],
                            changes[i]
                        );
                        ++changed[at];
                    }

                    for (uint256 i; i < _proxies.length; ++i) {
                        assertEq(
                            changed[i],
                            _expectedChanges(_proxies[i], _before[i]),
                            string.concat(
                                vm.toString(_proxies[i].addr),
                                ": a slot the batch sets is unchanged"
                            )
                        );
                    }
                    assembly {
                        mstore(carried_, carried)
                    }
                }

                /// @dev One changed slot of a listed proxy must be one the upgrade is meant to change, with
                /// the value it is meant to get.
                function _assertExpectedChange(
                    Proxy memory _proxy,
                    TokenState memory _before,
                    address _forwarder,
                    SlotChange memory _change
                )
                    internal
                    view
                {
                    string memory id =
                        string.concat(vm.toString(_proxy.addr), " slot ", vm.toString(_change.slot));

                    if (_change.slot == _IMPL_SLOT) {
                        assertEq(
                            _change.valueBefore,
                            bytes32(uint256(uint160(_before.implementation))),
                            string.concat(id, ": implementation before")
                        );
                        assertEq(
                            _change.valueAfter,
                            bytes32(uint256(uint160(_forwarder))),
                            string.concat(id, ": implementation after")
                        );
                        return;
                    }

                    assertTrue(_proxy.init2, string.concat(id, ": changed by a plain upgradeTo"));

                    if (_change.slot == bytes32(_SLOT_INITIALIZED)) {
                        // `_initialized` 1 -> 2, with `_initializing` (the next byte) false before and after.
                        assertEq(
                            _change.valueBefore,
                            bytes32(uint256(1)),
                            string.concat(id, ": version before")
                        );
                        assertEq(
                            _change.valueAfter,
                            bytes32(uint256(2)),
                            string.concat(id, ": version after")
                        );
                        return;
                    }
                    if (_change.slot == bytes32(_SLOT_EIP712_VERSION)) {
                        assertEq(
                            _change.valueBefore,
                            bytes32(0),
                            string.concat(id, ": EIP-712 version set")
                        );
                        assertEq(
                            _change.valueAfter,
                            _STORED_VERSION_1,
                            string.concat(id, ": EIP-712 version")
                        );
                        return;
                    }

                    // What is left is the EIP-712 name. `init2()` copies the ERC20 name into it, so each of
                    // its slots must hold what the matching slot of the ERC20 name holds: the head slot and,
                    // for a name of 32 bytes or more, the data slots at `keccak256(slot) + k`.
                    bytes32 erc20NameSlot;
                    if (_change.slot == bytes32(_SLOT_EIP712_NAME)) {
                        erc20NameSlot = bytes32(_SLOT_ERC20_NAME);
                    } else {
                        uint256 word;
                        unchecked {
                            word = uint256(_change.slot)
                                - uint256(keccak256(abi.encode(_SLOT_EIP712_NAME)));
                        }
                        assertLt(
                            word,
                            _nameDataSlots(_before.name),
                            string.concat(id, ": unexpected write")
                        );
                        erc20NameSlot = bytes32(
                            uint256(keccak256(abi.encode(_SLOT_ERC20_NAME))) + word
                        );
                    }
                    assertEq(
                        _change.valueBefore,
                        bytes32(0),
                        string.concat(id, ": EIP-712 name set before")
                    );
                    assertEq(
                        _change.valueAfter,
                        vm.load(_proxy.addr, erc20NameSlot),
                        string.concat(id, ": EIP-712 name is not the token's name")
                    );
                }

                /// @dev How many slots a batch changes in one proxy: the implementation slot and, for a
                /// version-1 ERC20, the initializer version, the EIP-712 version and the EIP-712 name. The
                /// name takes one slot when it is shorter than 32 bytes, none when it is empty, and its head
                /// slot plus one slot per 32 bytes otherwise.
                function _expectedChanges(
                    Proxy memory _proxy,
                    TokenState memory _before
                )
                    internal
                    pure
                    returns (uint256)
                {
                    if (!_proxy.init2) return 1;
                    uint256 nameSlots = bytes(_before.name).length == 0
                        ? 0
                        : 1 + _nameDataSlots(_before.name);
                    return 3 + nameSlots;
                }

                /// @dev The data slots Solidity uses for a string in storage: none below 32 bytes.
                function _nameDataSlots(string memory _name) internal pure returns (uint256) {
                    uint256 length = bytes(_name).length;
                    return length < 32 ? 0 : (length + 31) / 32;
                }

                /// @dev A forwarder, a vault and a token implementation are only ever read by a batch. A
                /// write to one, even a reverted one, would mean token logic ran on the wrong storage.
                function _assertNoWritesToLogicOrVaults(
                    Vm.AccountAccess[] memory _accesses,
                    Network memory _c,
                    address[3] memory _forwarders_
                )
                    internal
                    view
                {
                    address[] memory readOnly = new address[](9);
                    for (uint256 k; k < 3; ++k) {
                        readOnly[k] = _forwarders_[k];
                        readOnly[3 + k] = _c.vaults[k];
                        readOnly[6 + k] = IBeacon(_c.vaults[k]).implementation();
                    }
                    for (uint256 i; i < _accesses.length; ++i) {
                        Vm.StorageAccess[] memory storageAccesses = _accesses[i].storageAccesses;
                        for (uint256 j; j < storageAccesses.length; ++j) {
                            if (!storageAccesses[j].isWrite) continue;
                            assertFalse(
                                _contains(readOnly, storageAccesses[j].account),
                                string.concat(
                                    "storage write in a forwarder, vault or implementation: ",
                                    vm.toString(storageAccesses[j].account),
                                    " slot ",
                                    vm.toString(storageAccesses[j].slot)
                                )
                            );
                        }
                    }
                }

                function _assertNoValueMovedOrCodeCreated(Vm.AccountAccess[] memory _accesses)
                    internal
                    pure
                {
                    for (uint256 i; i < _accesses.length; ++i) {
                        assertEq(_accesses[i].value, 0, "the batch moved Ether");
                        assertTrue(
                            _accesses[i].kind != VmSafe.AccountAccessKind.Create,
                            "the batch created a contract"
                        );
                        assertTrue(
                            _accesses[i].kind != VmSafe.AccountAccessKind.SelfDestruct,
                            "the batch destroyed a contract"
                        );
                    }
                }

                /// @dev A failed batch stopped at one guard: the recorded accesses hold a reverted
                /// `checkBeacon(_vault)` call on `_forwarder`, and not one access of any kind, not even a
                /// read, to a proxy of the batch. So no upgrade was attempted, before or after the guard.
                function _assertStoppedAtGuard(
                    Vm.AccountAccess[] memory _accesses,
                    address _forwarder,
                    address _vault,
                    Proxy[] memory _proxies
                )
                    internal
                    pure
                {
                    bytes32 guard =
                        keccak256(abi.encodeCall(BridgedTokenForwarder.checkBeacon, (_vault)));
                    uint256 guardCalls;
                    for (uint256 i; i < _accesses.length; ++i) {
                        Vm.AccountAccess memory access = _accesses[i];
                        if (access.kind == VmSafe.AccountAccessKind.Resume) continue;
                        assertEq(
                            _indexOf(_proxies, access.account),
                            _proxies.length,
                            "a proxy was touched by a batch its guard stopped"
                        );
                        if (access.account == _forwarder && keccak256(access.data) == guard) {
                            assertTrue(
                                access.kind == VmSafe.AccountAccessKind.Call, "guard is not a call"
                            );
                            assertTrue(access.reverted, "the guard did not revert");
                            ++guardCalls;
                        }
                    }
                    assertEq(
                        guardCalls,
                        1,
                        "the batch did not reach, or repeated, the guard that stops it"
                    );
                }

                /// @dev The storage slots a recorded call left with a different value. A slot's value before
                /// the call is the previous value of its first recorded access; its value after is read
                /// from the state. Slots written back to their old value, such as a storage reentrancy lock,
                /// and writes of reverted frames are not changes.
                function _netStorageChanges(Vm.AccountAccess[] memory _accesses)
                    internal
                    returns (SlotChange[] memory changes_)
                {
                    uint256 run = ++_diffRun;
                    uint256 total;
                    for (uint256 i; i < _accesses.length; ++i) {
                        total += _accesses[i].storageAccesses.length;
                    }

                    SlotChange[] memory written = new SlotChange[](total);
                    uint256 writtenCount;
                    for (uint256 i; i < _accesses.length; ++i) {
                        Vm.StorageAccess[] memory storageAccesses = _accesses[i].storageAccesses;
                        for (uint256 j; j < storageAccesses.length; ++j) {
                            Vm.StorageAccess memory access = storageAccesses[j];
                            bytes32 key = keccak256(abi.encode(run, access.account, access.slot));
                            uint256 state = _slotState[key];
                            if (state == 0) {
                                _firstValue[key] = access.previousValue;
                                _slotState[key] = state = 1;
                            }
                            if (state == 1 && access.isWrite && !access.reverted) {
                                _slotState[key] = 2;
                                written[writtenCount++] =
                                    SlotChange(
                                    access.account, access.slot, _firstValue[key], bytes32(0)
                                );
                            }
                        }
                    }

                    changes_ = new SlotChange[](writtenCount);
                    uint256 n;
                    for (uint256 i; i < writtenCount; ++i) {
                        SlotChange memory change = written[i];
                        change.valueAfter = vm.load(change.account, change.slot);
                        if (change.valueAfter != change.valueBefore) changes_[n++] = change;
                    }
                    assembly {
                        mstore(changes_, n)
                    }
                }

                // ---------------------------------------------------------------
                // Utilities
                // ---------------------------------------------------------------

                function _view(
                    address _target,
                    string memory _sig
                )
                    internal
                    view
                    returns (bytes memory)
                {
                    (bool ok, bytes memory ret) = _target.staticcall(abi.encodeWithSignature(_sig));
                    require(ok, string.concat(vm.toString(_target), ": ", _sig, " reverted"));
                    return ret;
                }

                function _implementationOf(address _proxy) internal view returns (address) {
                    return address(uint160(uint256(vm.load(_proxy, _IMPL_SLOT))));
                }

                function _indexOf(
                    Proxy[] memory _proxies,
                    address _addr
                )
                    internal
                    pure
                    returns (uint256 i_)
                {
                    while (i_ < _proxies.length && _proxies[i_].addr != _addr) {
                        ++i_;
                    }
                }

                function _contains(
                    address[] memory _list,
                    address _item
                )
                    internal
                    pure
                    returns (bool)
                {
                    for (uint256 i; i < _list.length; ++i) {
                        if (_list[i] == _item) return true;
                    }
                    return false;
                }

                function _one(uint256 _value) internal pure returns (uint256[] memory array_) {
                    array_ = new uint256[](1);
                    array_[0] = _value;
                }

                function _addresses(address _a) internal pure returns (address[] memory list_) {
                    list_ = new address[](1);
                    list_[0] = _a;
                }

                function _addresses(
                    address _a,
                    address _b
                )
                    internal
                    pure
                    returns (address[] memory list_)
                {
                    list_ = new address[](2);
                    list_[0] = _a;
                    list_[1] = _b;
                }

                function _append(
                    Proxy[] memory _proxies,
                    address[] memory _tokens,
                    Kind _kind,
                    bool _init2
                )
                    private
                    pure
                    returns (Proxy[] memory all_)
                {
                    all_ = new Proxy[](_proxies.length + _tokens.length);
                    for (uint256 i; i < _proxies.length; ++i) {
                        all_[i] = _proxies[i];
                    }
                    for (uint256 i; i < _tokens.length; ++i) {
                        all_[_proxies.length + i] = Proxy(_tokens[i], _kind, _init2);
                    }
                }

                /// @dev Forks the chain behind `_urlVar` at its latest block. The tests of one forge run that
                /// start within `_FORK_REUSE_MS` of each other fork the same block: the first one takes the
                /// latest block and leaves its number in the environment of the forge process, and the ones
                /// after it fork that block. They then share one cached copy of the chain's state instead of
                /// each fetching the state of 134 proxies again, which keeps a run within the rate limits of
                /// a public endpoint, and the numbers one run logs are measured on one block. The block is
                /// never older than `_FORK_REUSE_MS`, so an endpoint that serves recent state only is enough.
                function _select(
                    string memory _urlVar,
                    uint256 _chainId
                )
                    private
                    returns (bool forked_)
                {
                    string memory url = vm.envOr(_urlVar, string(""));
                    if (bytes(url).length == 0) {
                        vm.skip(true, string.concat(_urlVar, " is not set"));
                        return false;
                    }

                    string memory blockVar = string.concat("PROPOSAL0030_", _urlVar, "_BLOCK");
                    string memory takenVar = string.concat(
                        "PROPOSAL0030_", _urlVar, "_BLOCK_TAKEN_AT"
                    );
                    uint256 forkBlock = vm.envOr(blockVar, uint256(0));
                    uint256 takenAt = vm.envOr(takenVar, uint256(0));
                    uint256 nowMs = vm.unixTime();

                    if (forkBlock != 0 && nowMs >= takenAt && nowMs - takenAt < _FORK_REUSE_MS) {
                        vm.createSelectFork(url, forkBlock);
                    } else {
                        vm.createSelectFork(url);
                        vm.setEnv(blockVar, vm.toString(block.number));
                        vm.setEnv(takenVar, vm.toString(nowMs));
                    }
                    assertEq(
                        block.chainid,
                        _chainId,
                        string.concat(_urlVar, " is not the expected chain")
                    );
                    return true;
                }
            }
