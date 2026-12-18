// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IEtnaInbox } from "src/layer1/etna/iface/IEtnaInbox.sol";
import { EtnaInbox } from "src/layer1/etna/impl/EtnaInbox.sol";
import { IProofVerifier } from "src/layer1/verifiers/IProofVerifier.sol";
import { EssentialContract } from "src/shared/common/EssentialContract.sol";
import { EtnaSignalService } from "src/shared/signal/EtnaSignalService.sol";
import { SignalService } from "src/shared/signal/SignalService.sol";
import { CommonTest } from "test/shared/CommonTest.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// @notice A `land` proof verifier that accepts every proof until it is told to reject.
/// @dev `verifyProof` is a view; tests observe its statement hash with `vm.expectCall`.
contract MockLandProofVerifier is IProofVerifier {
    bool public rejects;
    bytes32 public expectedStatementHash;

    function setRejects(bool _rejects) external {
        rejects = _rejects;
    }

    /// @dev Zero accepts any statement.
    function setExpectedStatementHash(bytes32 _statementHash) external {
        expectedStatementHash = _statementHash;
    }

    function verifyProof(
        uint256 _proposalAge,
        bytes32 _statementHash,
        bytes calldata
    )
        external
        view
    {
        require(!rejects && _proposalAge == 0, ProofRejected());
        require(
            expectedStatementHash == 0 || _statementHash == expectedStatementHash, ProofRejected()
        );
    }

    error ProofRejected();
}

