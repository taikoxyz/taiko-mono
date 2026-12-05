// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { Script, console2 } from "forge-std/src/Script.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EtnaInboxBootstrap } from "src/layer1/etna/impl/EtnaInboxBootstrap.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @title DeployEtnaDevnet
/// @notice Deploys a new Etna chain from L2 block 0 in the owner-initialized order (spec 10).
/// A switch from Unzen is `DeployEtnaSwitch`.
/// Steps:
/// 1. `deployInboxProxy()`: Inbox proxy on `EtnaInboxBootstrap` and the L1 SignalService; export
///    INBOX_PROXY and SIGNAL_SERVICE.
/// 2. Off-script: build the L2 genesis with `script/layer2/build_etna_genesis.py`.
/// 3. `deployInbox()`: `EtnaInbox` implementation; upgrades and inits the proxy if the deployer
///    owns it, otherwise logs the owner call.
/// @dev Environment (a set but malformed optional value reverts):
/// - PRIVATE_KEY: deployer key (every call).
/// - CONTRACT_OWNER: optional proxy owner; defaults to the deployer.
/// - L1_CHAIN_ID: must equal this chain's id. L2_CHAIN_ID: the L2 chain id.
/// - REMOTE_SIGNAL_SERVICE: L2 SignalService, must equal `l2SignalServiceAddress(L2_CHAIN_ID)`.
/// - INBOX_PROXY, SIGNAL_SERVICE: outputs of step 1.
/// - ETNA_STAKING: must equal `l2EtnaStakingAddress(L2_CHAIN_ID)`.
/// - ETNA_PROOF_VERIFIER: proof verifier, must have code.
/// - MAX_BATCH_BLOCKS: in [1, 12,952].
/// - FORCED_INCLUSION_FEE_GWEI, FORCED_INCLUSION_FEE_DOUBLE_THRESHOLD: non-zero.
/// - PROTOCOL_FEE_RECIPIENT: DAO treasury, non-zero.
/// - GENESIS_BLOCK_HASH, GENESIS_STATE_ROOT: L2 block 0.
/// - ETNA_FALLBACK_KEYS: comma-separated 33-byte compressed keys in hex, 1 to 128, ascending.
/// - ETNA_MIN_TOTAL_STAKE: token base units.
/// - FORCED_INCLUSION_DELAY: seconds, non-zero.
/// - MAX_ANCHOR_AGE: seconds, at least 1152; must exceed the L1 finality delay plus 1,024 L2
///   blocks (spec 11 PARAM-11-5). Nothing on chain checks the upper requirement.
/// - ETNA_UNSETTLED_LIMIT: optional U in [1, 262,144]; defaults to `DEFAULT_UNSETTLED_LIMIT`.
///   `DeployEtnaStaking` refuses zero and `BuildEtnaReadinessL2Message` requires a nonzero
///   value, so set it explicitly for every script of one deployment.
/// ETNA_STAKING and U enter the config hash, so the L2 genesis must use the same values. A
/// verifier that accepts every proof is for ephemeral devnets only.
/// @custom:security-contact security@taiko.xyz
contract DeployEtnaDevnet is Script {
    /// @notice Default U (max unsettled L2 blocks): about seven days of 4-second blocks.
    uint64 public constant DEFAULT_UNSETTLED_LIMIT = 151_200;

    // ---------------------------------------------------------------
    // External & Public Functions
    // ---------------------------------------------------------------

    /// @notice Deploys the Inbox proxy on its bootstrap and the L1 SignalService (step 1).
    /// @return proxy_ The Inbox proxy, owned by CONTRACT_OWNER or the deployer.
    /// @return signalService_ The L1 SignalService proxy, with the same owner.
    function deployInboxProxy() external virtual returns (address proxy_, address signalService_) {
        uint256 privateKey = _privateKey();
        address owner = _owner(privateKey);
        require(vm.envUint("L1_CHAIN_ID") == block.chainid, L1ChainIdMismatch());
        address remoteSignalService = vm.envAddress("REMOTE_SIGNAL_SERVICE");
        require(
            remoteSignalService == l2SignalServiceAddress(_envUint64("L2_CHAIN_ID")),
            RemoteSignalServiceMismatch()
        );

        vm.startBroadcast(privateKey);
        address bootstrap = address(new EtnaInboxBootstrap());
        proxy_ = address(
            new ERC1967Proxy(bootstrap, abi.encodeCall(EtnaInboxBootstrap.init, (owner)))
        );
        // No pauser: an immutable pauser would outlive an ownership transfer.
        address signalImpl =
            address(new EtnaSignalService(proxy_, remoteSignalService, address(0), false));
        signalService_ =
            address(new ERC1967Proxy(signalImpl, abi.encodeCall(SignalService.init, (owner))));
        vm.stopBroadcast();

        console2.log("EtnaInbox proxy (bootstrap):", proxy_);
        console2.log("  bootstrap implementation:", bootstrap);
        console2.log("  owner:", owner);
        console2.log("SignalService proxy:", signalService_);
        console2.log("  owner:", owner);
        console2.log("Export INBOX_PROXY and SIGNAL_SERVICE, then build the L2 genesis.");
    }

    /// @notice Deploys the `EtnaInbox` implementation and, if the deployer owns the proxy,
    /// upgrades and initializes it (step 3); otherwise logs `ownerInitCall(inboxImpl_)`.
    /// @return inboxImpl_ The `EtnaInbox` implementation.
    function deployInbox() external virtual returns (address inboxImpl_) {
        uint256 privateKey = _privateKey();
        address proxy = vm.envAddress("INBOX_PROXY");
        IEtnaInbox.Config memory config = _inboxConfig();
        require(config.signalService.code.length != 0, SignalServiceHasNoCode());
        require(config.proofVerifier.code.length != 0, ProofVerifierHasNoCode());
        require(vm.envUint("L1_CHAIN_ID") == block.chainid, L1ChainIdMismatch());
        bool deployerOwnsProxy = EssentialContract(proxy).owner() == vm.addr(privateKey);

        vm.startBroadcast(privateKey);
        inboxImpl_ = address(new EtnaInbox(config));
        if (deployerOwnsProxy) {
            EssentialContract(proxy).upgradeToAndCall(inboxImpl_, _initCall());
        }
        vm.stopBroadcast();

        console2.log("EtnaInbox implementation:", inboxImpl_);
        console2.log("EtnaInbox proxy:", proxy);
        if (deployerOwnsProxy) {
            console2.log("  upgraded and initialized by its owner, the deployer");
        } else {
            console2.log("  owner:", EssentialContract(proxy).owner());
            console2.log("  still on the bootstrap; its owner must send it this call:");
            console2.logBytes(ownerInitCall(inboxImpl_));
        }
    }

    /// @notice Returns the genesis generator's L2 SignalService proxy address for a chain.
    /// @param _l2ChainId The L2 chain id, non-zero.
    /// @return The address, for example 0x1670000000000000000000000000000000000005 for 167000.
    function l2SignalServiceAddress(uint64 _l2ChainId) public pure returns (address) {
        require(_l2ChainId != 0, RemoteSignalServiceMismatch());
        return _l2ConstantAddress(_l2ChainId, 5);
    }

    /// @notice Returns the genesis generator's L2 `EtnaStaking` proxy address for a chain.
    /// @param _l2ChainId The L2 chain id, non-zero.
    /// @return The address, for example 0x1670010000000000000000000000000000010003 for 167001.
    function l2EtnaStakingAddress(uint64 _l2ChainId) public pure returns (address) {
        require(_l2ChainId != 0, EtnaStakingMismatch());
        return _l2ConstantAddress(_l2ChainId, 0x10003);
    }

    /// @notice Returns the `upgradeToAndCall` the Inbox proxy owner sends to INBOX_PROXY.
    /// @param _inboxImpl The `EtnaInbox` implementation.
    /// @return The calldata.
    function ownerInitCall(address _inboxImpl) public view returns (bytes memory) {
        return abi.encodeCall(EtnaInbox.upgradeToAndCall, (_inboxImpl, _initCall()));
    }

    // ---------------------------------------------------------------
    // Internal & Private Functions
    // ---------------------------------------------------------------

    /// @dev Reads a non-zero deployment key.
    /// @return The key passed to the broadcast cheatcode.
    function _privateKey() internal view returns (uint256) {
        uint256 key = vm.envUint("PRIVATE_KEY");
        require(key != 0, InvalidPrivateKey());
        return key;
    }

    /// @dev Reads CONTRACT_OWNER, falling back to the deployer when unset, empty or zero.
    /// @param _key The deployment key.
    /// @return The owner.
    function _owner(uint256 _key) internal view virtual returns (address) {
        address owner = _isSet("CONTRACT_OWNER") ? vm.envAddress("CONTRACT_OWNER") : address(0);
        return owner == address(0) ? vm.addr(_key) : owner;
    }

    /// @dev Reads the Inbox configuration; Unzen fields are zero on a new network.
    /// @return The Inbox configuration.
    function _inboxConfig() internal view virtual returns (IEtnaInbox.Config memory) {
        return IEtnaInbox.Config({
            proofVerifier: vm.envAddress("ETNA_PROOF_VERIFIER"),
            signalService: vm.envAddress("SIGNAL_SERVICE"),
            etnaStaking: _etnaStaking(),
            l2ChainId: _envUint64("L2_CHAIN_ID"),
            maxBatchBlocks: _envUint64("MAX_BATCH_BLOCKS"),
            forcedInclusionFeeInGwei: _envUint64("FORCED_INCLUSION_FEE_GWEI"),
            forcedInclusionFeeDoubleThreshold: _envUint64("FORCED_INCLUSION_FEE_DOUBLE_THRESHOLD"),
            protocolFeeRecipient: vm.envAddress("PROTOCOL_FEE_RECIPIENT"),
            unzenInbox: address(0),
            etnaForkTime: 0,
            originMultisig: address(0),
            unsettledLimit: _unsettledLimit()
        });
    }

    /// @dev Reads ETNA_STAKING, which must be the genesis predeploy for L2_CHAIN_ID.
    /// @return staking_ The EtnaStaking proxy.
    function _etnaStaking() internal view virtual returns (address staking_) {
        staking_ = vm.envAddress("ETNA_STAKING");
        require(staking_ == l2EtnaStakingAddress(_envUint64("L2_CHAIN_ID")), EtnaStakingMismatch());
    }

    /// @dev Reads ETNA_UNSETTLED_LIMIT, defaulting to `DEFAULT_UNSETTLED_LIMIT` when unset or zero.
    /// @return The maximum number of unsettled L2 blocks.
    function _unsettledLimit() internal view returns (uint64) {
        uint256 limit = _isSet("ETNA_UNSETTLED_LIMIT") ? vm.envUint("ETNA_UNSETTLED_LIMIT") : 0;
        return limit == 0 ? DEFAULT_UNSETTLED_LIMIT : SafeCast.toUint64(limit);
    }

    /// @dev Encodes `init` over the genesis environment.
    /// @return The `init` calldata.
    function _initCall() internal view returns (bytes memory) {
        (bytes32 genesisHash, bytes32 genesisRoot) = _genesisBlock();
        IEtnaInbox.InitParams memory params = IEtnaInbox.InitParams({
            genesisBlockHash: genesisHash,
            genesisStateRoot: genesisRoot,
            fallbackKeys: _fallbackKeys(),
            minTotalStake: vm.envUint("ETNA_MIN_TOTAL_STAKE"),
            forcedInclusionDelay: vm.envUint("FORCED_INCLUSION_DELAY"),
            maxAnchorAge: vm.envUint("MAX_ANCHOR_AGE")
        });
        return abi.encodeCall(EtnaInbox.init, (params));
    }

    /// @dev Reads ETNA_FALLBACK_KEYS (`prefix ‖ X` each); `init` checks count and order.
    /// @return keys_ The fallback key list.
    function _fallbackKeys() internal view returns (IEtnaInbox.FallbackKey[] memory keys_) {
        bytes[] memory encoded = vm.envBytes("ETNA_FALLBACK_KEYS", ",");
        keys_ = new IEtnaInbox.FallbackKey[](encoded.length);
        for (uint256 i; i < encoded.length; ++i) {
            bytes memory key = encoded[i];
            require(key.length == 33, InvalidFallbackKeyLength());
            bytes32 x;
            assembly ("memory-safe") {
                x := mload(add(key, 33))
            }
            keys_[i] = IEtnaInbox.FallbackKey({ ckPrefix: uint8(key[0]), ckX: x });
        }
    }

    /// @dev Reads the L2 block-0 hash and state root.
    /// @return hash_ The genesis block hash.
    /// @return root_ The genesis state root.
    function _genesisBlock() internal view virtual returns (bytes32 hash_, bytes32 root_) {
        return (vm.envBytes32("GENESIS_BLOCK_HASH"), vm.envBytes32("GENESIS_STATE_ROOT"));
    }

    /// @dev Reads an environment integer and rejects values outside uint64.
    /// @param _name The variable name.
    /// @return The uint64 value.
    function _envUint64(string memory _name) internal view returns (uint64) {
        return SafeCast.toUint64(vm.envUint(_name));
    }

    /// @dev Mirrors `getConstantAddress` in `test/genesis/data/genesis_config.js`: the chain id's
    /// decimal digits as hex nibbles at the top, then zeros, then `_id`.
    /// @param _l2ChainId The L2 chain id, non-zero.
    /// @param _id The low bits.
    /// @return The address.
    function _l2ConstantAddress(
        uint64 _l2ChainId,
        uint160 _id
    )
        private
        pure
        returns (address)
    {
        uint256 power = 1;
        while (power <= _l2ChainId / 10) {
            power *= 10;
        }
        uint256 prefix;
        uint256 digits;
        for (; power != 0; power /= 10) {
            prefix = (prefix << 4) | ((_l2ChainId / power) % 10);
            ++digits;
        }
        return address(uint160(prefix << (4 * (40 - digits))) | _id);
    }

    /// @dev Returns whether an optional variable is non-empty; unlike `vm.envOr`, the caller then
    /// reverts on a malformed value.
    /// @param _name The variable name.
    /// @return Whether the variable is set and non-empty.
    function _isSet(string memory _name) private view returns (bool) {
        return vm.envExists(_name) && bytes(vm.envString(_name)).length != 0;
    }

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error InvalidPrivateKey();
    error L1ChainIdMismatch();
    error RemoteSignalServiceMismatch();
    error EtnaStakingMismatch();
    error ProofVerifierHasNoCode();
    error SignalServiceHasNoCode();
    error InvalidFallbackKeyLength();
}
