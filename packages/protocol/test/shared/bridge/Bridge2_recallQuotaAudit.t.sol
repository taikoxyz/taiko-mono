// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

/// @dev Runs the Bridge against the real QuotaManager configured like mainnet (250 Ether per 24
/// hours). A recall is not bounded by the Ether quota. A delivery the quota cannot cover reverts in
/// `processMessage`, so the message stays NEW and can be neither delivered nor failed (and a recall
/// needs it to be failed).
/// @dev The tests assert what the bridge does today, not a guarantee. A change to how the quota
/// works is expected to break them, and must then rewrite them.
contract TestBridge2_recallQuotaAudit is TestBridge2Base {
    uint256 private constant ETH_QUOTA = 250 ether;
    address private constant ETHER = address(0);

    QuotaManager private qm;

    function setUpOnEthereum() internal virtual override {
        // The base deploys the signal service and a bridge with no quota manager. The bridge and
        // the quota manager reference each other through immutables, so wire them up the way
        // mainnet did: bind the quota manager to the existing bridge proxy, then upgrade the proxy
        // to an implementation that carries the quota manager.
        super.setUpOnEthereum();
        qm = deployQuotaManager(address(eBridge), address(0));
        eBridge.upgradeTo(
            address(
                new Bridge(
                    address(resolver), address(eSignalService), address(qm), address(0), true
                )
            )
        );
        assertEq(address(eBridge.quotaManager()), address(qm));
        qm.updateQuota(ETHER, uint104(ETH_QUOTA));
    }

    // ---------------------------------------------------------------
    // recallMessage
    // ---------------------------------------------------------------

    // recallMessage does not draw on the Ether quota: more than a day's quota leaves the bridge
    // while the quota is used up.
    function test_recallMessage_ReleasesMoreThanTheQuotaWhileItIsUsedUp() public {
        uint256 value = 2 * ETH_QUOTA;
        vm.deal(Bob, value);
        vm.prank(Bob);
        (, IBridge.Message memory sent) =
            eBridge.sendMessage{ value: value }(_l1ToL2Message(Bob, value));
        _useUpQuota();

        eBridge.recallMessage(sent, FAKE_PROOF);

        assertTrue(eBridge.messageStatus(eBridge.hashMessage(sent)) == IBridge.Status.RECALLED);
        assertEq(Bob.balance, value);
        assertEq(qm.availableQuota(ETHER, 0), 0);
    }

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    // While the quota is used up, a message carrying only a small fee cannot be processed by a
    // relayer or by its owner, and since it stays NEW it cannot be failed either.
    function test_processMessage_RevertWhen_QuotaExhaustedAndMessageCannotBeFailed() public {
        _useUpQuota();

        // No value at all, only a relayer fee: the fee is debited from the same Ether quota.
        IBridge.Message memory message = _l2ToL1Message(Alice, 0);
        message.id = 4001;
        message.to = Zachary;
        message.fee = 0.001 ether;

        // Rejected for a relayer...
        vm.prank(Carol);
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        // ...and for the owner alike.
        vm.prank(Alice);
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        // The value of the owner's own claim is debited as well.
        message.value = 1 ether;
        message.fee = 0;
        message.gasLimit = 0;
        vm.prank(Alice);
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        // failMessage requires RETRIABLE, which only processMessage can produce.
        vm.prank(Alice);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        eBridge.failMessage(message);

        assertTrue(eBridge.messageStatus(eBridge.hashMessage(message)) == IBridge.Status.NEW);
    }

    /// @dev Uses up the quota with one ordinary delivery.
    function _useUpQuota() private {
        IBridge.Message memory delivery = _l2ToL1Message(David, ETH_QUOTA);
        delivery.id = 4000;
        vm.prank(Carol);
        eBridge.processMessage(delivery, FAKE_PROOF);
        assertEq(qm.availableQuota(ETHER, 0), 0);
    }
}
