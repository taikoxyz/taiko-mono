// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { EtnaStakingTestBase } from "./EtnaStakingTestBase.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { EtnaStaking } from "src/layer2/etna/EtnaStaking.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";

contract EtnaStakingConstructorTest is EtnaStakingTestBase {
    // ---------------------------------------------------------------
    // constructor
    // ---------------------------------------------------------------

    function test_constructor_SetsTheImmutableViews() external view {
        assertEq(staking.token(), address(token), "token");
        assertEq(staking.l1ChainId(), L1_CHAIN_ID, "l1 chain id");
        assertEq(staking.inbox(), INBOX, "inbox");
        assertEq(staking.vpUnit(), VP_UNIT, "vp unit");
        assertEq(staking.nMax(), N_MAX, "n max");
        assertEq(staking.missLimit(), MISS_LIMIT, "miss limit");
        assertEq(staking.missSlashBps(), MISS_SLASH_BPS, "miss slash bps");
        assertEq(staking.missReleaseLimit(), MISS_RELEASE_LIMIT, "miss release limit");
        assertEq(staking.withdrawalDelay(), WITHDRAWAL_DELAY, "withdrawal delay");
        assertEq(staking.slashBountyBps(), SLASH_BOUNTY_BPS, "slash bounty bps");
        assertEq(staking.slashSink(), SLASH_SINK, "slash sink");
        assertEq(staking.forfeitBps(), FORFEIT_BPS, "forfeit bps");
        assertEq(staking.registrar(), address(0), "registrar");
        assertEq(staking.NO_EXIT(), 2 ** 48 - 1, "no-exit value");
        assertEq(
            staking.SYSTEM_CALLER(), 0xffffFFFfFFffffffffffffffFfFFFfffFFFfFFfE, "system caller"
        );
        assertEq(staking.MAX_SEATS(), 128, "seat records");
        assertEq(staking.bondCount(), 0, "no bond issued");
        assertEq(staking.lastGeneration(), 0, "no generation stored");
    }

    function test_constructor_RevertWhen_NMaxOutOfRange() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.nMax = 0;
        _assertInvalidConfig(cfg, "zero seats");
        cfg.nMax = 129;
        _assertInvalidConfig(cfg, "129 seats");

        cfg.nMax = 1;
        assertEq(new EtnaStaking(cfg).nMax(), 1, "one seat");
        cfg.nMax = 128;
        assertEq(new EtnaStaking(cfg).nMax(), 128, "128 seats");
    }

    function test_constructor_RevertWhen_VpUnitBelowBound() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.vpUnit = 867_361_737;
        _assertInvalidConfig(cfg, "one below the bound");

        cfg.vpUnit = 867_361_738;
        assertEq(new EtnaStaking(cfg).vpUnit(), 867_361_738, "at the bound");
    }

    /// @dev 1 <= missLimit <= missReleaseLimit <= 65,535.
    function test_constructor_RevertWhen_MissLimitsOutOfRange() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.missLimit = 0;
        _assertInvalidConfig(cfg, "a zero miss limit");
        cfg.missLimit = 21_600;
        cfg.missReleaseLimit = 21_599;
        _assertInvalidConfig(cfg, "a miss limit above the release limit");
        cfg.missLimit = 65_536;
        cfg.missReleaseLimit = 65_536;
        _assertInvalidConfig(cfg, "both limits 65,536");
        cfg.missLimit = 1;
        _assertInvalidConfig(cfg, "a release limit of 65,536");

        cfg.missReleaseLimit = 1;
        EtnaStaking deployed = new EtnaStaking(cfg);
        assertEq(deployed.missLimit(), 1, "both limits one: miss limit");
        assertEq(deployed.missReleaseLimit(), 1, "both limits one: release limit");
        cfg.missLimit = 65_535;
        cfg.missReleaseLimit = 65_535;
        deployed = new EtnaStaking(cfg);
        assertEq(deployed.missLimit(), 65_535, "both limits 65,535: miss limit");
        assertEq(deployed.missReleaseLimit(), 65_535, "both limits 65,535: release limit");
        cfg.missLimit = 21_600;
        cfg.missReleaseLimit = 64_800;
        deployed = new EtnaStaking(cfg);
        assertEq(deployed.missLimit(), 21_600, "the references: miss limit");
        assertEq(deployed.missReleaseLimit(), 64_800, "the references: release limit");
    }

    function test_constructor_RevertWhen_MissSlashBpsOutOfRange() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.missSlashBps = 0;
        _assertInvalidConfig(cfg, "zero");
        cfg.missSlashBps = 10_001;
        _assertInvalidConfig(cfg, "10,001");

        cfg.missSlashBps = 10_000;
        assertEq(new EtnaStaking(cfg).missSlashBps(), 10_000, "the whole stake");
    }

    function test_constructor_RevertWhen_SlashBountyBpsAtFull() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.slashBountyBps = 10_000;
        _assertInvalidConfig(cfg, "the whole slash");

        cfg.slashBountyBps = 0;
        assertEq(new EtnaStaking(cfg).slashBountyBps(), 0, "no bounty");
        cfg.slashBountyBps = 9999;
        assertEq(new EtnaStaking(cfg).slashBountyBps(), 9999, "9,999");
    }

    function test_constructor_RevertWhen_ForfeitBpsOutOfRange() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.forfeitBps = 0;
        _assertInvalidConfig(cfg, "zero");
        cfg.forfeitBps = 10_001;
        _assertInvalidConfig(cfg, "10,001");

        cfg.forfeitBps = 10_000;
        assertEq(new EtnaStaking(cfg).forfeitBps(), 10_000, "the whole stake");
    }

    function test_constructor_RevertWhen_WithdrawalDelayOutOfRange() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.withdrawalDelay = 0;
        _assertInvalidConfig(cfg, "zero");
        cfg.withdrawalDelay = 2 ** 48;
        _assertInvalidConfig(cfg, "2^48");

        cfg.withdrawalDelay = 2 ** 48 - 1;
        assertEq(new EtnaStaking(cfg).withdrawalDelay(), 2 ** 48 - 1, "2^48 - 1");
    }

    function test_constructor_RevertWhen_AddressOrL1ChainIdZero() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.token = address(0);
        _assertInvalidConfig(cfg, "token");

        cfg = _config();
        cfg.inbox = address(0);
        _assertInvalidConfig(cfg, "inbox");

        cfg = _config();
        cfg.slashSink = address(0);
        _assertInvalidConfig(cfg, "slash sink");

        cfg = _config();
        cfg.l1ChainId = 0;
        _assertInvalidConfig(cfg, "l1 chain id");
    }

    /// @dev Zero leaves seat-taking open, so no registrar value is invalid.
    function test_constructor_AcceptsAZeroOrNonzeroRegistrar() external {
        IEtnaStaking.Config memory cfg = _config();
        assertEq(new EtnaStaking(cfg).registrar(), address(0), "zero");
        cfg.registrar = Alice;
        assertEq(new EtnaStaking(cfg).registrar(), Alice, "nonzero");
    }

    /// @dev A token refusing transfers to itself would make every slash and penalty revert.
    function test_constructor_RevertWhen_SlashSinkIsToken() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.slashSink = cfg.token;
        vm.expectRevert(IEtnaStaking.SlashSinkIsToken.selector);
        new EtnaStaking(cfg);
    }

    // ---------------------------------------------------------------
    // init
    // ---------------------------------------------------------------

    function test_init_SetsOwnerAndMinStakeOnce() external {
        assertEq(staking.owner(), STAKING_OWNER, "owner");
        assertEq(staking.pendingOwner(), address(0), "no pending owner");
        assertEq(staking.minStake(), MIN_STAKE, "min stake");

        vm.expectRevert("Initializable: contract is already initialized");
        staking.init(Alice, 2 * MIN_STAKE);
        assertEq(staking.owner(), STAKING_OWNER, "owner kept");
        assertEq(staking.minStake(), MIN_STAKE, "min stake kept");
    }

    function test_init_EmitsMinStakeUpdated() external {
        address impl = address(new EtnaStaking(_config()));
        address proxy = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));

        vm.expectEmit(proxy);
        emit IEtnaStaking.MinStakeUpdated(3 * MIN_STAKE);
        new ERC1967Proxy(impl, abi.encodeCall(EtnaStaking.init, (STAKING_OWNER, 3 * MIN_STAKE)));
        assertEq(EtnaStaking(proxy).minStake(), 3 * MIN_STAKE, "stored");
    }

    /// @dev minStake has no bound tied to TAIKO's supply (STAKE-4.1-14a, START-10-12, PARAM-11-7).
    function test_init_AcceptsMinStakeOfAnySizeFromVpUnit() external {
        IEtnaStaking.Config memory cfg = _config();
        assertEq(_deploy(cfg, 1_000_000 ether).minStake(), 1_000_000 ether, "the reference");
        assertLt(1_000_000 ether * cfg.nMax, 1e27, "below the old supply bound");
        assertEq(_deploy(cfg, 1e27).minStake(), 1e27, "TAIKO's whole supply");
        assertEq(_deploy(cfg, type(uint256).max).minStake(), type(uint256).max, "2^256 - 1");
        assertEq(_deploy(cfg, cfg.vpUnit).minStake(), cfg.vpUnit, "equal to vpUnit");

        _assertInitRejects(cfg, cfg.vpUnit - 1, "one below vpUnit");
    }

    /// @dev Vector 12.g: both bounds are inclusive.
    function test_init_AcceptsVpUnitAndMinStakeBothAtTheBound() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.vpUnit = 867_361_738;
        EtnaStaking deployed = _deploy(cfg, 867_361_738);
        assertEq(deployed.vpUnit(), 867_361_738, "vpUnit at the bound");
        assertEq(deployed.minStake(), 867_361_738, "minStake equal to vpUnit");

        _assertInitRejects(cfg, 867_361_737, "minStake one below vpUnit at the bound");
    }

    function test_init_RevertWhen_MinStakeBelowVpUnit() external {
        IEtnaStaking.Config memory cfg = _config();
        cfg.vpUnit = MIN_STAKE + 1;
        _assertInitRejects(cfg, MIN_STAKE, "vp unit above min stake");

        cfg.vpUnit = MIN_STAKE;
        assertEq(_deploy(cfg, MIN_STAKE).minStake(), MIN_STAKE, "vp unit equal to min stake");
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _assertInvalidConfig(
        IEtnaStaking.Config memory _cfg,
        string memory _label
    )
        private
    {
        try new EtnaStaking(_cfg) returns (EtnaStaking deployed) {
            assertTrue(
                false, string.concat(_label, ": deployed at ", vm.toString(address(deployed)))
            );
        } catch (bytes memory err) {
            assertEq(err, abi.encodeWithSelector(IEtnaStaking.InvalidConfig.selector), _label);
        }
    }

    function _assertInitRejects(
        IEtnaStaking.Config memory _cfg,
        uint256 _minStakeValue,
        string memory _label
    )
        private
    {
        address impl = address(new EtnaStaking(_cfg));
        bytes memory initCall = abi.encodeCall(EtnaStaking.init, (STAKING_OWNER, _minStakeValue));
        try new ERC1967Proxy(impl, initCall) returns (ERC1967Proxy deployed) {
            assertTrue(
                false, string.concat(_label, ": initialized at ", vm.toString(address(deployed)))
            );
        } catch (bytes memory err) {
            assertEq(err, abi.encodeWithSelector(IEtnaStaking.InvalidConfig.selector), _label);
        }
    }
}
