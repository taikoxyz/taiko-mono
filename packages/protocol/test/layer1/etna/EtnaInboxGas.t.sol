// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxSwitchTestBase } from "./EtnaInboxSwitchTestBase.sol";
import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { EtnaLandTestBase } from "./EtnaLandTestBase.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { Test } from "forge-std/src/Test.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { Controller } from "src/shared/governance/Controller.sol";

/// @title EtnaInboxGasBase
/// @notice Gas snapshots of the Inbox's entry points on the `EtnaLandTestBase` chain.
/// @dev Snapshots are frame gas before refunds, without intrinsic cost. `setUp` is a separate
/// transaction, so storage starts cold; landing suites land (0, 6] first so the measured landing
/// starts from non-zero checkpoint slots.
abstract contract EtnaInboxGasBase is EtnaLandTestBase {
    /// @dev Frame gas bound, except for 128-key calls, which `EtnaTxGasCapBase` bounds instead.
    uint256 internal constant GAS_LIMIT = 3_000_000;

    /// @dev The checkpoint height when `setUp` bound the measured landing's statement.
    uint256 internal checkpointBefore;

    function _snapshotLastCall(string memory _label) internal returns (uint256 gasUsed_) {
        gasUsed_ = vm.snapshotGasLastCall(_label);
        emit log_named_uint(_label, gasUsed_);
        assertLt(gasUsed_, GAS_LIMIT, _label);
    }

    function _landHonestly(uint256 _p, uint256 _h) internal {
        _bindStatement(_p, _h);
        vm.blobhashes(blobHashes);
        vm.prank(Bob);
        _inbox().land(_input(_p, _h), _leaves(_p, _h), PROOF);
        _assertCheckpoint(_h, bytes32(100 + _h));
    }

    /// @dev Saves the forced inclusions `(_p, _h]` needs and binds the verifier to its statement.
    function _bindStatement(uint256 _p, uint256 _h) internal {
        (, uint48 tail) = _inbox().getForcedInclusionState();
        if (tail < _h / K) _saveForcedInclusions(_h / K - tail);
        IEtnaInbox.LandInput memory input = _input(_p, _h);
        landVerifier.setExpectedStatementHash(
            _statement(input, _inbox().landings(_p), _cutHash(input, _leaves(_p, _h)))
        );
        checkpointBefore = _inbox().lastCheckpoint().height;
    }

    /// @dev `setUp` must have bound the statement with `_bindStatement`.
    function _measureLand(string memory _label, uint256 _p, uint256 _h) internal {
        EtnaInbox target = EtnaInbox(inboxProxy);
        IEtnaInbox.LandInput memory input = _input(_p, _h);
        bytes32[] memory leaves = _leaves(_p, _h);
        bytes memory proof = PROOF;
        vm.blobhashes(blobHashes);
        vm.prank(Bob);
        target.land(input, leaves, proof);
        _snapshotLastCall(_label);

        _assertCheckpoint(_h, bytes32(100 + _h));
        (uint48 head,) = _inbox().getForcedInclusionState();
        assertEq(head, _h / K, "queue head");
        assertEq(_inbox().landings(_h).parentHeight, checkpointBefore, "settled on c");
    }
}

/// @title EtnaInboxLand6BlocksGasTest
/// @notice A 6-block landing with no leaf, from the checkpoint at 6 to 12.
contract EtnaInboxLand6BlocksGasTest is EtnaInboxGasBase {
    function setUp() public override {
        super.setUp();
        _landHonestly(0, 6);
        _bindStatement(6, 12);
    }

    function test_gas_Land6Blocks() external {
        _measureLand("land_6_blocks", 6, 12);
    }
}

/// @title EtnaInboxLand300BlocksGasTest
/// @notice A 300-block landing with 299 leaves, from the checkpoint at 6 to 306.
contract EtnaInboxLand300BlocksGasTest is EtnaInboxGasBase {
    function setUp() public override {
        super.setUp();
        _landHonestly(0, 6);
        _bindStatement(6, 306);
    }

    function test_gas_Land300Blocks() external {
        _measureLand("land_300_blocks_299_leaves", 6, 306);
    }
}

