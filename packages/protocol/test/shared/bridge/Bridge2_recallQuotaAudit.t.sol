// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./TestBridge2Base.sol";

/// @dev Regression tests pinning down the behaviours found by the recall/quota review of the
/// Bridge, against the real QuotaManager configured like mainnet (250 Ether per 24 hours).
/// - M-01: `recallMessage` never draws on the Ether quota, and the total a sender could be
/// refunded through recalls grows with every round trip, so the quota does not bound it.
/// - L-01: a delivery the Ether quota cannot cover reverts in `processMessage`, so the message
/// stays NEW and can be neither delivered nor failed (and a recall needs it to be failed).
/// @dev Both findings are open. These tests assert what the bridge does today, which is the
/// behaviour the findings report, not a guarantee. A change that fixes M-01 or L-01 is expected
/// to break the matching test, and must then rewrite it to assert the fix.
/// @dev Boundary: the harness runs `SignalService_WithoutProofVerification`, which accepts every
/// proof, so no proof is authenticated in these tests. For M-01 that stands in for the wrongly
/// accepted failure proof the finding assumes; for L-01 it stands in for genuine delivery proofs.
/// The bridge, the quota manager and their accounting are the real contracts.
contract TestBridge2_recallQuotaAudit is TestBridge2Base {
    uint256 private constant ETH_QUOTA = 250 ether;
    address private constant ETHER = address(0);
    uint256 private constant ROUNDS = 10;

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

    // M-01: recallMessage does not draw on the Ether quota, and a sender's recallable total grows
    // with every round trip: ten times the daily quota leaves the bridge in one block.
    function test_recallMessage_ReleasesTenTimesTheDailyQuotaInOneBlock() public {
        vm.deal(Bob, ETH_QUOTA);
        uint256 startBalance = address(eBridge).balance;

        // One round trip per day: Bob locks 250 Ether in an L1 -> L2 message, and the same amount
        // comes back to him through an ordinary L2 -> L1 delivery that consumes the whole quota,
        // like any other withdrawal. Each round leaves one more sent message that is still NEW on
        // this chain.
        IBridge.Message[] memory sent = new IBridge.Message[](ROUNDS);
        for (uint256 i; i < ROUNDS; ++i) {
            vm.prank(Bob);
            (, sent[i]) = eBridge.sendMessage{ value: ETH_QUOTA }(_l1ToL2Message(Bob, ETH_QUOTA));

            IBridge.Message memory delivery = _l2ToL1Message(Bob, ETH_QUOTA);
            delivery.id = uint64(1000 + i);
            vm.prank(Carol);
            eBridge.processMessage(delivery, FAKE_PROOF);
            assertEq(qm.availableQuota(ETHER, 0), 0);

            vm.warp(block.timestamp + 24 hours);
        }

        // Bob holds his original capital again and the bridge is whole.
        assertEq(Bob.balance, ETH_QUOTA);
        assertEq(address(eBridge).balance, startBalance);

        // Use up today's quota: deliveries are now rejected, even for 1 Ether.
        IBridge.Message memory lastDelivery = _l2ToL1Message(David, ETH_QUOTA);
        lastDelivery.id = 2000;
        vm.prank(Carol);
        eBridge.processMessage(lastDelivery, FAKE_PROOF);
        assertEq(David.balance, ETH_QUOTA);

        IBridge.Message memory rejected = _l2ToL1Message(Emma, 1 ether);
        rejected.id = 2001;
        vm.prank(Carol);
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        eBridge.processMessage(rejected, FAKE_PROOF);

        // In the same block, with the quota exhausted, all ten sent messages are recalled.
        uint256 balanceBeforeRecalls = address(eBridge).balance;
        for (uint256 i; i < ROUNDS; ++i) {
            eBridge.recallMessage(sent[i], FAKE_PROOF);
        }

        // Bob holds his capital plus ten times the daily quota, all of it paid by the bridge, and
        // the quota manager never saw any of it.
        assertEq(Bob.balance, 2750 ether);
        assertEq(balanceBeforeRecalls - address(eBridge).balance, 2500 ether);
        assertEq(qm.availableQuota(ETHER, 0), 0);
        for (uint256 i; i < ROUNDS; ++i) {
            assertTrue(
                eBridge.messageStatus(eBridge.hashMessage(sent[i])) == IBridge.Status.RECALLED
            );
        }
    }

    // ---------------------------------------------------------------
    // processMessage
    // ---------------------------------------------------------------

    // L-01: a delivery larger than the whole quota can never be processed, however long the owner
    // waits, and since it stays NEW it cannot be failed either.
    function test_processMessage_RevertWhen_ValueExceedsQuotaAndMessageCannotBeFailed() public {
        // A plain 300 Ether withdrawal to an account without code: the invocation cannot fail, so
        // the owner has no way to park the message as RETRIABLE.
        IBridge.Message memory message;
        message.id = 3000;
        message.srcChainId = taikoChainId;
        message.destChainId = ethereumChainId;
        message.srcOwner = Alice;
        message.destOwner = Alice;
        message.to = Zachary;
        message.value = 300 ether;
        message.gasLimit = 0;
        message.fee = 0;
        message.data = "";

        vm.prank(Alice);
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        // Waiting does not help: the available quota never exceeds the configured quota.
        vm.warp(block.timestamp + 365 days);
        assertEq(qm.availableQuota(ETHER, 0), ETH_QUOTA);
        vm.prank(Alice);
        vm.expectRevert(QuotaManager.QM_OUT_OF_QUOTA.selector);
        eBridge.processMessage(message, FAKE_PROOF);

        // failMessage requires RETRIABLE, which only processMessage can produce.
        vm.prank(Alice);
        vm.expectRevert(Bridge.B_INVALID_STATUS.selector);
        eBridge.failMessage(message);

        assertTrue(eBridge.messageStatus(eBridge.hashMessage(message)) == IBridge.Status.NEW);
        assertEq(Zachary.balance, 0);
    }

    // L-01: while the quota is used up, a message carrying only a small fee cannot be processed by
    // a relayer or by its owner, and since it stays NEW it cannot be failed either.
    function test_processMessage_RevertWhen_QuotaExhaustedAndMessageCannotBeFailed() public {
        // Use up the quota with one ordinary delivery.
        IBridge.Message memory delivery = _l2ToL1Message(David, ETH_QUOTA);
        delivery.id = 4000;
        vm.prank(Carol);
        eBridge.processMessage(delivery, FAKE_PROOF);
        assertEq(qm.availableQuota(ETHER, 0), 0);

        // No value at all, only a relayer fee: the fee is debited from the same Ether quota.
        IBridge.Message memory message;
        message.id = 4001;
        message.srcChainId = taikoChainId;
        message.destChainId = ethereumChainId;
        message.srcOwner = Alice;
        message.destOwner = Alice;
        message.to = Zachary;
        message.value = 0;
        message.fee = 0.001 ether;
        message.gasLimit = 1_000_000;
        message.data = "";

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
