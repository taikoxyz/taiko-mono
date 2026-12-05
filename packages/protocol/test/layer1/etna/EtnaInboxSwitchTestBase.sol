// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaInboxTestBase } from "./EtnaInboxTestBase.sol";
import { EtnaLandTestBase } from "./EtnaLandTestBase.sol";
import { MockUnzenInbox } from "./MockUnzenInbox.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { ICheckpointStore } from "src/shared/signal/ICheckpointStore.sol";

/// @title EtnaInboxSwitchTestBase
/// @notice An Inbox on a network that switches from Unzen (SWITCH.md), initialized with a mock
/// Unzen Inbox, its start not yet written.
abstract contract EtnaInboxSwitchTestBase is EtnaLandTestBase {
    /// @dev The Etna start, the last Unzen block.
    uint256 internal constant S = 1000;

    uint48 internal constant FORK_TIME = 1_000_000;

    address internal constant ORIGIN_MULTISIG = address(0x5AFE);

    /// @dev `ETNA_FORK_TIME - PROPOSE_MARGIN` with a 12 s margin.
    uint48 internal constant PROPOSE_CUTOFF = FORK_TIME - 12;

    MockUnzenInbox internal unzen;

    function setUp() public virtual override {
        EtnaInboxTestBase.setUp();
        unzen = new MockUnzenInbox();
        inboxImpl = _newInboxImpl(_switchConfig());
        _upgradeAndInit(inboxImpl, _switchInitParams());
        vm.roll(LEAN_REFERENCE_BLOCK + 1);
        _setReference(LEAN_REFERENCE_BLOCK, LEAN_REFERENCE_HASH);
        _setBlobCount(2);
    }

    /// @dev The base's chain with forced inclusion head and the start's Comet hash zero.
    function _cut(uint256 _x)
        internal
        pure
        virtual
        override
        returns (bytes32 el_, bytes32 comet_, uint256 head_)
    {
        return (bytes32(100 + _x), _x == S ? bytes32(0) : bytes32(200 + _x), 0);
    }

    function _switchConfig() internal view returns (IEtnaInbox.Config memory config_) {
        config_ = _defaultConfig();
        (config_.unzenInbox, config_.etnaForkTime, config_.originMultisig) =
            (address(unzen), FORK_TIME, ORIGIN_MULTISIG);
    }

    function _switchInitParams() internal pure returns (IEtnaInbox.InitParams memory params_) {
        params_ = _defaultInitParams();
        (params_.genesisBlockHash, params_.genesisStateRoot) = (0, 0);
    }

    function _startHash() internal pure returns (bytes32 hash_) {
        (hash_,,) = _cut(S);
    }

    function _startStateRoot() internal pure returns (bytes32) {
        return _stateRoot(S);
    }

    function _writeStart() internal {
        _finalizeUnzen();
        vm.warp(FORK_TIME);
        vm.prank(ORIGIN_MULTISIG);
        _inbox().setOrigin(uint48(S));
    }

    /// @dev Closes Unzen proposals and finalizes 1 to 7 up to S. Only before the start write,
    /// which closes the checkpoint forwarder.
    function _finalizeUnzen() internal {
        unzen.setProposeCutoff(PROPOSE_CUTOFF);
        unzen.setCoreState(8, 7, _startHash());
        _saveUnzenCheckpoint(_startHash(), _startStateRoot());
    }

    function _saveUnzenCheckpoint(bytes32 _blockHash, bytes32 _stateRoot) internal {
        _forwardUnzenCheckpoint(S, _blockHash, _stateRoot);
    }

    /// @dev Calls the Inbox's `saveCheckpoint` as the Unzen Inbox's `prove` does.
    function _forwardUnzenCheckpoint(
        uint256 _height,
        bytes32 _blockHash,
        bytes32 _stateRoot
    )
        internal
    {
        vm.prank(address(unzen));
        EtnaInbox(inboxProxy)
            .saveCheckpoint(
                ICheckpointStore.Checkpoint({
                    blockNumber: uint48(_height), blockHash: _blockHash, stateRoot: _stateRoot
                })
            );
    }
}