/// @title EtnaInboxLand300FrontierGasTest
/// @notice A 300-block landing from 6 to 306 with c = 156, so the leaf at c is checked against
/// c's landing record.
contract EtnaInboxLand300FrontierGasTest is EtnaInboxGasBase {
    function setUp() public override {
        super.setUp();
        _landHonestly(0, 6);
        _landHonestly(6, 156);
        _bindStatement(6, 306);
    }

    function test_gas_Land300BlocksWithFrontier() external {
        _measureLand("land_300_blocks_frontier_at_150", 6, 306);
    }
}

/// @title EtnaInboxLand3600BlocksGasTest
/// @notice A 3,600-block landing from 6 to 3,606 with `maxBatchBlocks = 3600`.
contract EtnaInboxLand3600BlocksGasTest is EtnaInboxGasBase {
    function setUp() public override {
        super.setUp();
        _upgradeWithMaxBatchBlocks(3600);
        _landHonestly(0, 6);
        _bindStatement(6, 3606);
    }

    function test_gas_Land3600Blocks() external {
        _measureLand("land_3600_blocks_3599_leaves", 6, 3606);
    }
}

/// @title EtnaInboxRecoverGasTest
/// @notice The owner's recovery at c = 6 blanking queued forced inclusion 2.
contract EtnaInboxRecoverGasTest is EtnaInboxGasBase {
    uint256[] internal fiToClear;

    function setUp() public override {
        super.setUp();
        _landHonestly(0, 6);
        vm.roll(block.number + 1);

        fiToClear.push(2);
        assertEq(_inbox().owner(), address(this), "this test is the owner");
        _assertQueue(1, LEAN_FORCED_INCLUSIONS);
    }

    function test_gas_RecoverWithOneBlank() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        uint256[] memory blanks = fiToClear;
        target.recover(0, 6, 0, type(uint256).max, blanks, 0);
        _snapshotLastCall("recover_1_blank");

        assertEq(_inbox().recoveryGeneration(), 1, "generation");
        assertEq(_inbox().getForcedInclusion(2).txHash, keccak256(""), "blanked");
    }
}

/// @title EtnaTxGasCapBase
/// @notice Checks an owner transaction of the Inbox against EIP-7825's 2^24 gas cap, with
/// `DAO_PATH_EXTRA` to spare for the Aragon plugins on the DAO path.
/// @dev `EtnaRecoveryDaoPathGas.t.sol` measures `DAO_PATH_EXTRA` on a mainnet fork; it runs only by
/// hand with `L1_FORK_URL`; re-run it when the recovery payload, fork block or DAO stack changes.
abstract contract EtnaTxGasCapBase is Test {
    uint256 internal constant TX_GAS_CAP = 2 ** 24;

    /// @dev Rounded up from the costliest DAO path step on a mainnet fork at block 26,460,000: the
    /// Emergency Multisig's 16-blank recovery adds 7,163,187 to the controller-only transaction.
    uint256 internal constant DAO_PATH_EXTRA = 7_250_000;

    /// @dev Execution gas left by a 2^24 limit after the intrinsic cost (21,000 + 4 per token).
    function _executionBudget(bytes memory _data) internal pure returns (uint256) {
        uint256 tokens = _tokens(_data);
        require(21_000 + 10 * tokens <= TX_GAS_CAP, "calldata floor above 2^24");
        return TX_GAS_CAP - 21_000 - 4 * tokens;
    }

    /// @dev Transaction gas before refunds, or EIP-7623's floor (21,000 + 10 per token) if higher.
    function _txGas(bytes memory _data, uint256 _execution) internal pure returns (uint256) {
        uint256 tokens = _tokens(_data);
        uint256 standard = 21_000 + 4 * tokens + _execution;
        uint256 floor = 21_000 + 10 * tokens;
        return standard > floor ? standard : floor;
    }

    /// @return txGas_ The transaction's gas before refunds.
    function _assertFitsTxGasCap(
        string memory _label,
        bytes memory _data,
        uint256 _execution
    )
        internal
        returns (uint256 txGas_)
    {
        txGas_ = _txGas(_data, _execution);
        emit log_named_uint(string.concat(_label, "_tx_gas"), txGas_);
        assertLe(txGas_, TX_GAS_CAP, _label);
        emit log_named_uint(string.concat(_label, "_headroom"), TX_GAS_CAP - txGas_);
    }

    function _assertFitsTxGasCapThroughTheDao(
        string memory _label,
        bytes memory _data,
        uint256 _execution
    )
        internal
    {
        uint256 txGas = _txGas(_data, _execution);
        emit log_named_uint(string.concat(_label, "_tx_gas"), txGas);
        assertLe(txGas + DAO_PATH_EXTRA, TX_GAS_CAP, string.concat(_label, " on the DAO path"));
        emit log_named_uint(
            string.concat(_label, "_dao_path_headroom"), TX_GAS_CAP - txGas - DAO_PATH_EXTRA
        );
    }

    /// @dev EIP-7623 calldata tokens: one per zero byte, four per nonzero byte.
    function _tokens(bytes memory _data) private pure returns (uint256 tokens_) {
        for (uint256 i; i < _data.length; ++i) {
            tokens_ += _data[i] == 0 ? 1 : 4;
        }
    }
}

