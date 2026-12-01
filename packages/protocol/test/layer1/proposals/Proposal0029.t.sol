// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { Proposal0029Harness } from "./Proposal0029Harness.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Test } from "forge-std/src/Test.sol";
import { Proposal0029 } from "script/layer1/proposals/Proposal0029.s.sol";
import { LibL1Addrs as L1 } from "src/layer1/mainnet/LibL1Addrs.sol";
import { MainnetDAOController } from "src/layer1/mainnet/MainnetDAOController.sol";
import { TaikoToken } from "src/layer1/mainnet/TaikoToken.sol";
import { LibL2Addrs as L2 } from "src/layer2/mainnet/LibL2Addrs.sol";
import { IBridge, IMessageInvocable } from "src/shared/bridge/IBridge.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";

/// @dev Captures the exact calldata the proposal would pass to the DAO controller.
contract Proposal0029DryrunRecorder {
    bytes public batch;

    /// @notice Records the encoded batch supplied by the proposal dry run.
    /// @param _batch The encoded DAO actions.
    function dryrun(bytes calldata _batch) external {
        batch = _batch;
    }
}

/// @dev Runs BuildProposal's production envelope builder before implementations are deployed.
contract Proposal0029StandInHarness is Proposal0029Harness {
    /// @dev Builds L1 actions with test implementation addresses.
    /// @return actions_ The L1 actions.
    function buildL1Actions() internal pure override returns (Controller.Action[] memory actions_) {
        return buildL1Actions(address(0x1001), address(0x1002));
    }

    /// @dev Builds L2 actions with a test implementation address.
    /// @return executionId_ The governance execution ID.
    /// @return gasLimit_ The message gas limit.
    /// @return actions_ The L2 actions.
    function buildL2Actions()
        internal
        pure
        override
        returns (uint64 executionId_, uint32 gasLimit_, Controller.Action[] memory actions_)
    {
        return buildL2Actions(address(0x2001));
    }
}

