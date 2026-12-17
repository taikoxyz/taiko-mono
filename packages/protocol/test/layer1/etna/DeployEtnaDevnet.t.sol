// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { VmSafe } from "forge-std/src/Vm.sol";
import { DeployEtnaDevnet } from "script/layer1/etna/DeployEtnaDevnet.s.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { LibL2HoodiAddrs } from "src/layer2/hoodi/LibL2HoodiAddrs.sol";
import { LibL2Addrs } from "src/layer2/mainnet/LibL2Addrs.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";

/// @title DeployEtnaDevnetTest
/// @notice Runs `DeployEtnaDevnet` in the owner-initialized order.
contract DeployEtnaDevnetTest is EtnaInboxTestBase {
    uint256 private constant _DEPLOYER_PK = 0xe7aa;

    bytes32 private constant _IMPLEMENTATION_SLOT =
        bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);

    DeployEtnaDevnet private _deployment;
    address private _scriptDeployer;

    function setUp() public override {
        super.setUp();
        _deployment = new DeployEtnaDevnet();
        _scriptDeployer = vm.addr(_DEPLOYER_PK);
        vm.deal(_scriptDeployer, 100 ether);
    }

    function _initializeOnSetUp() internal pure override returns (bool) {
        return false;
    }

    /// @dev Environment variables are process-wide, so the scenarios run serially in one test;
    /// gas is unmetered because ten deployments exceed the 80M block gas limit.
    function test_deployment_OrderAndRejections() external {
        vm.pauseGasMetering();
        _deploysTheBootstrapProxyFirst();
        _ownerInitializesAndLandsBlockSix();
        _RevertWhen_EtnaStakingIsNotTheGeneratorAddress();
        _RevertWhen_L1ChainIdMismatch();
        _RevertWhen_ProxyStepOnAnotherL1OrRemote();
        _RevertWhen_ProofVerifierHasNoCode();
        _RevertWhen_SignalServiceHasNoCode();
        _initCallReadsFallbackKeysAndMinTotalStake();
    }

    modifier withEnvironment() {
        uint256 snapshot = vm.snapshotState();
        _setEnvironment();
        _;
        assertTrue(vm.revertToState(snapshot));
    }

    function _setEnvironment() private {
        vm.setEnv("PRIVATE_KEY", vm.toString(_DEPLOYER_PK));
        vm.setEnv("INBOX_PROXY", vm.toString(address(0)));
        vm.setEnv("SIGNAL_SERVICE", vm.toString(address(0)));
        vm.setEnv("L2_CHAIN_ID", vm.toString(L2_CHAIN_ID));
        vm.setEnv("ETNA_STAKING", vm.toString(ETNA_STAKING));
        vm.setEnv("ETNA_UNSETTLED_LIMIT", vm.toString(UNSETTLED_LIMIT));
        vm.setEnv("ETNA_PROOF_VERIFIER", vm.toString(address(landVerifier)));
        vm.setEnv(
            "REMOTE_SIGNAL_SERVICE", vm.toString(_deployment.l2SignalServiceAddress(L2_CHAIN_ID))
        );
        vm.setEnv("L1_CHAIN_ID", vm.toString(block.chainid));
        vm.setEnv("MAX_BATCH_BLOCKS", vm.toString(MAX_BATCH_BLOCKS));
        vm.setEnv("GENESIS_BLOCK_HASH", vm.toString(GENESIS_BLOCK_HASH));
        vm.setEnv("GENESIS_STATE_ROOT", vm.toString(GENESIS_STATE_ROOT));
        vm.setEnv("ETNA_FALLBACK_KEYS", _hexKey(_defaultFallbackKeys()[0]));
        vm.setEnv("ETNA_MIN_TOTAL_STAKE", vm.toString(MIN_TOTAL_STAKE));
        vm.setEnv("MAX_ANCHOR_AGE", vm.toString(MAX_ANCHOR_AGE));
    }

    // ---------------------------------------------------------------
    // Scenarios
    // ---------------------------------------------------------------

    function _deploysTheBootstrapProxyFirst() private withEnvironment {
        (address proxy, address signals) = _deployment.deployInboxProxy();
        assertEq(EssentialContract(proxy).owner(), _scriptDeployer, "default owner");
        assertEq(SignalService(signals).owner(), _scriptDeployer, "default owner");
        assertEq(SignalService(signals).pauser(), address(0), "no pauser besides the owner");
        assertFalse(EtnaSignalService(signals).usesBeaconRoots(), "usesBeaconRoots");
        ICheckpointStore.Checkpoint memory checkpoint = ICheckpointStore.Checkpoint({
            blockNumber: 1, blockHash: bytes32(uint256(1)), stateRoot: bytes32(uint256(2))
        });
        vm.prank(Alice);
        vm.expectRevert(SignalService.SS_UNAUTHORIZED.selector);
        SignalService(signals).saveCheckpoint(checkpoint);
        vm.prank(proxy);
        SignalService(signals).saveCheckpoint(checkpoint);
    }

    function _ownerInitializesAndLandsBlockSix() private withEnvironment {
        address proxy = _deployProxy();
        address signals = vm.envAddress("SIGNAL_SERVICE");

        uint64 nonce = vm.getNonce(_scriptDeployer);
        address impl = _deployment.deployInbox();
        assertEq(vm.getNonce(_scriptDeployer), nonce + 2, "one CREATE and the upgrade call");
        assertEq(impl, vm.computeCreateAddress(_scriptDeployer, nonce), "the Inbox");

        EtnaInbox inbox = EtnaInbox(proxy);
        assertTrue(inbox.isInitialized(), "initialized by the upgrade call");
        assertEq(_implementation(proxy), impl, "proxy runs EtnaInbox");
        assertEq(inbox.owner(), _scriptDeployer, "owner kept");
        assertEq(SignalService(signals).owner(), _scriptDeployer, "SignalService owner");
        _assertImmutables(inbox, signals);
        _assertGenesis(inbox, SignalService(signals));
    }

    function _RevertWhen_EtnaStakingIsNotTheGeneratorAddress() private withEnvironment {
        address proxy = _deployProxy();
        bytes4 mismatch = DeployEtnaDevnet.EtnaStakingMismatch.selector;
        vm.setEnv("ETNA_STAKING", vm.toString(_deployment.l2EtnaStakingAddress(L2_CHAIN_ID + 1)));
        _expectRejectedBeforeBroadcast(proxy, mismatch);
        vm.setEnv("ETNA_STAKING", vm.toString(address(0)));
        _expectRejectedBeforeBroadcast(proxy, mismatch);

        vm.setEnv("ETNA_STAKING", vm.toString(ETNA_STAKING));
        vm.setEnv("L2_CHAIN_ID", vm.toString(L2_CHAIN_ID + 1));
        _expectRejectedBeforeBroadcast(proxy, mismatch);
    }

    function _RevertWhen_L1ChainIdMismatch() private withEnvironment {
        address proxy = _deployProxy();
        vm.setEnv("L1_CHAIN_ID", vm.toString(block.chainid + 1));
        _expectRejectedBeforeBroadcast(proxy, DeployEtnaDevnet.L1ChainIdMismatch.selector);
    }

    function _RevertWhen_ProxyStepOnAnotherL1OrRemote() private withEnvironment {
        vm.setEnv("L1_CHAIN_ID", vm.toString(block.chainid + 1));
        vm.expectRevert(DeployEtnaDevnet.L1ChainIdMismatch.selector);
        _deployment.deployInboxProxy();

        vm.setEnv("L1_CHAIN_ID", vm.toString(block.chainid));
        vm.setEnv("REMOTE_SIGNAL_SERVICE", vm.toString(REMOTE_SIGNAL_SERVICE));
        vm.expectRevert(DeployEtnaDevnet.RemoteSignalServiceMismatch.selector);
        _deployment.deployInboxProxy();

        vm.setEnv(
            "REMOTE_SIGNAL_SERVICE",
            vm.toString(_deployment.l2SignalServiceAddress(L2_CHAIN_ID + 1))
        );
        vm.expectRevert(DeployEtnaDevnet.RemoteSignalServiceMismatch.selector);
        _deployment.deployInboxProxy();
    }

    function test_l2SignalServiceAddress_MatchesTheGenerator() external {
        assertEq(
            _deployment.l2SignalServiceAddress(L2_CHAIN_ID),
            0x1670010000000000000000000000000000000005,
            "167001"
        );
        assertEq(_deployment.l2SignalServiceAddress(167_000), LibL2Addrs.SIGNAL_SERVICE, "mainnet");
        assertEq(
            _deployment.l2SignalServiceAddress(167_013),
            LibL2HoodiAddrs.HOODI_SIGNAL_SERVICE,
            "Hoodi"
        );
        assertEq(
            _deployment.l2SignalServiceAddress(167),
            0x1670000000000000000000000000000000000005,
            "genesis test config"
        );
        vm.expectRevert(DeployEtnaDevnet.RemoteSignalServiceMismatch.selector);
        _deployment.l2SignalServiceAddress(0);
    }

    function test_l2EtnaStakingAddress_MatchesTheGenerator() external {
        assertEq(
            _deployment.l2EtnaStakingAddress(167_001),
            0x1670010000000000000000000000000000010003,
            "167001"
        );
        assertEq(
            _deployment.l2EtnaStakingAddress(167_000),
            0x1670000000000000000000000000000000010003,
            "167000"
        );
        vm.expectRevert(DeployEtnaDevnet.EtnaStakingMismatch.selector);
        _deployment.l2EtnaStakingAddress(0);
    }

    function _RevertWhen_ProofVerifierHasNoCode() private withEnvironment {
        address proxy = _deployProxy();
        vm.setEnv("ETNA_PROOF_VERIFIER", vm.toString(Carol));
        _expectRejectedBeforeBroadcast(proxy, DeployEtnaDevnet.ProofVerifierHasNoCode.selector);
    }

    function _RevertWhen_SignalServiceHasNoCode() private withEnvironment {
        address proxy = _deployProxy();
        vm.setEnv("SIGNAL_SERVICE", vm.toString(Carol));
        _expectRejectedBeforeBroadcast(proxy, DeployEtnaDevnet.SignalServiceHasNoCode.selector);
    }

    function _initCallReadsFallbackKeysAndMinTotalStake() private withEnvironment {
        uint256[] memory pks = new uint256[](2);
        (pks[0], pks[1]) = (1, 2);
        IEtnaInbox.FallbackKey[] memory keys = _keys(pks);
        vm.setEnv("ETNA_FALLBACK_KEYS", string.concat(_hexKey(keys[0]), ",", _hexKey(keys[1])));
        vm.setEnv("ETNA_MIN_TOTAL_STAKE", "1000000000000000000000000000");

        address proxy = _deployProxy();
        _deployment.deployInbox();
        assertEq(EtnaInbox(proxy).fallbackKeysHash(), _fallbackKeysHash(keys), "[K1, K2]");
        assertEq(EtnaInbox(proxy).minTotalStake(), 1e27, "10^27");

        proxy = _deployProxy();
        vm.setEnv("ETNA_FALLBACK_KEYS", string.concat(_hexKey(keys[0]), ",", vm.toString(K1_X)));
        _expectInitRejected(proxy, DeployEtnaDevnet.InvalidFallbackKeyLength.selector);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _hexKey(IEtnaInbox.FallbackKey memory _key) private pure returns (string memory) {
        return vm.toString(abi.encodePacked(_key.ckPrefix, _key.ckX));
    }

    /// @dev Runs `deployInboxProxy()` and exports INBOX_PROXY and SIGNAL_SERVICE.
    function _deployProxy() private returns (address proxy_) {
        address signals;
        (proxy_, signals) = _deployment.deployInboxProxy();
        vm.setEnv("INBOX_PROXY", vm.toString(proxy_));
        vm.setEnv("SIGNAL_SERVICE", vm.toString(signals));
    }

    function _expectRejectedBeforeBroadcast(address _proxy, bytes4 _error) private {
        uint64 nonce = vm.getNonce(_scriptDeployer);
        vm.expectRevert(_error);
        _deployment.deployInbox();
        (VmSafe.CallerMode mode,,) = vm.readCallers();
        assertEq(uint256(mode), uint256(VmSafe.CallerMode.None), "broadcast never started");
        assertEq(vm.getNonce(_scriptDeployer), nonce, "nothing deployed");
        assertEq(
            vm.load(_proxy, bytes32(INITIALIZATION_STATUS_SLOT)), 0, "proxy stays on the bootstrap"
        );
    }

    function _expectInitRejected(address _proxy, bytes4 _error) private {
        address bootstrap = _implementation(_proxy);
        vm.expectRevert(_error);
        _deployment.deployInbox();
        (VmSafe.CallerMode mode,,) = vm.readCallers();
        if (mode == VmSafe.CallerMode.RecurrentBroadcast) vm.stopBroadcast();
        assertEq(_implementation(_proxy), bootstrap, "bootstrap implementation kept");
    }

    function _assertImmutables(EtnaInbox _inbox, address _signals) private view {
        assertEq(_inbox.signalService(), _signals, "SignalService");
        assertEq(_inbox.etnaStaking(), ETNA_STAKING, "EtnaStaking proxy");
        assertEq(_inbox.l2ChainId(), L2_CHAIN_ID, "L2 chain id");
        assertEq(_inbox.maxBatchBlocks(), MAX_BATCH_BLOCKS, "max batch blocks");
        assertEq(_inbox.unsettledLimit(), UNSETTLED_LIMIT, "U");
        assertEq(_inbox.unzenInbox(), address(0), "no Unzen Inbox");
        assertEq(_inbox.etnaForkTime(), 0, "no fork time");
        assertEq(_inbox.genesisSetter(), address(0), "no genesis setter");
    }

    function _assertGenesis(EtnaInbox _inbox, SignalService _signals) private view {
        (uint48 startHeight, bytes32 startHash) = _inbox.etnaStart();
        assertEq(startHeight, 0, "the start is block 0");
        assertEq(startHash, GENESIS_BLOCK_HASH, "genesis hash");
        assertEq(_inbox.configHash(), _configHash(), "config hash");
        assertEq(_inbox.maxAnchorAge(), MAX_ANCHOR_AGE, "maximum anchor age");
        assertEq(_inbox.fallbackKeysHash(), DEFAULT_FALLBACK_KEYS_HASH, "fallback keys [K1]");
        assertEq(_inbox.minTotalStake(), MIN_TOTAL_STAKE, "minTotalStake");
        ICheckpointStore.Checkpoint memory checkpoint = _signals.getCheckpoint(0);
        assertEq(checkpoint.blockHash, 0, "root-only block-0 checkpoint");
        assertEq(checkpoint.stateRoot, GENESIS_STATE_ROOT, "block-0 checkpoint root");
    }

    /// @dev The config hash over the environment's values.
    function _configHash() private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                bytes32("ETNA_CONFIG_V1"),
                uint256(L2_CHAIN_ID),
                ETNA_STAKING,
                uint256(UNSETTLED_LIMIT)
            )
        );
    }

    function _implementation(address _proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(_proxy, _IMPLEMENTATION_SLOT))));
    }
}
