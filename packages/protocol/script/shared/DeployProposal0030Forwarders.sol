// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { Script, console2 } from "forge-std/src/Script.sol";
import { Proposal0030Base } from "script/layer1/proposals/Proposal0030Base.sol";
import { DefaultResolver } from "src/shared/common/DefaultResolver.sol";
import { LibNames } from "src/shared/libs/LibNames.sol";
import { BridgedTokenForwarder } from "src/shared/vault/BridgedTokenForwarder.sol";

/// @title DeployProposal0030Forwarders
/// @notice Deploys and checks the three `BridgedTokenForwarder`s of one chain, one per vault, that
/// Proposal0030 A, B and C point the legacy bridged-token proxies at.
/// @dev Deploys the forwarders only. It upgrades no proxy and needs no privileged signer. A
/// forwarder holds no state and has no owner, so who deploys it does not matter, and deploying it
/// before Proposal0029 executes is harmless: nothing uses it until a proxy is pointed at it.
/// @custom:security-contact security@taiko.xyz
abstract contract DeployProposal0030Forwarders is Script {
    bytes32 private constant _IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev Checks the vaults on the selected chain, deploys one forwarder for each and checks the
    /// deployments.
    /// @param _resolver Shared resolver of this chain.
    /// @param _erc20Vault Local ERC20 vault proxy.
    /// @param _erc721Vault Local ERC721 vault proxy.
    /// @param _erc1155Vault Local ERC1155 vault proxy.
    /// @return forwarders_ The three forwarders to record in `Proposal0030Base`.
    function _deployCheckedForwarders(
        address _resolver,
        address _erc20Vault,
        address _erc721Vault,
        address _erc1155Vault
    )
        internal
        returns (Proposal0030Base.Forwarders memory forwarders_)
    {
        _checkLiveVaults(_resolver, _erc20Vault, _erc721Vault, _erc1155Vault);

        vm.startBroadcast();
        forwarders_ = Proposal0030Base.Forwarders({
            erc20: address(new BridgedTokenForwarder(_erc20Vault)),
            erc721: address(new BridgedTokenForwarder(_erc721Vault)),
            erc1155: address(new BridgedTokenForwarder(_erc1155Vault))
        });
        vm.stopBroadcast();

        _checkForwarder(forwarders_.erc20, _erc20Vault);
        _checkForwarder(forwarders_.erc721, _erc721Vault);
        _checkForwarder(forwarders_.erc1155, _erc1155Vault);

        console2.log("erc20 forwarder:", forwarders_.erc20);
        console2.log("erc721 forwarder:", forwarders_.erc721);
        console2.log("erc1155 forwarder:", forwarders_.erc1155);
        _checkBeacon("erc20 vault", _erc20Vault);
        _checkBeacon("erc721 vault", _erc721Vault);
        _checkBeacon("erc1155 vault", _erc1155Vault);
    }

    /// @dev Aborts unless this chain's resolver names the three vaults. A forwarder's beacon is an
    /// immutable: one bound to the wrong vault would run its tokens on another standard's
    /// implementation.
    /// @param _resolver Shared resolver of this chain.
    /// @param _erc20Vault ERC20 vault proxy.
    /// @param _erc721Vault ERC721 vault proxy.
    /// @param _erc1155Vault ERC1155 vault proxy.
    function _checkLiveVaults(
        address _resolver,
        address _erc20Vault,
        address _erc721Vault,
        address _erc1155Vault
    )
        private
        view
    {
        DefaultResolver registry = DefaultResolver(_resolver);
        require(
            registry.resolve(block.chainid, LibNames.B_ERC20_VAULT, false) == _erc20Vault
                && registry.resolve(block.chainid, LibNames.B_ERC721_VAULT, false) == _erc721Vault
                && registry.resolve(block.chainid, LibNames.B_ERC1155_VAULT, false)
                    == _erc1155Vault,
            LiveVaultMismatch()
        );
    }

    /// @dev Aborts unless `_forwarder` follows `_vault` and answers the UUPS compatibility check
    /// the legacy implementations run before they accept it.
    /// @param _forwarder The freshly deployed forwarder.
    /// @param _vault The vault it must follow.
    function _checkForwarder(address _forwarder, address _vault) private view {
        BridgedTokenForwarder forwarder = BridgedTokenForwarder(payable(_forwarder));
        require(
            forwarder.beacon() == _vault && forwarder.proxiableUUID() == _IMPLEMENTATION_SLOT,
            ImmutableMismatch()
        );
    }

    /// @dev Logs the token implementation `_vault` names and aborts if it has no code, or logs
    /// that the vault names none yet. Before Proposal0029 executes the vaults are not beacons,
    /// which does not stop the deployment.
    /// @param _name Label for the log line.
    /// @param _vault The vault to query.
    function _checkBeacon(string memory _name, address _vault) private view {
        try IBeacon(_vault).implementation() returns (address impl_) {
            require(impl_.code.length != 0, BeaconNamesNoCode());
            console2.log(string.concat(_name, " implementation():"), impl_);
        } catch {
            console2.log(string.concat(_name, " is not a beacon yet (Proposal0029 pending)"));
        }
    }

    error BeaconNamesNoCode();
    error ImmutableMismatch();
    error LiveVaultMismatch();
    error WrongChain();
}