contract Proposal0029Test is Test {
    string private constant _ACTION_FILE = "script/layer1/proposals/Proposal0029.action.md";
    string private constant _SCRIPT_FILE = "script/layer1/proposals/Proposal0029.s.sol";
    string private constant _RUNBOOK_FILE = "script/layer1/proposals/Proposal0029.md";

    // What the proxy runs and the resolvers register before execution, for the codediff links.
    address private constant _OUTGOING_TAIKO_TOKEN_IMPL =
        0x5C96Ff5B7F61b9E3436Ef04DA1377C8388dfC106;
    address private constant _OUTGOING_BRIDGED_ERC20_L1 =
        0x9ccB9eBa4335096c5B64f050C3c734632D497c3b;
    address private constant _OUTGOING_BRIDGED_ERC20_L2 =
        0xD6601cdea5857338EbdEE4CF38298aff43f01431;

    address private constant _TAIKO_TOKEN_IMPL = address(0x1001);
    address private constant _BRIDGED_ERC20_IMPL_L1 = address(0x1002);
    address private constant _BRIDGED_ERC20_IMPL_L2 = address(0x2001);

    Proposal0029Harness private _proposal;

    function setUp() external {
        _proposal = new Proposal0029Harness();
    }

    function test_buildL1Actions_UpgradesTaikoTokenAndRegistersBridgedERC20() external view {
        _assertL1Actions(
            _proposal.l1Actions(_TAIKO_TOKEN_IMPL, _BRIDGED_ERC20_IMPL_L1),
            _TAIKO_TOKEN_IMPL,
            _BRIDGED_ERC20_IMPL_L1
        );
    }

    function test_buildL2Actions_RegistersBridgedERC20() external view {
        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            _proposal.l2Actions(_BRIDGED_ERC20_IMPL_L2);
        _assertL2Actions(executionId, gasLimit, actions, _BRIDGED_ERC20_IMPL_L2);
    }

    function test_buildL1Actions_RevertWhen_TaikoTokenImplementationIsMissing() external {
        vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
        _proposal.l1Actions(address(0), _BRIDGED_ERC20_IMPL_L1);
    }

    function test_buildL1Actions_RevertWhen_BridgedERC20ImplementationIsMissing() external {
        vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
        _proposal.l1Actions(_TAIKO_TOKEN_IMPL, address(0));
    }

    function test_buildL2Actions_RevertWhen_BridgedERC20ImplementationIsMissing() external {
        vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
        _proposal.l2Actions(address(0));
    }

    function test_buildL1Actions_UsesConfiguredImplementations() external {
        address taikoTokenImpl = _proposal.TAIKO_TOKEN_NEW_IMPL_L1();
        address bridgedErc20Impl = _proposal.BRIDGED_ERC20_NEW_IMPL_L1();
        if (taikoTokenImpl == address(0) || bridgedErc20Impl == address(0)) {
            vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
            _proposal.l1Actions();
            return;
        }

        _assertL1Actions(_proposal.l1Actions(), taikoTokenImpl, bridgedErc20Impl);
    }

    function test_buildL2Actions_UsesConfiguredImplementation() external {
        address bridgedErc20Impl = _proposal.BRIDGED_ERC20_NEW_IMPL_L2();
        if (bridgedErc20Impl == address(0)) {
            vm.expectRevert(Proposal0029.ImplementationNotDeployed.selector);
            _proposal.l2Actions();
            return;
        }

        (uint64 executionId, uint32 gasLimit, Controller.Action[] memory actions) =
            _proposal.l2Actions();
        _assertL2Actions(executionId, gasLimit, actions, bridgedErc20Impl);
    }

    function test_dryrunL1Actions_WrapsTheL2Registration() external {
        Proposal0029Harness standIn = new Proposal0029StandInHarness();
        _assertBatch(
            _productionCalldata(standIn),
            _TAIKO_TOKEN_IMPL,
            _BRIDGED_ERC20_IMPL_L1,
            _BRIDGED_ERC20_IMPL_L2
        );
    }

    function test_dryrunL1Actions_MatchesCommittedCalldataAndWrapsL2Registration() external {
        bytes memory batch = _productionCalldata(_proposal);

        // Compare the committed payload to BuildProposal's production dryrun path.
        string memory actionFile = vm.readFile(_ACTION_FILE);
        string[] memory parts = vm.split(actionFile, "- Calldata: `");
        assertEq(parts.length, 2, "expected one Calldata entry");
        assertEq(
            vm.parseBytes(vm.split(parts[1], "`")[0]),
            batch,
            "regenerate Proposal0029.action.md with P=0029 pnpm proposal"
        );
        assertTrue(
            vm.contains(
                actionFile,
                string.concat("- To (DAO Controller): `", vm.toString(L1.DAO_CONTROLLER), "`")
            ),
            "action file targets the wrong controller"
        );

        _assertBatch(
            batch,
            _proposal.TAIKO_TOKEN_NEW_IMPL_L1(),
            _proposal.BRIDGED_ERC20_NEW_IMPL_L1(),
            _proposal.BRIDGED_ERC20_NEW_IMPL_L2()
        );
    }

    function test_codediffLinks_NameTheNewImplementations() external {
        string[3] memory links = [
            _codediffLink(_OUTGOING_TAIKO_TOKEN_IMPL, _proposal.TAIKO_TOKEN_NEW_IMPL_L1(), "1"),
            _codediffLink(_OUTGOING_BRIDGED_ERC20_L1, _proposal.BRIDGED_ERC20_NEW_IMPL_L1(), "1"),
            _codediffLink(
                _OUTGOING_BRIDGED_ERC20_L2, _proposal.BRIDGED_ERC20_NEW_IMPL_L2(), "167000"
            )
        ];
        string[3] memory names = ["TaikoToken", "L1 template", "L2 template"];

        string memory script = vm.toLowercase(vm.readFile(_SCRIPT_FILE));
        string memory runbook = vm.toLowercase(vm.readFile(_RUNBOOK_FILE));
        for (uint256 i; i < links.length; ++i) {
            // The script ends each link at a line break; the runbook wraps it in a Markdown link.
            assertTrue(
                vm.contains(script, string.concat(links[i], "\n")),
                string.concat(_SCRIPT_FILE, ": ", names[i], " codediff link")
            );
            assertTrue(
                vm.contains(runbook, string.concat(links[i], ")")),
                string.concat(_RUNBOOK_FILE, ": ", names[i], " codediff link")
            );
        }
    }

    function test_execute_L1ActionsUpgradeTokenPreserveOwnerAndBalanceAndRegisterTemplate()
        external
    {
        // Place real proxies at the addresses used by the proposal's actions.
        vm.cloneAccount(
            address(
                new ERC1967Proxy(
                    address(new MainnetDAOController()),
                    abi.encodeCall(MainnetDAOController.init, (address(this)))
                )
            ),
            L1.DAO_CONTROLLER
        );
        vm.cloneAccount(
            address(
                new ERC1967Proxy(
                    address(new TaikoToken()),
                    abi.encodeCall(TaikoToken.init, (L1.DAO_CONTROLLER, address(this)))
                )
            ),
            L1.TAIKO_TOKEN
        );
        vm.cloneAccount(
            address(
                new ERC1967Proxy(
                    address(new DefaultResolver()),
                    abi.encodeCall(DefaultResolver.init, (L1.DAO_CONTROLLER))
                )
            ),
            L1.SHARED_RESOLVER
        );

        TaikoToken token = TaikoToken(L1.TAIKO_TOKEN);
        token.init2();
        uint256 balance = token.balanceOf(address(this));
        address taikoTokenImpl = address(new TaikoToken());
        address bridgedErc20Impl = address(new BridgedERC20V2(L1.ERC20_VAULT));

        MainnetDAOController(payable(L1.DAO_CONTROLLER))
            .execute(abi.encode(_proposal.l1Actions(taikoTokenImpl, bridgedErc20Impl)));

        assertEq(token.impl(), taikoTokenImpl);
        assertEq(token.owner(), L1.DAO_CONTROLLER);
        assertEq(token.balanceOf(address(this)), balance);
        assertEq(
            DefaultResolver(L1.SHARED_RESOLVER).resolve(1, LibNames.B_BRIDGED_ERC20, false),
            bridgedErc20Impl
        );
    }

    /// @dev Builds a codediff link, lower-cased so the comparison ignores address checksums.
    /// The terminator the caller appends keeps the L1 link, which ends in `chainid=1`, from
    /// matching one that ends in `chainid=167000`.
    /// @param _oldImpl The implementation or template in use before execution.
    /// @param _newImpl The implementation or template the proposal installs.
    /// @param _chainId The chain ID query value.
    /// @return link_ The lower-cased codediff link.
    function _codediffLink(
        address _oldImpl,
        address _newImpl,
        string memory _chainId
    )
        private
        pure
        returns (string memory link_)
    {
        link_ = vm.toLowercase(
            string.concat(
                "https://codediff.taiko.xyz/?addr=",
                vm.toString(_oldImpl),
                "&newimpl=",
                vm.toString(_newImpl),
                "&chainid=",
                _chainId
            )
        );
    }

    /// @dev Captures the DAO batch from the same builder as the action file generator.
    /// @param _harness The production or stand-in proposal harness.
    /// @return batch_ The ABI-encoded actions received by the DAO controller.
    function _productionCalldata(Proposal0029Harness _harness)
        private
        returns (bytes memory batch_)
    {
        vm.etch(L1.DAO_CONTROLLER, type(Proposal0029DryrunRecorder).runtimeCode);
        _harness.exposedDryrunL1Actions();
        return Proposal0029DryrunRecorder(L1.DAO_CONTROLLER).batch();
    }

    /// @dev Checks the L1 actions and the governance bridge message wrapping the L2 registration.
    /// @param _batch The ABI-encoded actions received by the DAO controller.
    /// @param _taikoTokenImpl The expected TaikoToken implementation.
    /// @param _l1Template The expected L1 bridged ERC20 template.
    /// @param _l2Template The expected L2 bridged ERC20 template.
    function _assertBatch(
        bytes memory _batch,
        address _taikoTokenImpl,
        address _l1Template,
        address _l2Template
    )
        private
        view
    {
        Controller.Action[] memory actions = abi.decode(_batch, (Controller.Action[]));
        assertEq(actions.length, 3);

        Controller.Action[] memory l1Actions = new Controller.Action[](2);
        l1Actions[0] = actions[0];
        l1Actions[1] = actions[1];
        _assertL1Actions(l1Actions, _taikoTokenImpl, _l1Template);
        assertEq(actions[2].target, L1.BRIDGE);
        assertEq(actions[2].value, 0);

        IBridge.Message memory message = _proposal.decodeSendMessage(actions[2].data);
        assertEq(message.id, 0);
        assertEq(message.from, address(0));
        assertEq(message.srcChainId, 0);
        assertEq(message.srcOwner, L1.DAO_CONTROLLER);
        assertEq(message.destOwner, L2.PERMISSIONLESS_EXECUTOR);
        assertEq(message.destChainId, 167_000);
        assertEq(message.to, L2.DELEGATE_CONTROLLER);
        assertEq(message.gasLimit, 5_000_000);
        assertEq(message.fee, 0);
        assertEq(message.value, 0);

        Controller.Action[] memory l2Actions = new Controller.Action[](1);
        l2Actions[0] = Controller.Action({
            target: L2.SHARED_RESOLVER,
            value: 0,
            data: abi.encodeCall(
                DefaultResolver.registerAddress, (167_000, LibNames.B_BRIDGED_ERC20, _l2Template)
            )
        });
        assertEq(
            message.data,
            abi.encodeCall(
                IMessageInvocable.onMessageInvocation,
                (abi.encodePacked(uint64(0), abi.encode(l2Actions)))
            )
        );
    }

    /// @dev Checks that the L1 token upgrade carries no initializer call and the resolver is local.
    /// @param _actions The DAO controller actions.
    /// @param _taikoTokenImpl The expected TaikoToken implementation.
    /// @param _bridgedErc20Impl The expected BridgedERC20V2 implementation.
    function _assertL1Actions(
        Controller.Action[] memory _actions,
        address _taikoTokenImpl,
        address _bridgedErc20Impl
    )
        private
        pure
    {
        assertEq(_actions.length, 2);
        assertEq(_actions[0].target, L1.TAIKO_TOKEN);
        assertEq(_actions[0].value, 0);
        assertEq(_actions[0].data, abi.encodeCall(UUPSUpgradeable.upgradeTo, (_taikoTokenImpl)));

        assertEq(_actions[1].target, L1.SHARED_RESOLVER);
        assertEq(_actions[1].value, 0);
        assertEq(
            _actions[1].data,
            abi.encodeCall(
                DefaultResolver.registerAddress, (1, LibNames.B_BRIDGED_ERC20, _bridgedErc20Impl)
            )
        );
    }

    /// @dev Checks the L2 message parameters and the registration on the Taiko resolver.
    /// @param _executionId The DelegateController execution ID.
    /// @param _gasLimit The bridge message gas limit.
    /// @param _actions The DelegateController actions.
    /// @param _bridgedErc20Impl The expected BridgedERC20V2 implementation.
    function _assertL2Actions(
        uint64 _executionId,
        uint32 _gasLimit,
        Controller.Action[] memory _actions,
        address _bridgedErc20Impl
    )
        private
        pure
    {
        assertEq(_executionId, 0);
        assertEq(_gasLimit, 5_000_000);
        assertEq(_actions.length, 1);
        assertEq(_actions[0].target, L2.SHARED_RESOLVER);
        assertEq(_actions[0].value, 0);
        assertEq(
            _actions[0].data,
            abi.encodeCall(
                DefaultResolver.registerAddress,
                (167_000, LibNames.B_BRIDGED_ERC20, _bridgedErc20Impl)
            )
        );
    }
}
