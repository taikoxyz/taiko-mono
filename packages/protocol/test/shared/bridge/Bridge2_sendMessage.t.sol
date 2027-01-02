// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

contract TestBridge2_sendMessage is TestBridge2Base {
    function test_bridge2_sendMessage_invalid_message()
        public
        transactBy(Carol)
        assertSameTotalBalance
    {
        // init an all-zero message
        IBridge.Message memory message;

        vm.expectRevert(EssentialContract.ZERO_ADDRESS.selector);
        eBridge.sendMessage(message);

        message.to = Zachary;

        vm.expectRevert(EssentialContract.ZERO_ADDRESS.selector);
        eBridge.sendMessage(message);

        // Ether that does not match the message is reported last.
        message.srcOwner = Alice;
        vm.expectRevert(EssentialContract.ZERO_ADDRESS.selector);
        eBridge.sendMessage{ value: 1 }(message);

        message.destOwner = Bob;
        vm.expectRevert(Bridge.B_INVALID_CHAINID.selector);
        eBridge.sendMessage(message);

        message.destChainId = taikoChainId + 1;
        vm.expectRevert(Bridge.B_INVALID_CHAINID.selector);
        eBridge.sendMessage{ value: 1 }(message);

        message.destChainId = ethereumChainId;
        vm.expectRevert(Bridge.B_INVALID_CHAINID.selector);
        eBridge.sendMessage{ value: 1 }(message);

        // an bridge has been registered for destChainId
        message.destChainId = taikoChainId;
        (bytes32 mhash, IBridge.Message memory m) = eBridge.sendMessage(message); // id = 0
        assertTrue(eBridge.isMessageSent(m));

        message.value = 10_000_000;
        message.gasLimit = 20_000_000;
        message.fee = 30_000_000;
        message.from = Alice; // Ignored: the bridge records the caller

        vm.expectRevert(Bridge.B_INVALID_VALUE.selector);

        message.data = "hello";
        eBridge.sendMessage(message);

        (mhash, m) = eBridge.sendMessage{ value: 40_000_000 }(message);
        assertEq(m.id, 1);
        assertEq(m.from, Carol);
        assertEq(m.srcOwner, Alice); // Not Carol
        assertEq(m.srcChainId, ethereumChainId);
        assertEq(mhash, eBridge.hashMessage(m));
        assertTrue(eBridge.isMessageSent(m));

        m.id = 0;
        m.from = Alice;
        m.srcChainId = 0;
        assertEq(keccak256(abi.encode(message)), keccak256(abi.encode(m)));

        (bytes32 mhash2, IBridge.Message memory m2) =
            eBridge.sendMessage{ value: 40_000_000 }(message);

        assertEq(m2.id, 2);
        assertTrue(mhash2 != mhash);
    }

    function test_bridge2_sendMessage_invocationGasLimit()
        public
        transactBy(Carol)
        assertSameTotalBalance
    {
        IBridge.Message memory message;
        message.srcOwner = Alice;
        message.destOwner = Bob;
        message.destChainId = taikoChainId;
        message.fee = 1;
        message.to = Zachary;
        vm.expectRevert(Bridge.B_INVALID_FEE.selector);
        eBridge.sendMessage(message);

        uint32 minGasLimit = eBridge.getMessageMinGasLimit(message.data.length);

        message.gasLimit = minGasLimit - 1;
        vm.expectRevert(Bridge.B_INVALID_GAS_LIMIT.selector);
        eBridge.sendMessage(message);

        message.gasLimit = minGasLimit;
        vm.expectRevert(Bridge.B_INVALID_GAS_LIMIT.selector);
        eBridge.sendMessage(message);

        message.gasLimit = minGasLimit + 1;
        vm.expectRevert(Bridge.B_INVALID_VALUE.selector);
        eBridge.sendMessage(message);

        eBridge.sendMessage{ value: message.fee }(message);

        message.fee = 0;
        eBridge.sendMessage(message);
    }
}
