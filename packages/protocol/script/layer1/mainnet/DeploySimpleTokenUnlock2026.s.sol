// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "script/BaseScript.sol";
import { SimpleTokenUnlock2026 } from "src/layer1/team/SimpleTokenUnlock2026.sol";

/// @title DeploySimpleTokenUnlock2026
/// @notice Deploys one {SimpleTokenUnlock2026} implementation and one ERC1967 proxy per recipient.
/// Tokens unlock fully at GRANT_TIMESTAMP (30 Nov 2026 00:00 UTC) + 183 days, i.e. 1 Jun 2027.
/// @dev The proxies are only deployed and initialized; funding is done separately by calling
/// `grant(amount)` on each proxy (after approving TAIKO) from the granting account.
///
/// Usage:
///   PRIVATE_KEY=0x... forge script \
///     script/layer1/mainnet/DeploySimpleTokenUnlock2026.s.sol:DeploySimpleTokenUnlock2026 \
///     --rpc-url $L1_RPC --broadcast --verify
/// @custom:security-contact security@taiko.xyz
contract DeploySimpleTokenUnlock2026 is BaseScript {
    /// @dev Owner of every proxy (can upgrade and change the recipient). Same owner as the
    /// existing SimpleTokenUnlock proxy 0x526d55303ca1A5AAdEa17b43DC2C0C454104137A.
    address public constant OWNER = 0x9CBeE534B5D8a6280e01a14844Ee8aF350399C7F;

    /// @notice Deploys the implementation and one proxy per recipient.
    /// @return impl_ The SimpleTokenUnlock2026 implementation address.
    /// @return proxies_ The proxy addresses, in the same order as `getRecipients()`.
    function run() external broadcast returns (address impl_, address[] memory proxies_) {
        require(block.chainid == 1, "not mainnet");
        require(OWNER.code.length != 0, "owner not a contract");

        address[] memory recipients = getRecipients();

        impl_ = address(new SimpleTokenUnlock2026());
        console2.log("SimpleTokenUnlock2026 impl:", impl_);

        proxies_ = new address[](recipients.length);
        for (uint256 i; i < recipients.length; ++i) {
            proxies_[i] = deploy(
                bytes32(0),
                impl_,
                abi.encodeCall(SimpleTokenUnlock2026.init, (OWNER, recipients[i]))
            );

            SimpleTokenUnlock2026 unlock = SimpleTokenUnlock2026(proxies_[i]);
            require(unlock.owner() == OWNER, "owner mismatch");
            require(unlock.recipient() == recipients[i], "recipient mismatch");
            console2.log("       recipient:", recipients[i]);
        }
    }

    /// @notice Returns the grant recipients; one proxy is deployed for each.
    /// @return recipients_ The recipient addresses.
    function getRecipients() public pure returns (address[] memory recipients_) {
        recipients_ = new address[](5);
        recipients_[0] = 0xf038fC569597E82Ec59fea5966520DD801820Bc6;
        recipients_[1] = 0xbaCF85D0C2440c4328DF403A3A0dA345F509b361;
        recipients_[2] = 0x53c725A86547272C55A8fdb52DeBE2e9B19B01C0;
        recipients_[3] = 0x47A540414CFe059F065544F0ea01DE7B854449B3;
        recipients_[4] = 0x8DD3B60Fb82C5fE32C9b373C4E8f634ed28A12B5;
    }
}
