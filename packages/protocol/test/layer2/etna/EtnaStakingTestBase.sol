// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaVoteKeys } from "./EtnaVoteKeys.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { TestERC20 } from "test/mocks/TestERC20.sol";
import { CommonTest } from "test/shared/CommonTest.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";
import { LibEtnaVectors } from "test/shared/etna/LibEtnaVectors.sol";

/// @title EtnaStakingTestBase
/// @notice Deploys a staking proxy on chain 167001 with the reference parameters, staking a
/// mintable stand-in for the bridged TAIKO token.
/// @dev `_fund` mints, so a test may stake more than TAIKO's 10^27 supply.
abstract contract EtnaStakingTestBase is CommonTest {
    /// @dev The ERC-7201 base slot T of `taiko.etna.staking`.
    bytes32 internal constant T =
        0x5cfa9ae4fa3ccb6db5189dbaff84335bb566ebd2f7442638272a1d81ccb19e00;

    uint256 internal constant L2_CHAIN_ID = 167_001;

    /// @dev The base's parameters; MIN_STAKE is above the reference 1,000,000 TAIKO.
    uint256 internal constant L1_CHAIN_ID = 1;
    address internal constant INBOX = 0x1111111111111111111111111111111111111111;
    uint256 internal constant MIN_STAKE = 7_812_500 ether;
    uint256 internal constant VP_UNIT = 1e9;
    uint256 internal constant N_MAX = 128;
    uint256 internal constant MISS_LIMIT = 3600;
    uint256 internal constant MISS_SLASH_BPS = 1000;
    uint256 internal constant MISS_RELEASE_LIMIT = 10_800;
    uint256 internal constant WITHDRAWAL_DELAY = 302_529;
    uint256 internal constant SLASH_BOUNTY_BPS = 1000;
    address internal constant SLASH_SINK = address(0x5151);
    uint256 internal constant FORFEIT_BPS = 1000;

    /// @dev The staking owner, the DAO's execution address on L2.
    address internal constant STAKING_OWNER = address(0xDA0);

    /// @dev The `exitHeight` of a bond with no exit set.
    uint48 internal constant NO_EXIT = type(uint48).max;

    uint256 internal constant BLOCK_START_GAS = 40_000_000;
    address internal constant SYSTEM_CALLER = 0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE;

    TestERC20 internal token;
    EtnaStaking internal staking;

    function setUp() public virtual override {
        super.setUp();
        vm.chainId(L2_CHAIN_ID);
        token = new TestERC20("Bridged Taiko Token", "TAIKO");
        staking = _deploy(_config());
    }

    function _config() internal view virtual returns (IEtnaStaking.Config memory) {
        return IEtnaStaking.Config({
            token: address(token),
            l1ChainId: L1_CHAIN_ID,
            inbox: INBOX,
            vpUnit: VP_UNIT,
            nMax: N_MAX,
            missLimit: MISS_LIMIT,
            missSlashBps: MISS_SLASH_BPS,
            missReleaseLimit: MISS_RELEASE_LIMIT,
            withdrawalDelay: WITHDRAWAL_DELAY,
            slashBountyBps: SLASH_BOUNTY_BPS,
            slashSink: SLASH_SINK,
            forfeitBps: FORFEIT_BPS,
            registrar: address(0)
        });
    }

    /// @dev The minStake `_deploy(_cfg)` initializes, `setUp`'s deployment included.
    function _minStake() internal view virtual returns (uint256) {
        return MIN_STAKE;
    }

    function _deploy(IEtnaStaking.Config memory _cfg) internal returns (EtnaStaking) {
        return _deploy(_cfg, _minStake());
    }

    /// @dev Deploys `_cfg` behind a proxy owned by `STAKING_OWNER` and initialized with
    /// `_minStakeValue`.
    function _deploy(
        IEtnaStaking.Config memory _cfg,
        uint256 _minStakeValue
    )
        internal
        returns (EtnaStaking)
    {
        return EtnaStaking(
            address(
                new ERC1967Proxy(
                    address(new EtnaStaking(_cfg)),
                    abi.encodeCall(EtnaStaking.init, (STAKING_OWNER, _minStakeValue))
                )
            )
        );
    }

    /// @dev Sets minStake from the staking owner.
    function _setMinStake(uint256 _value) internal {
        vm.prank(STAKING_OWNER);
        staking.setMinStake(_value);
    }

    /// @dev Allows the key of `_pk` from the staking registrar.
    function _allowKey(uint256 _pk) internal {
        address ckAddr = EtnaTestKeys.ckAddr(_pk);
        vm.prank(staking.registrar());
        staking.setKeyAllowed(ckAddr, true);
    }

    /// @dev Upgrades `staking` to an implementation that differs from `_config()` only in `registrar`.
    function _upgradeRegistrar(address _registrar) internal {
        IEtnaStaking.Config memory cfg = _config();
        cfg.registrar = _registrar;
        address next = address(new EtnaStaking(cfg));
        vm.prank(STAKING_OWNER);
        staking.upgradeTo(next);
    }

    /// @dev Mints `_amount` to `_staker`, who approves `staking` for any amount.
    function _fund(address _staker, uint256 _amount) internal {
        token.mint(_staker, _amount);
        vm.prank(_staker);
        token.approve(address(staking), type(uint256).max);
    }

    /// @dev Funds `_owner` and registers the key of `_pk` with `_amount`.
    function _register(
        uint256 _pk,
        address _owner,
        uint256 _amount
    )
        internal
        returns (uint256 bondId_)
    {
        _fund(_owner, _amount);
        bytes memory publicKey = EtnaTestKeys.publicKey(_pk);
        bytes memory pop = EtnaVoteKeys.popSig(_pk, staking, _owner);
        vm.prank(_owner);
        bondId_ = staking.register(publicKey, _amount, pop);
    }

    /// @dev Returns the raw key-to-seat word of `_ckAddr`, at keccak256(abi.encode(ckAddr, T + 2)).
    function _keySeatWord(address _ckAddr) internal view returns (bytes32) {
        return vm.load(address(staking), keccak256(abi.encode(_ckAddr, uint256(T) + 2)));
    }

    /// @dev Returns bond `_bondId`'s lifetime forfeiture flag, at keccak256(abi.encode(id, T + 399)).
    function _forfeited(uint256 _bondId) internal view returns (bool) {
        return
            vm.load(address(staking), keccak256(abi.encode(_bondId, uint256(T) + 399)))
                != bytes32(0);
    }

    /// @dev Returns the bond count, the word at T + 261.
    function _bondCount() internal view returns (uint256) {
        return uint256(vm.load(address(staking), bytes32(uint256(T) + 261)));
    }

    /// @dev Returns the generation `onBlockStart` last stored, bits 128 to 175 of the word at
    /// T + 398.
    function _lastGeneration() internal view returns (uint48) {
        return uint48(uint256(vm.load(address(staking), bytes32(uint256(T) + 398))) >> 128);
    }

    function _requestExit(uint256 _bondId) internal {
        vm.prank(staking.bondAt(_bondId).owner);
        staking.requestExit(_bondId);
    }

    /// @dev Rolls one block, then makes that block's block-start call from the system caller.
    function _blockStart(uint48 _generation, uint128 _missBitmap) internal {
        vm.roll(block.number + 1);
        vm.prank(SYSTEM_CALLER);
        staking.onBlockStart{ gas: BLOCK_START_GAS }(_generation, _missBitmap);
    }

    /// @dev The names of the `votes.cases` vectors, in order.
    function _voteNames(string memory _j) internal view returns (string[] memory names_) {
        names_ = new string[](LibEtnaVectors.lengthAt(_j, ".votes.cases"));
        for (uint256 i; i < names_.length; ++i) {
            names_[i] = LibEtnaVectors.stringAt(
                _j, string.concat(LibEtnaVectors.itemAt(".votes.cases", i), "name")
            );
        }
    }

    function _vectorVote(
        string memory _j,
        string[] memory _names,
        string memory _name
    )
        internal
        pure
        returns (IEtnaStaking.Vote memory v_)
    {
        uint256 i;
        while (i < _names.length && keccak256(bytes(_names[i])) != keccak256(bytes(_name))) {
            ++i;
        }
        require(i < _names.length, string.concat("no vote case named ", _name));
        string memory p = LibEtnaVectors.itemAt(".votes.cases", i);
        string memory q = string.concat(p, "vote.");
        v_.voteType = uint8(LibEtnaVectors.uintAt(_j, string.concat(q, "voteType")));
        v_.height = uint64(LibEtnaVectors.uintAt(_j, string.concat(q, "height")));
        v_.round = uint32(LibEtnaVectors.uintAt(_j, string.concat(q, "round")));
        v_.blockHash = LibEtnaVectors.bytesAt(_j, string.concat(q, "blockHash"));
        v_.partsTotal = uint32(LibEtnaVectors.uintAt(_j, string.concat(q, "partsTotal")));
        v_.partsHash = LibEtnaVectors.bytesAt(_j, string.concat(q, "partsHash"));
        // The staking contract takes the int64 seconds as their two's-complement pattern.
        v_.timestampSeconds =
            uint64(LibEtnaVectors.uintAt(_j, string.concat(q, "timestampSecondsU64")));
        v_.timestampNanos = uint32(LibEtnaVectors.uintAt(_j, string.concat(q, "timestampNanos")));
        v_.signature = LibEtnaVectors.bytesAt(_j, string.concat(p, "signature"));
    }

    /// @dev `keccak256(abi.encode(uint256(keccak256(_namespace)) - 1)) & ~0xff`.
    function _erc7201(string memory _namespace) internal pure returns (bytes32) {
        return
            keccak256(abi.encode(uint256(keccak256(bytes(_namespace))) - 1))
                & ~bytes32(uint256(0xff));
    }

    function _assertSeatOfBond(
        uint256 _bondId,
        bool _holdsSeat,
        uint8 _seat,
        string memory _label
    )
        internal
        view
    {
        IEtnaStaking.Bond memory bond = staking.bondAt(_bondId);
        assertEq(bond.holdsSeat, _holdsSeat, string.concat(_label, ": holdsSeat"));
        assertEq(bond.holdsSeat ? bond.seat : 0, _seat, string.concat(_label, ": seat"));
    }

    function _assertBondInSeat(
        uint8 _seat,
        bool _occupied,
        uint256 _bondId,
        string memory _label
    )
        internal
        view
    {
        (bool occupied, uint256 bondId) = staking.bondInSeat(_seat);
        assertEq(occupied, _occupied, string.concat(_label, ": occupied"));
        assertEq(bondId, _bondId, string.concat(_label, ": bond id"));
    }

    function _assertBondForKey(
        address _ckAddr,
        bool _registered,
        uint256 _bondId,
        string memory _label
    )
        internal
        view
    {
        (bool registered, uint256 bondId) = staking.bondForKey(_ckAddr);
        assertEq(registered, _registered, string.concat(_label, ": registered"));
        assertEq(bondId, _bondId, string.concat(_label, ": bond id"));
    }
}
