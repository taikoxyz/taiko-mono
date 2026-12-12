// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BuildProposal } from "../governance/BuildProposal.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import { Controller } from "src/shared/governance/Controller.sol";
import { BridgedERC20V2 } from "src/shared/vault/BridgedERC20V2.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @title Proposal0030Base
/// @notice Shared by Proposal0030A, Proposal0030B and Proposal0030C, which together point every
/// legacy bridged-token proxy on Ethereum and Taiko (`Proposal0030Tokens`) at the
/// `BridgedTokenForwarder` of its vault.
/// @dev A legacy proxy is an ERC-1967 proxy with an implementation of its own, so it had to be
/// upgraded token by token. Behind a forwarder it runs whatever implementation its vault names,
/// like the beacon proxies the vaults deploy since Proposal0029. From then on a vault upgrade
/// switches every bridged token of that vault, legacy or not, and this is the last proposal that
/// has to touch the proxies one by one.
///
/// Proposal0030 is three DAO proposals rather than one because of EIP-7825's 16,777,216 gas
/// cap per transaction. The Standard Multisig stores a proposal's actions, and
/// `Multisig.execute` reads them back and stores them again in the Optimistic Token Voting
/// plugin, all in one transaction: measured at about 600 gas per byte of payload. All 134
/// upgrades in one proposal would be about 33 KB, roughly 20,000,000 gas for that transaction.
/// Proposal0030.md has the measured numbers for each part. The parts are independent: each
/// upgrades a disjoint set of proxies, every L2 message carries execution id 0, and the parts can
/// be created, executed and relayed in any order.
///
/// Every part depends on Proposal0029, which makes the vaults beacons: a forwarder can only run
/// a token once its vault answers `implementation()`. Each batch therefore starts by calling
/// `checkBeacon(vault)` on every forwarder it installs, with the vault whose tokens it moves
/// there. The batch reverts as a whole when a forwarder follows another vault, or while its vault
/// does not name an implementation with code.
/// @custom:security-contact security@taiko.xyz
abstract contract Proposal0030Base is BuildProposal {
    /// @dev The forwarders of one chain. Named fields rather than positional parameters: every
    /// member is an address, so a transposed pair would compile.
    struct Forwarders {
        // `BridgedTokenForwarder` whose beacon is this chain's ERC20Vault.
        address erc20;
        // `BridgedTokenForwarder` whose beacon is this chain's ERC721Vault.
        address erc721;
        // `BridgedTokenForwarder` whose beacon is this chain's ERC1155Vault.
        address erc1155;
    }

    // The six forwarders, deployed by `DeployProposal0030ForwardersL1` (Ethereum) and
    // `DeployProposal0030ForwardersL2` (Taiko). While any constant is zero, every builder reverts
    // with `ForwarderNotDeployed`.
    //
    // TODO: deploy the forwarders (see "Before Submission" in Proposal0030.md), set the six
    // constants below, and run `P=0030A pnpm proposal`, `P=0030B pnpm proposal` and
    // `P=0030C pnpm proposal` to generate the action files.

    /// @dev On Ethereum; `beacon()` = `LibL1Addrs.ERC20_VAULT`.
    address public constant BRIDGED_ERC20_FORWARDER_L1 = address(0);

    /// @dev On Ethereum; `beacon()` = `LibL1Addrs.ERC721_VAULT`.
    address public constant BRIDGED_ERC721_FORWARDER_L1 = address(0);

    /// @dev On Ethereum; `beacon()` = `LibL1Addrs.ERC1155_VAULT`. Ethereum has no bridged ERC1155
    /// proxy today, so no part upgrades to it. It is declared so that the six forwarders are
    /// deployed and reviewed together.
    address public constant BRIDGED_ERC1155_FORWARDER_L1 = address(0);

    /// @dev On Taiko; `beacon()` = `LibL2Addrs.ERC20_VAULT`.
    address public constant BRIDGED_ERC20_FORWARDER_L2 = address(0);

    /// @dev On Taiko; `beacon()` = `LibL2Addrs.ERC721_VAULT`.
    address public constant BRIDGED_ERC721_FORWARDER_L2 = address(0);

    /// @dev On Taiko; `beacon()` = `LibL2Addrs.ERC1155_VAULT`.
    address public constant BRIDGED_ERC1155_FORWARDER_L2 = address(0);

    error ForwarderNotDeployed();

    /// @inheritdoc BuildProposal
    function buildL1Actions() internal pure override returns (Controller.Action[] memory) {
        return buildL1Actions(_l1Forwarders());
    }

    /// @inheritdoc BuildProposal
    function buildL2Actions()
        internal
        pure
        override
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions)
    {
        return buildL2Actions(_l2Forwarders());
    }

    /// @dev This part's L1 actions against injectable forwarders, so tests can rehearse the
    /// encoding while the constants above are placeholders.
    /// @param _forwarders The Ethereum forwarders.
    /// @return The L1 actions, in execution order.
    function buildL1Actions(Forwarders memory _forwarders)
        internal
        pure
        virtual
        returns (Controller.Action[] memory);

    /// @dev This part's L2 leg against injectable forwarders.
    /// @param _forwarders The Taiko forwarders.
    /// @return l2ExecutionId The DelegateController execution id; zero means unordered.
    /// @return l2GasLimit The gas limit carried by the L1 to L2 message.
    /// @return actions The L2 actions, in execution order.
    function buildL2Actions(Forwarders memory _forwarders)
        internal
        pure
        virtual
        returns (uint64 l2ExecutionId, uint32 l2GasLimit, Controller.Action[] memory actions);

    /// @dev The Ethereum forwarders the no-argument builders encode.
    /// @return The forwarders.
    function _l1Forwarders() internal pure returns (Forwarders memory) {
        return Forwarders({
            erc20: BRIDGED_ERC20_FORWARDER_L1,
            erc721: BRIDGED_ERC721_FORWARDER_L1,
            erc1155: BRIDGED_ERC1155_FORWARDER_L1
        });
    }

    /// @dev The Taiko forwarders the no-argument builders encode.
    /// @return The forwarders.
    function _l2Forwarders() internal pure returns (Forwarders memory) {
        return Forwarders({
            erc20: BRIDGED_ERC20_FORWARDER_L2,
            erc721: BRIDGED_ERC721_FORWARDER_L2,
            erc1155: BRIDGED_ERC1155_FORWARDER_L2
        });
    }

    /// @dev Reverts unless all three forwarders are set. Every part checks all three, so a part
    /// cannot be generated while any forwarder of its chain is still a placeholder.
    /// @param _forwarders The forwarders to check.
    function _requireDeployed(Forwarders memory _forwarders) internal pure {
        require(
            _forwarders.erc20 != address(0) && _forwarders.erc721 != address(0)
                && _forwarders.erc1155 != address(0),
            ForwarderNotDeployed()
        );
    }

    /// @dev Writes one `checkBeacon(_vault)` call on `_forwarder` into `_actions` at `_at`. The
    /// call changes nothing. It reverts, and the batch with it, in two cases. One is a forwarder
    /// that follows another vault than `_vault`: two forwarder addresses swapped in this file
    /// would otherwise put, say, every ERC721 proxy on ERC1155 logic. The other is a vault that
    /// is not yet the beacon Proposal0029 makes it: a proxy pointed at a forwarder before that
    /// would revert on every call until the vault upgrade lands.
    /// @param _actions The array being filled.
    /// @param _at The index to write.
    /// @param _forwarder The forwarder the following actions move proxies to.
    /// @param _vault The vault that deployed those proxies.
    /// @return next_ The index after the one written.
    function _writeForwarderCheck(
        Controller.Action[] memory _actions,
        uint256 _at,
        address _forwarder,
        address _vault
    )
        internal
        pure
        returns (uint256 next_)
    {
        _actions[_at] = Controller.Action({
            target: _forwarder,
            value: 0,
            data: abi.encodeCall(BridgedTokenForwarder.checkBeacon, (_vault))
        });
        return _at + 1;
    }

    /// @dev Writes one `upgradeTo(_forwarder)` per proxy into `_actions`, starting at `_at`.
    /// @param _actions The array being filled.
    /// @param _at The first index to write.
    /// @param _proxies The proxies to upgrade, in order.
    /// @param _forwarder The forwarder every proxy moves to.
    /// @return next_ The index after the last one written.
    function _writeUpgrades(
        Controller.Action[] memory _actions,
        uint256 _at,
        address[] memory _proxies,
        address _forwarder
    )
        internal
        pure
        returns (uint256 next_)
    {
        for (uint256 i; i < _proxies.length; ++i) {
            _actions[_at + i] = buildUpgradeAction(_proxies[i], _forwarder);
        }
        return _at + _proxies.length;
    }

    /// @dev Writes one `upgradeToAndCall(_forwarder, init2())` per proxy into `_actions`, starting
    /// at `_at`. For ERC20 proxies still at initializer version 1. The forwarder passes `init2()`
    /// on to the vault's `BridgedERC20V2`, where it is `reinitializer(2)` and sets the EIP-712
    /// domain (the token's name, version "1") that `permit` signs against. A vault upgrade runs no
    /// per-token initializer, so this is the moment these proxies reach the storage every later
    /// implementation can assume. `init2()` reverts on a proxy already at version 2, so a
    /// version-2 proxy listed here fails the batch. The opposite mistake is not caught on chain:
    /// a version-1 proxy passed to `_writeUpgrades` moves without `init2()`. The fork test checks
    /// the initializer version and the EIP-712 domain of every ERC20 after the batch.
    /// @param _actions The array being filled.
    /// @param _at The first index to write.
    /// @param _proxies The version-1 ERC20 proxies to upgrade, in order.
    /// @param _forwarder The ERC20 forwarder every proxy moves to.
    /// @return next_ The index after the last one written.
    function _writeUpgradesWithInit2(
        Controller.Action[] memory _actions,
        uint256 _at,
        address[] memory _proxies,
        address _forwarder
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
                data: abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (_forwarder, init2))
            });
        }
        return _at + _proxies.length;
    }
}
