// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import { BridgedTokenBeaconTestBase } from "./BridgedTokenBeacon.h.sol";
import {
    ForwarderERC1155Kit,
    ForwarderERC20Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit,
    TokenCall
} from "./BridgedTokenForwarder.h.sol";
import { ERC165Checker } from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

/// @dev What the hop through the forwarder costs, where the cost decides whether a call works at
/// all: the vaults and the bridge ask a token what it supports through `ERC165Checker`, which
/// gives the answer 30,000 gas and takes a call that runs out of it for a no.
/// @dev The tokens are deployed in `setUp`, which forge runs as a transaction of its own: in a
/// test, the first call to an account pays for a cold account, as the first call of a
/// transaction on a chain does. The tests check that they measure what they mean to.
/// @dev The bounds are in units of a cold account access rather than measured numbers, so that
/// they hold for whatever settings the contracts are compiled with. Measured with the settings
/// of foundry.toml, for the three kinds of tokens: the first `supportsInterface` of a transaction
/// takes 16,756 to 16,946 of the 30,000 gas; a transfer takes 3,141 to 3,162 gas more than on a
/// beacon proxy token while the token and its forwarder are cold, and a call 638 gas more once
/// they are warm.
/// @dev The tests are written once, against what the kinds of bridged tokens have in common, and
/// run for each kind by the contracts at the end of this file.
abstract contract ForwarderGasTests is ForwarderKit {
    /// @dev What `ERC165Checker` gives a call of `supportsInterface`.
    uint256 internal constant ERC165_GAS = 30_000;

    /// @dev What the first access to an account in a transaction costs (EIP-2929).
    uint256 internal constant COLD_ACCOUNT_ACCESS = 2600;

    address internal forwarded;
    address internal viaBeacon;
    address internal third;

    /// @dev Called at the end of `setUp` by the contracts that run these tests. The three tokens
    /// have the same holdings; the third is a beacon proxy token as well.
    function _setUpTokens() internal {
        forwarded = _deployForwardedToken(0);
        viaBeacon = _bridgeInToken(1);
        third = _bridgeInToken(2);
    }

    /// @dev The worst case for the check of a vault: nothing on the way was touched before in
    /// the transaction, neither the forwarder nor the vault, its implementation or the bridged
    /// token implementation. In a call of a vault, the vault and its implementation are warm.
    function test_supportsInterface_FitsGasOfERC165CheckerWhenEveryAccountIsCold() public {
        bytes memory data = abi.encodeCall(IERC165.supportsInterface, (type(IERC165).interfaceId));

        (bool success, bytes memory returnData) = forwarded.staticcall{ gas: ERC165_GAS }(data);
        uint256 gasUsed = vm.lastCallGas().gasTotalUsed;

        emit log_named_uint("MEASURED cold supportsInterface", gasUsed);
        assertTrue(success, "out of gas");
        assertTrue(abi.decode(returnData, (bool)));
        // Had the four accounts behind the token been warm, the call would have taken less than
        // the accesses to them alone cost.
        assertGt(gasUsed, 4 * COLD_ACCOUNT_ACCESS, "the accounts were not cold");
        // Room is left for an implementation whose answer costs more than those of today.
        assertLt(gasUsed, ERC165_GAS - 5000, "less than 5,000 gas to spare");
    }

    /// @dev `ERC165Checker` itself, as the vaults and the bridge use it, on a token whose
    /// accounts are cold: it sees every interface of the token, and none the token does not
    /// have, exactly as on a beacon proxy token.
    function test_supportsInterface_AnswersERC165CheckerAsBeaconProxyTokenDoes() public view {
        bytes4[] memory ids = _interfaceIds();
        assertTrue(ERC165Checker.supportsERC165(forwarded));
        for (uint256 i; i < ids.length; ++i) {
            assertTrue(ERC165Checker.supportsInterface(forwarded, ids[i]), "interface not seen");
            assertTrue(ERC165Checker.supportsInterface(viaBeacon, ids[i]));
        }
        assertTrue(ERC165Checker.supportsAllInterfaces(forwarded, ids));

        bytes4[2] memory unsupported = [bytes4(0xffffffff), bytes4(keccak256("no interface"))];
        for (uint256 i; i < unsupported.length; ++i) {
            assertFalse(ERC165Checker.supportsInterface(forwarded, unsupported[i]));
            assertFalse(ERC165Checker.supportsInterface(viaBeacon, unsupported[i]));
        }
    }

    /// @dev What a holder pays for the forwarder: one more account that is cold on the first
    /// call of a transaction, and less than the price of another one for the hop itself.
    function test_fallback_CostsOneColdAccountMoreThanBeaconProxyToken() public {
        // The same transfer on a third token of the vault warms what the two tokens have in
        // common, the vault, the implementations and the accounts of the holders: what is cold
        // from here on is each token and, for the forwarded one, its forwarder.
        TokenCall memory transfer = _transferCall();
        _assertSucceeds(third, transfer);

        uint256 hop = _gasOf(forwarded, transfer) - _gasOf(viaBeacon, transfer);
        emit log_named_uint("MEASURED cold hop", hop);
        assertGt(hop, COLD_ACCOUNT_ACCESS, "the forwarder was not cold");
        assertLt(hop, 2 * COLD_ACCOUNT_ACCESS, "more than one account more, or a costly hop");

        // Once everything is warm, the hop alone is left.
        bytes memory view_ = abi.encodeCall(IERC165.supportsInterface, (type(IERC165).interfaceId));
        hop = _gasOfView(forwarded, view_) - _gasOfView(viaBeacon, view_);
        emit log_named_uint("MEASURED warm hop", hop);
        assertGt(hop, 0);
        assertLt(hop, COLD_ACCOUNT_ACCESS / 2, "a costly hop");
    }

    /// @dev Makes `_call` to `_token`, which has to succeed, and returns the gas it took, the
    /// access to `_token` itself not included.
    function _gasOf(address _token, TokenCall memory _call) private returns (uint256) {
        _assertSucceeds(_token, _call);
        return vm.lastCallGas().gasTotalUsed;
    }

    /// @dev `_gasOf` for a view.
    function _gasOfView(address _token, bytes memory _data) private view returns (uint256) {
        (bool success,) = _token.staticcall(_data);
        assertTrue(success, "call reverted");
        return vm.lastCallGas().gasTotalUsed;
    }
}

/// @dev `ForwarderGasTests` for a legacy ERC20. Which initializer version it was at makes no
/// difference to what a call costs once it has moved, so one of the two is run.
contract TestBridgedTokenForwarder_gas_ERC20V2 is ForwarderERC20V2Kit, ForwarderGasTests {
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }

    function setUpOnEthereum() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC20Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC20Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderGasTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_gas_ERC721 is ForwarderERC721Kit, ForwarderGasTests {
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }

    function setUpOnEthereum() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC721Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC721Kit.setUpOnTaiko();
    }
}

/// @dev `ForwarderGasTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_gas_ERC1155 is ForwarderERC1155Kit, ForwarderGasTests {
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }

    function setUpOnEthereum() internal override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC1155Kit.setUpOnEthereum();
    }

    function setUpOnTaiko() internal override(ForwarderERC1155Kit, BridgedTokenBeaconTestBase) {
        ForwarderERC1155Kit.setUpOnTaiko();
    }
}
