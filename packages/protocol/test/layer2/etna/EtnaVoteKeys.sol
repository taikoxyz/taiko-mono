// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { MockHasClaim } from "./MockHasClaim.sol";
import { IEtnaStaking } from "src/layer2/etna/iface/IEtnaStaking.sol";
import { LibCometVote } from "src/layer2/etna/libs/LibCometVote.sol";
import { LibEtnaKeys } from "src/layer2/etna/libs/LibEtnaKeys.sol";
import { EtnaTestKeys } from "test/shared/etna/EtnaTestKeys.sol";

/// @title EtnaVoteKeys
/// @notice Names the signatures of test consensus keys over registrations and CometBFT votes, and
/// sets those that the next transaction proves.
/// @dev Needs `MockHasClaim`'s code at `LibEtnaKeys.HAS_CLAIM`.
library EtnaVoteKeys {
    /// @dev Starts a transaction that proves only the registration signature of key `_pk`.
    /// @param _pk The key's number.
    /// @param _staking The staking contract.
    /// @param _owner The bond owner, the registration's caller.
    function proveRegistration(
        uint256 _pk,
        IEtnaStaking _staking,
        address _owner
    )
        internal
    {
        bytes[] memory claims = new bytes[](1);
        claims[0] = claim(_pk, _staking.registerMessage(_owner));
        prove(claims);
    }

    /// @dev Starts a transaction that proves only the signatures of key `_pk` over two votes.
    /// @param _pk The key's number.
    /// @param _a One vote.
    /// @param _b The other vote.
    /// @param _chainId The CometBFT chain id that both votes are signed under.
    function proveVotes(
        uint256 _pk,
        IEtnaStaking.Vote memory _a,
        IEtnaStaking.Vote memory _b,
        bytes memory _chainId
    )
        internal
    {
        bytes[] memory claims = new bytes[](2);
        claims[0] = voteClaim(_pk, _a, _chainId);
        claims[1] = voteClaim(_pk, _b, _chainId);
        prove(claims);
    }

    /// @dev Starts a transaction that proves only `_claims`.
    /// @param _claims The claims, from `claim` or `voteClaim`.
    function prove(bytes[] memory _claims) internal {
        MockHasClaim(payable(LibEtnaKeys.HAS_CLAIM)).startTransaction(_claims);
    }

    /// @dev The claim that key `_pk` signed `_vote`.
    /// @param _pk The key's number.
    /// @param _vote The vote.
    /// @param _chainId The CometBFT chain id the vote is signed under.
    /// @return The claim.
    function voteClaim(
        uint256 _pk,
        IEtnaStaking.Vote memory _vote,
        bytes memory _chainId
    )
        internal
        pure
        returns (bytes memory)
    {
        return claim(_pk, LibEtnaKeys.signedMessage(LibCometVote.signBytes(_vote, _chainId)));
    }

    /// @dev The claim that key `_pk` signed a 40-byte message, after its verifier's address.
    /// @param _pk The key's number.
    /// @param _message The message.
    /// @return The claim.
    function claim(uint256 _pk, bytes memory _message) internal pure returns (bytes memory) {
        return
            bytes.concat(bytes32(uint256(0x81a3)), hex"2828", EtnaTestKeys.publicKey(_pk), _message);
    }
}