/// @title EtnaInboxTestBase
/// @notice Deploys the Etna contracts in the owner-initialized order.
/// @dev The test contract owns both proxies.
abstract contract EtnaInboxTestBase is CommonTest {
    // ---------------------------------------------------------------
    // Inbox storage slots
    // ---------------------------------------------------------------

    uint256 internal constant RECOVERY_GENERATION_SLOT = 251;
    uint256 internal constant CONFIG_HASH_SLOT = 252;
    uint256 internal constant LAST_CHECKPOINT_HEIGHT_SLOT = 253;
    uint256 internal constant LAST_CHECKPOINT_HASH_SLOT = 254;
    uint256 internal constant FALLBACK_KEYS_HASH_SLOT = 255;
    uint256 internal constant MIN_TOTAL_STAKE_SLOT = 256;
    uint256 internal constant LANDINGS_SLOT = 257;
    uint256 internal constant GENERATIONS_SLOT = 258;
    uint256 internal constant RECOVERY_NONCE_SLOT = 259;
    uint256 internal constant RULES_SCHEDULE_SLOT = 260;
    /// @dev Length here; entries two words each from keccak256(261).
    uint256 internal constant FALLBACK_KEYS_SLOT = 261;
    /// @dev Slots 262-300, the gap, which nothing writes.
    uint256 internal constant FIRST_GAP_SLOT = 262;

    // ---------------------------------------------------------------
    // Deployment parameters
    // ---------------------------------------------------------------

    uint64 internal constant L2_CHAIN_ID = 167_001;
    /// @dev `getConstantAddress(167001, 10003)`.
    address internal constant ETNA_STAKING = 0x1670010000000000000000000000000000010003;
    /// @dev `U`, the maximum number of unsettled L2 blocks.
    uint64 internal constant UNSETTLED_LIMIT = 151_200;
    uint64 internal constant MAX_BATCH_BLOCKS = 1000;
    /// @dev The largest batch whose landing calldata fits one transaction.
    uint64 internal constant MAX_BATCH_BLOCKS_CAP = 12_953;
    address internal constant REMOTE_SIGNAL_SERVICE = address(0xdead);

    // ---------------------------------------------------------------
    // Genesis parameters (`_defaultInitParams`)
    // ---------------------------------------------------------------

    bytes32 internal constant GENESIS_BLOCK_HASH = keccak256("Etna L2 genesis block");
    bytes32 internal constant GENESIS_STATE_ROOT = keccak256("Etna L2 genesis state");
    uint256 internal constant MAX_ANCHOR_AGE = 2 hours;
    /// @dev K1, the compressed key of private key 1.
    uint8 internal constant K1_PREFIX = 0x02;
    bytes32 internal constant K1_X =
        0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798;
    /// @dev Nonzero so that slot 256 shows the write.
    uint256 internal constant MIN_TOTAL_STAKE = 100_000_000 ether;

    bytes32 internal constant FALLBACK_KEYS_TAG = bytes32("ETNA_FALLBACK_KEYS_V1");
    /// @dev The spec literal for [K1].
    bytes32 internal constant DEFAULT_FALLBACK_KEYS_HASH =
        0x9dd1f7298a08cbe8d9579af09f0c713fc35137e6c534a74f8c439b63252f046f;

    MockLandProofVerifier internal landVerifier;
    address internal inboxProxy;
    EtnaSignalService internal signalService;
    EtnaInbox internal inboxImpl;

    function setUp() public virtual override {
        super.setUp();
        landVerifier = new MockLandProofVerifier();
        _deployFreshInbox(_initializeOnSetUp());
    }

    /// @dev If false, the proxy runs `EtnaInbox` with only its owner set.
    function _initializeOnSetUp() internal pure virtual returns (bool) {
        return true;
    }

    function _deployFreshInbox(bool _initialize) internal {
        _deployFreshInbox(_defaultConfig(), _defaultInitParams(), _initialize);
    }

    /// @dev Deploys in the order of `DeployEtnaDevnet`: the SignalService authorizes this test
    /// until the Inbox proxy exists. `_config.signalService` is overwritten with this deployment's
    /// SignalService.
    function _deployFreshInbox(
        IEtnaInbox.Config memory _config,
        IEtnaInbox.InitParams memory _params,
        bool _initialize
    )
        internal
    {
        signalService = _deploySignalService(address(this));
        _config.signalService = address(signalService);
        inboxImpl = _newInboxImpl(_config);
        inboxProxy = address(
            new ERC1967Proxy(address(inboxImpl), abi.encodeCall(EtnaInbox.init, (address(this))))
        );
        EssentialContract(address(signalService))
            .upgradeTo(
                address(new EtnaSignalService(inboxProxy, REMOTE_SIGNAL_SERVICE, address(0), false))
            );
        if (_initialize) _upgradeAndActivate(inboxImpl, _params);
    }

    function _upgradeAndActivate(
        EtnaInbox _impl,
        IEtnaInbox.InitParams memory _params
    )
        internal
    {
        EssentialContract(inboxProxy)
            .upgradeToAndCall(address(_impl), abi.encodeCall(EtnaInbox.activate, (_params)));
    }

    function _deploySignalService(address _inbox) internal returns (EtnaSignalService) {
        EtnaSignalService impl =
            new EtnaSignalService(_inbox, REMOTE_SIGNAL_SERVICE, address(0), false);
        return EtnaSignalService(
            address(
                new ERC1967Proxy(address(impl), abi.encodeCall(SignalService.init, (address(this))))
            )
        );
    }

    function _newInboxImpl(IEtnaInbox.Config memory _config) internal returns (EtnaInbox) {
        return new EtnaInbox(_config);
    }

    function _defaultConfig() internal view returns (IEtnaInbox.Config memory) {
        return IEtnaInbox.Config({
            proofVerifier: address(landVerifier),
            signalService: address(signalService),
            etnaStaking: ETNA_STAKING,
            l2ChainId: L2_CHAIN_ID,
            maxBatchBlocks: MAX_BATCH_BLOCKS,
            unzenInbox: address(0),
            etnaForkTime: 0,
            genesisSetter: address(0),
            unsettledLimit: UNSETTLED_LIMIT,
            maxAnchorAge: MAX_ANCHOR_AGE
        });
    }

    function _defaultInitParams() internal pure returns (IEtnaInbox.InitParams memory) {
        return IEtnaInbox.InitParams({
            genesisBlockHash: GENESIS_BLOCK_HASH,
            genesisStateRoot: GENESIS_STATE_ROOT,
            fallbackKeys: _defaultFallbackKeys(),
            minTotalStake: MIN_TOTAL_STAKE
        });
    }

    function _defaultFallbackKeys() internal pure returns (IEtnaInbox.FallbackKey[] memory keys_) {
        keys_ = new IEtnaInbox.FallbackKey[](1);
        keys_[0] = IEtnaInbox.FallbackKey({ ckPrefix: K1_PREFIX, ckX: K1_X });
    }

    function _keys(uint256[] memory _pks) internal returns (IEtnaInbox.FallbackKey[] memory keys_) {
        keys_ = new IEtnaInbox.FallbackKey[](_pks.length);
        for (uint256 i; i < _pks.length; ++i) {
            (keys_[i].ckPrefix, keys_[i].ckX) = EtnaTestKeys.fallbackKey(_pks[i]);
        }
    }

    /// @dev The keys of private keys 1 to `_count`, sorted as `setFallbackKeys` requires.
    function _sortedKeys(uint256 _count) internal returns (IEtnaInbox.FallbackKey[] memory keys_) {
        uint256[] memory pks = new uint256[](_count);
        for (uint256 i; i < _count; ++i) {
            pks[i] = i + 1;
        }
        keys_ = _keys(pks);
        for (uint256 i = 1; i < _count; ++i) {
            IEtnaInbox.FallbackKey memory key = keys_[i];
            uint256 j = i;
            while (j != 0 && _sortsAfter(keys_[j - 1], key)) {
                keys_[j] = keys_[j - 1];
                --j;
            }
            keys_[j] = key;
        }
    }

    /// @dev By the 33-byte value `ckPrefix ‖ ckX`.
    function _sortsAfter(
        IEtnaInbox.FallbackKey memory _a,
        IEtnaInbox.FallbackKey memory _b
    )
        internal
        pure
        returns (bool)
    {
        return _a.ckPrefix > _b.ckPrefix || (_a.ckPrefix == _b.ckPrefix && _a.ckX > _b.ckX);
    }

    function _fallbackKeysHash(IEtnaInbox.FallbackKey[] memory _entries)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(FALLBACK_KEYS_TAG, _entries));
    }

    /// @dev The five slot 258 words of `_generations[_generation]`.
    function _generationRecord(uint256 _generation)
        internal
        view
        returns (IEtnaInbox.Generation memory record_)
    {
        uint256 slot = uint256(keccak256(abi.encode(_generation, GENERATIONS_SLOT)));
        record_.startHeight = uint256(vm.load(inboxProxy, bytes32(slot)));
        record_.l1BlockNumber = uint256(vm.load(inboxProxy, bytes32(slot + 1)));
        record_.l1Timestamp = uint256(vm.load(inboxProxy, bytes32(slot + 2)));
        record_.fallbackKeysHash = vm.load(inboxProxy, bytes32(slot + 3));
        record_.maxAnchorAge = uint48(uint256(vm.load(inboxProxy, bytes32(slot + 4))));
    }

    /// @dev Upgrades the proxy to an implementation that differs only in `maxAnchorAge`.
    function _upgradeMaxAnchorAge(uint256 _maxAnchorAge) internal {
        EtnaInbox inbox = EtnaInbox(inboxProxy);
        IEtnaInbox.Config memory config = IEtnaInbox.Config({
            proofVerifier: address(landVerifier),
            signalService: inbox.signalService(),
            etnaStaking: inbox.etnaStaking(),
            l2ChainId: inbox.l2ChainId(),
            maxBatchBlocks: inbox.maxBatchBlocks(),
            unzenInbox: inbox.unzenInbox(),
            etnaForkTime: inbox.etnaForkTime(),
            genesisSetter: inbox.genesisSetter(),
            unsettledLimit: inbox.unsettledLimit(),
            maxAnchorAge: _maxAnchorAge
        });
        EssentialContract(inboxProxy).upgradeTo(address(_newInboxImpl(config)));
        assertEq(inbox.maxAnchorAge(), _maxAnchorAge, "upgraded maxAnchorAge");
    }

    /// @dev The start height of the current generation's record.
    function _currentStartHeight() internal view returns (uint256) {
        return _generationRecord(EtnaInbox(inboxProxy).recoveryGeneration()).startHeight;
    }

    /// @dev The packed slot 260 word.
    function _rulesSchedule() internal view returns (IEtnaInbox.RulesSchedule memory) {
        uint256 word = uint256(vm.load(inboxProxy, bytes32(RULES_SCHEDULE_SLOT)));
        return IEtnaInbox.RulesSchedule({
            activeRules: uint48(word),
            nextRules: uint48(word >> 48),
            rulesTime: uint48(word >> 96),
            stopTime: uint48(word >> 144)
        });
    }
}
