// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";

/// @title Proposal0030Base
/// @notice Shared by Proposal0030A, Proposal0030B and Proposal0030C, which together
/// move every bridged-token proxy on Ethereum and Taiko (`Proposal0030Tokens`) onto one new
/// `BridgedERC20V2`, `BridgedERC721` or `BridgedERC1155` implementation per chain.
/// @dev Proposal0030 is three DAO proposals rather than one because of EIP-7825's 16,777,216 gas
/// cap per transaction. The Standard Multisig stores a proposal's actions, and
/// `Multisig.execute` reads them back and stores them again in the Optimistic Token Voting
/// plugin, all in one transaction: measured at about 600 gas per byte of payload. All 134
/// upgrades in one proposal would be about 33 KB, roughly 20,000,000 gas for that transaction.
/// Split three ways, the largest part's measures 8,944,963, about half the cap. Proposal0030.md
/// has the measured numbers for each part. The parts are independent: each
/// upgrades a disjoint set of proxies, every L2 message carries execution id 0, and the parts can
/// be created, executed and relayed in any order.
/// @custom:security-contact security@taiko.xyz
abstract contract Proposal0030Base is BuildProposal {
    /// @dev The implementations one chain's proxies upgrade to. Named fields rather than
    /// positional parameters: every member is an address, so a transposed pair would compile.
    struct Implementations {
        // `BridgedERC20V2`, constructed with this chain's ERC20Vault as `erc20Vault`.
        address bridgedErc20;
        // `BridgedERC721`, constructed with this chain's ERC721Vault as `erc721Vault`.
        address bridgedErc721;
        // `BridgedERC1155`, constructed with this chain's ERC1155Vault as `erc1155Vault`.
        address bridgedErc1155;
    }

    // The six implementations Proposal0029 deployed (Ethereum block 26,540,199, Taiko block
    // 14,771,640), whose vaults it makes their beacons. Each codediff link compares one with the
    // implementation most of the proxies it replaces run today. While any constant is zero, every
    // builder reverts with `ImplementationNotDeployed`.

    /// @dev `BridgedERC20V2` on Ethereum; immutable `erc20Vault` = `LibL1Addrs.ERC20_VAULT`.
    /// https://codediff.taiko.xyz/?addr=0x65666141a541423606365123Ed280AB16a09A2e1&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=1
    address public constant BRIDGED_ERC20_NEW_IMPL_L1 = 0xA51B040b4E6eBB1c484131eF42589b26deCe74B9;

    /// @dev `BridgedERC721` on Ethereum; immutable `erc721Vault` = `LibL1Addrs.ERC721_VAULT`.
    /// https://codediff.taiko.xyz/?addr=0xC3310905E2BC9Cfb198695B75EF3e5B69C6A1Bf7&newimpl=0x94563F84f8B5Bb5d54695a4b875e64856b5e592A&chainid=1
    address public constant BRIDGED_ERC721_NEW_IMPL_L1 = 0x94563F84f8B5Bb5d54695a4b875e64856b5e592A;

    /// @dev `BridgedERC1155` on Ethereum; immutable `erc1155Vault` = `LibL1Addrs.ERC1155_VAULT`.
    /// Ethereum has no bridged ERC1155 proxy today, so no part upgrades to it. It is declared so
    /// that the six implementations are deployed and reviewed together.
    /// https://codediff.taiko.xyz/?addr=0x35001aB6f53CF9fE583653Ca3F56cae75E8C385e&newimpl=0x10050d29cD19a7B18D0A34106965FAf318694ABF&chainid=1
    address public constant BRIDGED_ERC1155_NEW_IMPL_L1 =
        0x10050d29cD19a7B18D0A34106965FAf318694ABF;

    /// @dev `BridgedERC20V2` on Taiko; immutable `erc20Vault` = `LibL2Addrs.ERC20_VAULT`.
    /// https://codediff.taiko.xyz/?addr=0x98161D67f762A9E589E502348579FA38B1Ac47A8&newimpl=0x9A871574295b07d00afDbC3c4cFe26D230fa7810&chainid=167000
    address public constant BRIDGED_ERC20_NEW_IMPL_L2 = 0x9A871574295b07d00afDbC3c4cFe26D230fa7810;

    /// @dev `BridgedERC721` on Taiko; immutable `erc721Vault` = `LibL2Addrs.ERC721_VAULT`.
    /// https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010097&newimpl=0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB&chainid=167000
    address public constant BRIDGED_ERC721_NEW_IMPL_L2 = 0xDC9c78a20B1ddBb206Aa7B4ce0aec77470f20CbB;

    /// @dev `BridgedERC1155` on Taiko; immutable `erc1155Vault` = `LibL2Addrs.ERC1155_VAULT`.
    /// https://codediff.taiko.xyz/?addr=0x0167000000000000000000000000000000010098&newimpl=0xA51B040b4E6eBB1c484131eF42589b26deCe74B9&chainid=167000
    address public constant BRIDGED_ERC1155_NEW_IMPL_L2 =
        0xA51B040b4E6eBB1c484131eF42589b26deCe74B9;

    error ImplementationNotDeployed();

    function buildL1Actions() internal pure override returns (Controller.Action[] memory) {
        return buildL1Actions(_l1Implementations());
    }

    function buildL2Actions()
        internal
        pure
        override
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        return buildL2Actions(_l2Implementations());
    }

    /// @dev This part's L1 actions against injectable implementations, so tests can rehearse
    /// the encoding while the constants above are placeholders.
    /// @param _impls The Ethereum implementations.
    /// @return The L1 actions, in execution order.
    function buildL1Actions(Implementations memory _impls)
        internal
        pure
        virtual
        returns (Controller.Action[] memory);

    /// @dev This part's L2 leg against injectable implementations.
    /// @param _impls The Taiko implementations.
    /// @return l2ExecutionId The DelegateController execution id; zero means unordered.
    /// @return l2GasLimit The gas limit carried by the L1 to L2 message.
    /// @return actions The L2 actions, in execution order.
    function buildL2Actions(Implementations memory _impls)
        internal
        pure
        virtual
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions);

    /// @dev The Ethereum implementations the no-argument builders encode.
    /// @return The implementations.
    function _l1Implementations() internal pure returns (Implementations memory) {
        return Implementations({
            bridgedErc20: BRIDGED_ERC20_NEW_IMPL_L1,
            bridgedErc721: BRIDGED_ERC721_NEW_IMPL_L1,
            bridgedErc1155: BRIDGED_ERC1155_NEW_IMPL_L1
        });
    }

    /// @dev The Taiko implementations the no-argument builders encode.
    /// @return The implementations.
    function _l2Implementations() internal pure returns (Implementations memory) {
        return Implementations({
            bridgedErc20: BRIDGED_ERC20_NEW_IMPL_L2,
            bridgedErc721: BRIDGED_ERC721_NEW_IMPL_L2,
            bridgedErc1155: BRIDGED_ERC1155_NEW_IMPL_L2
        });
    }

    /// @dev Reverts unless all three implementations are set. Every part checks all three, so a
    /// part cannot be generated while any implementation of its chain is still a placeholder.
    /// @param _impls The implementations to check.
    function _requireDeployed(Implementations memory _impls) internal pure {
        require(
            _impls.bridgedErc20 != address(0) && _impls.bridgedErc721 != address(0)
                && _impls.bridgedErc1155 != address(0),
            ImplementationNotDeployed()
        );
    }

    /// @dev Writes one `upgradeTo(_impl)` per proxy into `_actions`, starting at `_at`.
    /// @param _actions The array being filled.
    /// @param _at The first index to write.
    /// @param _proxies The proxies to upgrade, in order.
    /// @param _impl The implementation every proxy moves to.
    /// @return next_ The index after the last one written.
    function _writeUpgrades(
        Controller.Action[] memory _actions,
        uint256 _at,
        address[] memory _proxies,
        address _impl
    )
        internal
        pure
        returns (uint256 next_)
    {
        for (uint256 i; i < _proxies.length; ++i) {
            _actions[_at + i] = buildUpgradeAction(_proxies[i], _impl);
        }
        return _at + _proxies.length;
    }

    /// @dev Writes one `upgradeToAndCall(_impl, init2())` per proxy into `_actions`, starting at
    /// `_at`. For ERC20 proxies still at initializer version 1: `init2()` is
    /// `reinitializer(2)` and sets the EIP-712 domain (the token's name, version "1") that
    /// `permit` signs against. Upgrading without it would leave the domain name empty, so
    /// permits signed for the token's real name would fail. `init2()` reverts on a proxy already
    /// at version 2, so a misfiled proxy fails the batch instead of being skipped.
    /// @param _actions The array being filled.
    /// @param _at The first index to write.
    /// @param _proxies The version-1 ERC20 proxies to upgrade, in order.
    /// @param _impl The `BridgedERC20V2` implementation every proxy moves to.
    /// @return next_ The index after the last one written.
    function _writeUpgradesWithInit2(
        Controller.Action[] memory _actions,
        uint256 _at,
        address[] memory _proxies,
        address _impl
    )
        internal
        pure
        returns (uint256 next_)
    {
        bytes memory init2 = abi.encodeCall(BridgedERC20V2.init2, ());
        for (uint256 i; i < _proxies.length; ++i) {
            _actions[_at + i] = Controller.Action({
                target: _proxies[i],
                value: 0,
                data: abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (_impl, init2))
            });
        }
        return _at + _proxies.length;
    }
}