/// @title EtnaFallbackRecoveryGasBase
/// @notice The DAO recovery that sets 128 fallback keys (the most a list holds), then recovers at
/// c = 6 blanking none or all `FI_TO_CLEAR_MEASURED` queued forced inclusions. Shared with
/// `EtnaRecoveryDaoPathGas.t.sol`.
abstract contract EtnaFallbackRecoveryGasBase is EtnaInboxGasBase, EtnaTxGasCapBase {
    /// @dev The longest blank list measured, and the number of forced inclusions queued.
    uint256 internal constant FI_TO_CLEAR_MEASURED = 16;

    function setUp() public virtual override {
        super.setUp();
        _landHonestly(0, 6);
        (uint48 head, uint48 tail) = _inbox().getForcedInclusionState();
        _saveForcedInclusions(head + FI_TO_CLEAR_MEASURED - tail);
        _assertQueue(head, head + FI_TO_CLEAR_MEASURED);
    }

    /// @dev Reads the Inbox, so only `setUp` calls it (the measured call must find slots cold).
    function _recoveryActions(uint256 _blanks)
        internal
        returns (Controller.Action[] memory actions_)
    {
        EtnaInbox inbox = _inbox();
        (uint48 head,) = inbox.getForcedInclusionState();
        uint256[] memory fiToClear = new uint256[](_blanks);
        for (uint256 i; i < _blanks; ++i) {
            fiToClear[i] = head + i;
        }
        actions_ = new Controller.Action[](2);
        actions_[0] = Controller.Action({
            target: inboxProxy,
            value: 0,
            data: abi.encodeCall(EtnaInbox.setFallbackKeys, (_sortedKeys(128)))
        });
        actions_[1] = Controller.Action({
            target: inboxProxy,
            value: 0,
            data: abi.encodeCall(
                EtnaInbox.recover,
                (
                    inbox.recoveryGeneration(),
                    inbox.lastCheckpoint().height,
                    inbox.recoveryNonce(),
                    type(uint256).max,
                    fiToClear,
                    0
                )
            )
        });
    }

    function _assertRecovered(uint256 _blanks) internal {
        bytes32 keysHash = _fallbackKeysHash(_sortedKeys(128));
        EtnaInbox inbox = _inbox();
        assertEq(inbox.recoveryGeneration(), 1, "recovered");
        assertEq(inbox.fallbackKeysHash(), keysHash, "the 128 keys");
        assertEq(inbox.origins(1).fallbackKeysHash, keysHash, "the new origin records them");
        (uint48 head, uint48 tail) = inbox.getForcedInclusionState();
        assertEq(tail - head, FI_TO_CLEAR_MEASURED, "the queue kept");
        for (uint48 i = head; i < tail; ++i) {
            assertEq(
                inbox.getForcedInclusion(i).txHash == keccak256(""),
                i < head + _blanks,
                "only the listed entries blanked"
            );
        }
    }
}

