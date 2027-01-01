// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @dev A recipient that creates `numSlots` fresh storage slots every time it receives Ether,
/// mimicking a smart wallet whose receive path performs bookkeeping writes. Under the current
/// gas schedule each fresh slot costs 22,100 gas; after Glamsterdam it costs 110,020 — the
/// 2,100 cold-access charge, EIP-8038's 10,000 STORAGE_WRITE, and EIP-8037's 97,920 of state
/// gas. The `receiveCount` slot itself is an extra fresh slot on the first receive and a warm
/// rewrite afterwards, so a first receive creates `numSlots + 1` fresh slots.
/// NOTE: the slot counts used by tests fit the pre-Glamsterdam schedule and cannot be rescaled after
/// the fork. One slot then costs 110,020 gas, so no count comes close to the 135,000 cap of
/// Bridge._SEND_ETHER_GAS_LIMIT from both sides. State charges also draw from the EIP-8037
/// reservoir first, which foundry.toml's unlimited gas_limit fills, so they would never reach the
/// budget under test. The gas-budget pin test in Bridge2_processMessage.t.sol measures the
/// forwarded allowance instead, and still constrains the constant after the fork.
contract MessageReceiver_CreatingFreshStorageSlots {
    uint256 public immutable numSlots;
    uint256 public receiveCount;
    mapping(uint256 slot => uint256 value) public ledger;

    constructor(uint256 _numSlots) {
        numSlots = _numSlots;
    }

    receive() external payable {
        unchecked {
            uint256 base = receiveCount * numSlots;
            for (uint256 i; i < numSlots; ++i) {
                ledger[base + i] = msg.value + i + 1;
            }
            receiveCount += 1;
        }
    }
}
