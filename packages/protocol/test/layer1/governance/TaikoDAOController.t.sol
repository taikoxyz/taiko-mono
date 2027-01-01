// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "src/layer1/mainnet/MainnetDAOController.sol";
import "test/shared/CommonTest.sol";
import "test/shared/helpers/EssentialContract_EmptyStub.sol";

contract DummyContract {
    function someFunction() public pure returns (string memory) {
        return "someFunction";
    }
}

contract TestMainnetDAOController is CommonTest {
    MainnetDAOController internal daoController;
    address owner = Alice;
    address newOwner = Bob;
    address target = address(new DummyContract());
    bytes data = abi.encodeWithSignature("someFunction()");
    EssentialContract_EmptyStub dummyEssentialContract;

    function setUpOnEthereum() internal override {
        vm.deal(Carol, 1 ether);

        daoController = MainnetDAOController(
            payable(deploy({
                    name: "MainnetDAOController",
                    impl: address(new MainnetDAOController()),
                    data: abi.encodeCall(MainnetDAOController.init, (owner))
                }))
        );

        dummyEssentialContract = EssentialContract_EmptyStub(
            deploy({
                name: "DummyEssentialContract",
                impl: address(new EssentialContract_EmptyStub()),
                data: abi.encodeCall(EssentialContract_EmptyStub.init, (Bob))
            })
        );
    }

    function test_MainnetDAOController_execute() public {
        vm.startPrank(owner);
        Controller.Action[] memory actions = new Controller.Action[](1);
        actions[0] = Controller.Action({ target: target, value: 0, data: data });
        bytes[] memory results = daoController.execute(abi.encode(actions));

        assertEq(
            results[0], abi.encode("someFunction"), "Forwarded call should return correct data"
        );
        vm.stopPrank();
    }

    function test_MainnetDAOController_executeNotOwner() public {
        Controller.Action[] memory actions = new Controller.Action[](1);
        actions[0] = Controller.Action({ target: target, value: 0, data: data });

        vm.startPrank(newOwner);
        vm.expectRevert("Ownable: caller is not the owner");
        daoController.execute(abi.encode(actions));
        vm.stopPrank();
    }

    function test_MainnetDAOController_acceptOwnershipOf() public {
        vm.startPrank(Bob);
        dummyEssentialContract.transferOwnership(address(daoController));
        assertEq(dummyEssentialContract.owner(), Bob);

        daoController.acceptOwnershipOf(address(dummyEssentialContract));
        assertEq(dummyEssentialContract.owner(), address(daoController));
    }

    function test_MainnetDAOController_receiveAndSendEther() public {
        vm.prank(Carol);
        (bool success,) = payable(address(daoController)).call{ value: 0.1 ether }("");
        require(success);
        assertEq(address(daoController).balance, 0.1 ether);

        vm.prank(owner);
        Controller.Action[] memory actions = new Controller.Action[](2);
        actions[0] = Controller.Action({ target: address(David), value: 0.01 ether, data: "" });

        actions[1] = Controller.Action({ target: address(Frank), value: 0.02 ether, data: "" });
        daoController.execute(abi.encode(actions));

        assertEq(address(daoController).balance, 0.07 ether);
        assertEq(address(David).balance, 0.01 ether);
        assertEq(address(Frank).balance, 0.02 ether);
    }
}
