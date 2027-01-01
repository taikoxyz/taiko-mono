// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @dev A recipient that records the gas budget its receive path is handed, so a test can pin
/// Bridge._SEND_ETHER_GAS_LIMIT directly instead of inferring it from how much work a receive
/// path can afford. `recordedBudget` is the CALL gas operand plus the 2,300 stipend a
/// value-bearing CALL always adds, less the few opcodes spent entering the frame. Unlike
/// gas-consumption fixtures this stays valid across gas-schedule changes such as EIP-8037,
/// because the forwarded allowance does not depend on how storage writes are priced.
/// `recordedBudget` is pre-initialised so the receive path updates an existing slot rather than
/// creating one. Otherwise a cap too low to cover a slot creation would fail the send itself, with
/// ETH_TRANSFER_FAILED instead of an assertion mismatch, and report the wrong cause.
contract MessageReceiver_RecordingGasBudget {
    uint256 public recordedBudget = 1;

    receive() external payable {
        recordedBudget = gasleft();
    }

    /// @dev Records the budget of a zero-value invocation with calldata, which gets no stipend.
    fallback() external {
        recordedBudget = gasleft();
    }
}
