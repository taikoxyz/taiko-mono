// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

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
/// transaction, so storage starts cold.
abstract contract EtnaInboxGasBase is EtnaLandTestBase {
    function _landHonestly(uint256 _p, uint256 _h) internal {
        _bindStatement(_p, _h);
        vm.blobhashes(blobHashes);
        vm.prank(Bob);
        _inbox().land(_input(_p, _h), _leaves(_p, _h), PROOF);
        _assertCheckpoint(_h, bytes32(100 + _h));
    }

    /// @dev Binds the verifier to its statement.
    function _bindStatement(uint256 _p, uint256 _h) internal {
        IEtnaInbox.LandInput memory input = _input(_p, _h);
        landVerifier.setExpectedStatementHash(
            _statement(input, _inbox().landings(_p), _cutHash(input, _leaves(_p, _h)))
        );
    }
}

/// @title EtnaTxGasCapBase
/// @notice Checks an owner transaction of the Inbox against EIP-7825's 2^24 gas cap.
abstract contract EtnaTxGasCapBase is Test {
    uint256 internal constant TX_GAS_CAP = 2 ** 24;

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

    /// @dev EIP-7623 calldata tokens: one per zero byte, four per nonzero byte.
    function _tokens(bytes memory _data) private pure returns (uint256 tokens_) {
        for (uint256 i; i < _data.length; ++i) {
            tokens_ += _data[i] == 0 ? 1 : 4;
        }
    }
}

/// @title EtnaFallbackRecoveryGasBase
/// @notice The DAO recovery that sets 128 fallback keys (the most a list holds), then recovers at
/// c = 6.
abstract contract EtnaFallbackRecoveryGasBase is EtnaInboxGasBase, EtnaTxGasCapBase {
    function setUp() public virtual override {
        super.setUp();
        _landHonestly(0, 6);
    }

    /// @dev Reads the Inbox, so only `setUp` calls it (the measured call must find slots cold).
    function _recoveryActions() internal returns (Controller.Action[] memory actions_) {
        EtnaInbox inbox = _inbox();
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
                    0
                )
            )
        });
    }

    function _assertRecovered() internal {
        bytes32 keysHash = _fallbackKeysHash(_sortedKeys(128));
        EtnaInbox inbox = _inbox();
        assertEq(inbox.recoveryGeneration(), 1, "recovered");
        assertEq(inbox.fallbackKeysHash(), keysHash, "the 128 keys");
        assertEq(
            _generationRecord(1).fallbackKeysHash, keysHash, "the new generation record holds them"
        );
    }
}

/// @title EtnaInboxFallbackRecoveryGasTest
/// @notice The recovery of `EtnaFallbackRecoveryGasBase` sent straight to a `MainnetDAOController`
/// owning the Inbox: a fast regression without a fork.
contract EtnaInboxFallbackRecoveryGasTest is EtnaFallbackRecoveryGasBase {
    MainnetDAOController internal controller;

    bytes internal recoveryData;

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

        recoveryData =
            abi.encodeCall(MainnetDAOController.execute, (abi.encode(_recoveryActions())));
    }

    function test_gas_Set128FallbackKeysThenRecoverThroughTheController() external {
        string memory label = "controller_set_128_keys_recover";
        bytes memory data = recoveryData;
        address target = address(controller);
        uint256 budget = _executionBudget(data);
        (bool ok,) = target.call{ gas: budget }(data);
        uint256 gasUsed = vm.snapshotGasLastCall(label);

        assertTrue(ok, "succeeds with a 2^24 gas limit");
        emit log_named_uint(label, gasUsed);
        _assertFitsTxGasCap(label, data, gasUsed);
        _assertRecovered();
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
        _assertFitsTxGasCap("init_128_keys", data, gasUsed);
        EtnaInbox inbox = EtnaInbox(inboxProxy);
        assertEq(inbox.fallbackKeysHash(), keysHash, "the 128 keys");
        assertEq(_generationRecord(0).fallbackKeysHash, keysHash, "the start write records them");
    }
}
