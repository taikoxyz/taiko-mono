// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { Script, console2 } from "forge-std/src/Script.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @title DeployEtnaDevnet
/// @notice Deploys a new Etna chain from L2 block 0:
/// 1. `deployInboxProxy()`, then export INBOX_PROXY and SIGNAL_SERVICE.
/// 2. Build the L2 genesis with `script/layer2/build_etna_genesis.py`.
/// 3. `activateInbox()`.
/// @dev Environment:
/// - PRIVATE_KEY, L1_CHAIN_ID.
/// - Step 1: L2_CHAIN_ID, REMOTE_SIGNAL_SERVICE (the L2 SignalService), ETNA_STAKING,
///   ETNA_PROOF_VERIFIER, MAX_BATCH_BLOCKS and ETNA_UNSETTLED_LIMIT (U).
/// - Step 1: MAX_ANCHOR_AGE: seconds; must exceed the L1 finality delay plus 64 L2 blocks, which
///   nothing on chain checks.
/// - Step 3: INBOX_PROXY, an output of step 1.
/// - Step 3: GENESIS_BLOCK_HASH, GENESIS_STATE_ROOT: L2 block 0.
/// - Step 3: ETNA_FALLBACK_KEYS: comma-separated 40-byte leanSPHINCS keys in hex, ascending.
/// - Step 3: ETNA_MIN_TOTAL_STAKE (token base units).
/// ETNA_STAKING and U enter the config hash, so the L2 genesis must use the same values.
/// @custom:security-contact security@taiko.xyz
contract DeployEtnaDevnet is Script {
    // ---------------------------------------------------------------
    // External & Public Functions
    // ---------------------------------------------------------------

    /// @notice Deploys the L1 SignalService and the Inbox proxy on `EtnaInbox`, whose `init`
    /// sets only the owner. As `DeployProtocolOnL1` does, the SignalService first authorizes the
    /// deployer and is upgraded to authorize the Inbox proxy once it exists.
    /// @return proxy_ The Inbox proxy, owned by the deployer and not yet activated.
    /// @return signalService_ The L1 SignalService proxy, with the same owner.
    function deployInboxProxy() external returns (address proxy_, address signalService_) {
        uint256 privateKey = _privateKey();
        address owner = vm.addr(privateKey);
        require(vm.envUint("L1_CHAIN_ID") == block.chainid, L1ChainIdMismatch());
        address remoteSignalService = vm.envAddress("REMOTE_SIGNAL_SERVICE");
        require(
            remoteSignalService == l2SignalServiceAddress(_envUint64("L2_CHAIN_ID")),
            RemoteSignalServiceMismatch()
        );
        IEtnaInbox.Config memory config = _inboxConfig();
        require(config.proofVerifier.code.length != 0, ProofVerifierHasNoCode());

        vm.startBroadcast(privateKey);
        signalService_ = address(
            new ERC1967Proxy(
                address(new EtnaSignalService(owner, remoteSignalService, address(0), false)),
                abi.encodeCall(SignalService.init, (owner))
            )
        );
        config.signalService = signalService_;
        address inboxImpl = address(new EtnaInbox(config));
        proxy_ = address(new ERC1967Proxy(inboxImpl, abi.encodeCall(EtnaInbox.init, (owner))));
        EssentialContract(signalService_)
            .upgradeTo(
                address(new EtnaSignalService(proxy_, remoteSignalService, address(0), false))
            );
        vm.stopBroadcast();

        console2.log("EtnaInbox proxy:", proxy_);
        console2.log("  implementation:", inboxImpl);
        console2.log("  owner:", owner);
        console2.log("SignalService proxy:", signalService_);
        console2.log("  owner:", owner);
        console2.log("Export INBOX_PROXY and SIGNAL_SERVICE, then build the L2 genesis.");
    }

    /// @notice Activates the Inbox proxy with the L2 genesis, as its owner.
    function activateInbox() external {
        uint256 privateKey = _privateKey();
        address proxy = vm.envAddress("INBOX_PROXY");
        require(vm.envUint("L1_CHAIN_ID") == block.chainid, L1ChainIdMismatch());
        IEtnaInbox.InitParams memory params = _initParams();

        vm.startBroadcast(privateKey);
        IEtnaInbox(proxy).activate(params);
        vm.stopBroadcast();

        console2.log("EtnaInbox proxy:", proxy);
        console2.log("  activated by its owner, the deployer");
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

    /// @dev Reads the Inbox configuration. ETNA_STAKING must be the genesis predeploy for
    /// L2_CHAIN_ID.
    /// @return The Inbox configuration, with no SignalService yet.
    function _inboxConfig() internal view returns (IEtnaInbox.Config memory) {
        address etnaStaking = vm.envAddress("ETNA_STAKING");
        uint64 l2ChainId = _envUint64("L2_CHAIN_ID");
        require(etnaStaking == l2EtnaStakingAddress(l2ChainId), EtnaStakingMismatch());
        return IEtnaInbox.Config({
            proofVerifier: vm.envAddress("ETNA_PROOF_VERIFIER"),
            signalService: address(0),
            etnaStaking: etnaStaking,
            l2ChainId: l2ChainId,
            maxBatchBlocks: _envUint64("MAX_BATCH_BLOCKS"),
            unzenInbox: address(0),
            etnaForkTime: 0,
            genesisSetter: address(0),
            unsettledLimit: _envUint64("ETNA_UNSETTLED_LIMIT"),
            maxAnchorAge: vm.envUint("MAX_ANCHOR_AGE")
        });
    }

    /// @dev Reads the `activate` inputs from the genesis environment.
    /// @return The `activate` inputs.
    function _initParams() internal view returns (IEtnaInbox.InitParams memory) {
        return IEtnaInbox.InitParams({
            genesisBlockHash: vm.envBytes32("GENESIS_BLOCK_HASH"),
            genesisStateRoot: vm.envBytes32("GENESIS_STATE_ROOT"),
            fallbackKeys: _fallbackKeys(),
            minTotalStake: vm.envUint("ETNA_MIN_TOTAL_STAKE")
        });
    }

    /// @dev Reads ETNA_FALLBACK_KEYS.
    /// @return keys_ The fallback key list.
    function _fallbackKeys() internal view returns (IEtnaInbox.FallbackKey[] memory keys_) {
        bytes[] memory encoded = vm.envBytes("ETNA_FALLBACK_KEYS", ",");
        keys_ = new IEtnaInbox.FallbackKey[](encoded.length);
        for (uint256 i; i < encoded.length; ++i) {
            bytes memory key = encoded[i];
            require(key.length == 40, InvalidFallbackKeyLength());
            bytes32 tail;
            assembly ("memory-safe") {
                tail := mload(add(key, 64))
            }
            keys_[i] = IEtnaInbox.FallbackKey({ ckHead: bytes32(key), ckTail: bytes8(tail) });
        }
    }

    /// @dev Reads an environment uint64.
    /// @param _name The variable name.
    /// @return The uint64 value.
    function _envUint64(string memory _name) internal view returns (uint64) {
        return SafeCast.toUint64(vm.envUint(_name));
    }

    /// @dev Mirrors `getConstantAddress` in `test/genesis/data/genesis_config.js`.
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

    // ---------------------------------------------------------------
    // Custom Errors
    // ---------------------------------------------------------------

    error InvalidPrivateKey();
    error L1ChainIdMismatch();
    error RemoteSignalServiceMismatch();
    error EtnaStakingMismatch();
    error ProofVerifierHasNoCode();
    error InvalidFallbackKeyLength();
}
