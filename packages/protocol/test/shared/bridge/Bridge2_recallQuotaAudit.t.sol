// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

/// @dev Runs the Bridge against the real QuotaManager configured like mainnet (250 Ether per 24
/// hours). A delivery the Ether quota cannot cover reverts in `processMessage`, so the message stays
/// NEW and can be neither delivered nor failed (and a recall needs it to be failed).
/// @dev This asserts what the bridge does today, not a guarantee. A change to how the quota works
/// is expected to break the test, and must then rewrite it.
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
    // processMessage
    // ---------------------------------------------------------------

    // While the quota is used up, a message carrying only a small fee cannot be processed by a
    // relayer or by its owner, and since it stays NEW it cannot be failed either.
    function test_processMessage_RevertWhen_QuotaExhaustedAndMessageCannotBeFailed() public {
        // Use up the quota with one ordinary delivery.
        IBridge.Message memory delivery = _l2ToL1Message(David, ETH_QUOTA);
        delivery.id = 4000;
        vm.prank(Carol);
        eBridge.processMessage(delivery, FAKE_PROOF);
        assertEq(qm.availableQuota(ETHER, 0), 0);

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

        // failMessage requires RETRIABLE, which only processMessage can produce.
        vm.prank(Alice);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        eBridge.failMessage(message);

        assertTrue(eBridge.messageStatus(eBridge.hashMessage(message)) == IBridge.Status.NEW);
    }
}