/// @title EtnaInboxFallbackRecoveryGasTest
/// @notice The recovery of `EtnaFallbackRecoveryGasBase` sent straight to a `MainnetDAOController`
/// owning the Inbox: a fast regression without a fork.
contract EtnaInboxFallbackRecoveryGasTest is EtnaFallbackRecoveryGasBase {
    MainnetDAOController internal controller;

    bytes internal noBlankData;
    bytes internal sixteenBlanksData;

    function setUp() public override {
        super.setUp();
        controller = MainnetDAOController(
            payable(address(
                    new ERC1967Proxy(
                        address(new MainnetDAOController()),
                        abi.encodeCall(MainnetDAOController.init, (address(this)))
                    )
                ))
        );
        EssentialContract(inboxProxy).transferOwnership(address(controller));
        controller.acceptOwnershipOf(inboxProxy);
        assertEq(_inbox().owner(), address(controller), "the controller owns the Inbox");

        noBlankData = _executeCall(0);
        sixteenBlanksData = _executeCall(FI_TO_CLEAR_MEASURED);
    }

    function test_gas_Set128FallbackKeysThenRecoverThroughTheControllerWithNoBlank() external {
        _measureRecovery("controller_set_128_keys_recover_no_blank", noBlankData, 0);
    }

    function test_gas_Set128FallbackKeysThenRecoverThroughTheControllerWithSixteenBlanks()
        external
    {
        _measureRecovery(
            "controller_set_128_keys_recover_16_blanks", sixteenBlanksData, FI_TO_CLEAR_MEASURED
        );
    }

    function _executeCall(uint256 _blanks) private returns (bytes memory) {
        return abi.encodeCall(MainnetDAOController.execute, (abi.encode(_recoveryActions(_blanks))));
    }

    function _measureRecovery(
        string memory _label,
        bytes memory _data,
        uint256 _blanks
    )
        private
    {
        address target = address(controller);
        uint256 budget = _executionBudget(_data);
        (bool ok,) = target.call{ gas: budget }(_data);
        uint256 gasUsed = vm.snapshotGasLastCall(_label);

        assertTrue(ok, "succeeds with a 2^24 gas limit");
        emit log_named_uint(_label, gasUsed);
        _assertFitsTxGasCapThroughTheDao(_label, _data, gasUsed);
        _assertRecovered(_blanks);
    }
}

/// @title EtnaInboxForcedInclusionGasTest
/// @notice Saving a forced inclusion behind the three queued ones, and sweeping their fees.
/// @dev The fee recipient already exists, so the sweep is not charged for creating it.
contract EtnaInboxForcedInclusionGasTest is EtnaInboxGasBase {
    /// @dev About the size of a signed EIP-1559 ETH transfer.
    uint256 private constant _FORCED_TX_BYTES = 120;

    bytes internal forcedTx;
    uint256 internal forcedInclusionFee;
    uint256 internal feesWei;

    function setUp() public override {
        super.setUp();
        vm.deal(PROTOCOL_FEE_RECIPIENT, 1);
        forcedTx = new bytes(_FORCED_TX_BYTES);
        for (uint256 i; i < _FORCED_TX_BYTES; ++i) {
            forcedTx[i] = bytes1(uint8(i + 1));
        }
        forcedInclusionFee = uint256(_inbox().getCurrentForcedInclusionFee()) * 1 gwei;
        feesWei = inboxProxy.balance;
        assertGt(feesWei, 0, "the forced inclusion fees");
        _assertQueue(0, LEAN_FORCED_INCLUSIONS);
    }

    function test_gas_SaveForcedInclusion() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        bytes memory txBytes = forcedTx;
        uint256 fee = forcedInclusionFee;
        vm.prank(Alice);
        target.saveForcedInclusion{ value: fee }(txBytes);
        _snapshotLastCall("save_forced_inclusion");
        _assertQueue(0, LEAN_FORCED_INCLUSIONS + 1);
        assertEq(
            _inbox().getForcedInclusion(uint48(LEAN_FORCED_INCLUSIONS)).txHash, keccak256(txBytes)
        );
    }

    function test_gas_SweepProtocolFees() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        vm.prank(Carol);
        target.sweepProtocolFees();
        _snapshotLastCall("sweep");
        assertEq(inboxProxy.balance, 0, "swept");
        assertEq(PROTOCOL_FEE_RECIPIENT.balance, feesWei + 1, "to the treasury");
    }
}

/// @title EtnaInboxLandFromStartGasTest
/// @notice The first landing (0, 6] on a new network, with queue head 0 throughout.
contract EtnaInboxLandFromStartGasTest is EtnaInboxGasBase {
    function setUp() public override {
        super.setUp();
        IEtnaInbox.LandInput memory input = _input(0, 6);
        landVerifier.setExpectedStatementHash(
            _statement(input, _inbox().landings(0), _cutHash(input, _leaves(0, 6)))
        );
    }

    function _cut(uint256 _x) internal pure override returns (bytes32, bytes32, uint256) {
        return (bytes32(100 + _x), _x == 0 ? bytes32(0) : bytes32(200 + _x), 0);
    }

    function test_gas_LandFromStart() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        IEtnaInbox.LandInput memory input = _input(0, 6);
        bytes32[] memory leaves = _leaves(0, 6);
        bytes memory proof = PROOF;
        vm.blobhashes(blobHashes);
        vm.prank(Bob);
        target.land(input, leaves, proof);
        _snapshotLastCall("land_6_blocks_from_start");
        _assertCheckpoint(6, bytes32(uint256(106)));
    }
}

/// @title EtnaInboxLandFromUnzenStartGasTest
/// @notice The first landing (S, S + 6] on a switching network; it reads no Unzen state.
contract EtnaInboxLandFromUnzenStartGasTest is EtnaInboxSwitchTestBase {
    function setUp() public override {
        super.setUp();
        _writeStart();
        IEtnaInbox.LandInput memory input = _input(S, S + 6);
        landVerifier.setExpectedStatementHash(
            _statement(input, _inbox().landings(S), _cutHash(input, _leaves(S, S + 6)))
        );
    }

    function test_gas_LandFromUnzenStart() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        IEtnaInbox.LandInput memory input = _input(S, S + 6);
        bytes32[] memory leaves = _leaves(S, S + 6);
        bytes memory proof = PROOF;
        vm.blobhashes(blobHashes);
        vm.prank(Bob);
        target.land(input, leaves, proof);
        uint256 gasUsed = vm.snapshotGasLastCall("land_6_blocks_from_unzen_start");
        emit log_named_uint("land_6_blocks_from_unzen_start", gasUsed);
        _assertCheckpoint(S + 6, bytes32(100 + S + 6));
    }
}

/// @title EtnaInboxSetOriginGasTest
/// @notice The origin multisig's start write, with Unzen finalized up to S.
contract EtnaInboxSetOriginGasTest is EtnaInboxSwitchTestBase {
    function setUp() public override {
        super.setUp();
        _finalizeUnzen();
        vm.warp(FORK_TIME);
    }

    function test_gas_SetOrigin() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        uint48 s = uint48(S);
        vm.prank(ORIGIN_MULTISIG);
        target.setOrigin(s);
        uint256 gasUsed = vm.snapshotGasLastCall("set_origin");
        emit log_named_uint("set_origin", gasUsed);
        _assertCheckpoint(S, _startHash());
    }
}

/// @title EtnaInboxScheduleRulesGasTest
/// @notice The owner scheduling ruleset 1 from slot 293's initial zero.
contract EtnaInboxScheduleRulesGasTest is EtnaInboxGasBase {
    function test_gas_ScheduleRules() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        uint48 time = uint48(block.timestamp + MAX_ANCHOR_AGE);
        target.scheduleRules(0, 1, time);
        _snapshotLastCall("schedule_rules");
        assertEq(_inbox().rulesSchedule().nextRules, 1, "scheduled");
    }
}

/// @title EtnaInboxFallbackKeysGasTest
/// @notice The owner replacing [K1] with [K2], and with 128 keys (the most a list holds).
contract EtnaInboxFallbackKeysGasTest is EtnaInboxGasBase {
    bytes internal oneKeyData;
    bytes32 internal oneKeyHash;
    bytes internal keys128Data;
    bytes32 internal keys128Hash;

    function setUp() public override {
        super.setUp();
        uint256[] memory pks = new uint256[](1);
        pks[0] = 2;
        IEtnaInbox.FallbackKey[] memory keys = _keys(pks);
        oneKeyData = abi.encodeCall(EtnaInbox.setFallbackKeys, (keys));
        oneKeyHash = _fallbackKeysHash(keys);

        keys = _sortedKeys(128);
        keys128Data = abi.encodeCall(EtnaInbox.setFallbackKeys, (keys));
        keys128Hash = _fallbackKeysHash(keys);
        assertEq(_inbox().fallbackKeysHash(), DEFAULT_FALLBACK_KEYS_HASH, "init stored [K1]");
    }

    function test_gas_SetFallbackKeys1() external {
        uint256 gasUsed = _measureSetFallbackKeys("set_fallback_keys_1", oneKeyData, oneKeyHash);
        assertLt(gasUsed, GAS_LIMIT, "set_fallback_keys_1");
    }

    function test_gas_SetFallbackKeys128() external {
        _measureSetFallbackKeys("set_fallback_keys_128", keys128Data, keys128Hash);
    }

    function _measureSetFallbackKeys(
        string memory _label,
        bytes memory _data,
        bytes32 _hash
    )
        private
        returns (uint256 gasUsed_)
    {
        address target = inboxProxy;
        (bool ok,) = target.call(_data);
        gasUsed_ = vm.snapshotGasLastCall(_label);

        assertTrue(ok, _label);
        emit log_named_uint(_label, gasUsed_);
        assertEq(_inbox().fallbackKeysHash(), _hash, "the new list");
    }
}

/// @title EtnaInboxSetMinTotalStakeGasTest
/// @notice The owner doubling the `minTotalStake` that `init` stored.
contract EtnaInboxSetMinTotalStakeGasTest is EtnaInboxGasBase {
    function test_gas_SetMinTotalStake() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        uint256 value = 2 * MIN_TOTAL_STAKE;
        target.setMinTotalStake(value);
        uint256 gasUsed = vm.snapshotGasLastCall("set_min_total_stake");

        emit log_named_uint("set_min_total_stake", gasUsed);
        assertLt(gasUsed, GAS_LIMIT, "set_min_total_stake");
        assertEq(_inbox().minTotalStake(), value, "the new threshold");
    }
}

/// @title EtnaInboxInit128KeysGasTest
/// @notice The upgrade from the bootstrap implementation that calls `init` with 128 keys, sent
/// alone through the DAO. The switch proposal carrying it with other actions is not measured.
contract EtnaInboxInit128KeysGasTest is EtnaInboxTestBase, EtnaTxGasCapBase {
    bytes internal initData;
    bytes32 internal keysHash;

    function setUp() public override {
        super.setUp();
        IEtnaInbox.InitParams memory params = _defaultInitParams();
        params.fallbackKeys = _sortedKeys(128);
        keysHash = _fallbackKeysHash(params.fallbackKeys);
        initData = abi.encodeCall(
            EtnaInbox.upgradeToAndCall,
            (address(inboxImpl), abi.encodeCall(EtnaInbox.init, (params)))
        );
    }

    function _initializeOnSetUp() internal pure override returns (bool) {
        return false;
    }

    function test_gas_Init128Keys() external {
        address target = inboxProxy;
        bytes memory data = initData;
        uint256 budget = _executionBudget(data);
        (bool ok,) = target.call{ gas: budget }(data);
        uint256 gasUsed = vm.snapshotGasLastCall("init_128_keys");

        assertTrue(ok, "succeeds with a 2^24 gas limit");
        emit log_named_uint("init_128_keys", gasUsed);
        _assertFitsTxGasCapThroughTheDao("init_128_keys", data, gasUsed);
        EtnaInbox inbox = EtnaInbox(inboxProxy);
        assertEq(inbox.fallbackKeysHash(), keysHash, "the 128 keys");
        assertEq(inbox.origins(0).fallbackKeysHash, keysHash, "the start write records them");
    }
}

contract EtnaRecoveryNonceGasTest is EtnaInboxTestBase {
    function test_gas_InvalidateRecoveryNonce() external {
        EtnaInbox target = EtnaInbox(inboxProxy);
        target.invalidateRecoveryNonce(0);
        uint256 gasUsed = vm.snapshotGasLastCall("invalidate_recovery_nonce");
        emit log_named_uint("invalidate_recovery_nonce", gasUsed);
        assertLt(gasUsed, 3_000_000);
        assertEq(target.recoveryNonce(), 1);
    }
}
