// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ForwarderERC1155Kit,
    ForwarderERC20V2Kit,
    ForwarderERC721Kit,
    ForwarderKit,
    TokenCall
} from "./BridgedTokenForwarder.h.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

/// @dev What the hop through the forwarder costs, where the cost decides whether a call works at
/// all: ERC-165 allows `supportsInterface` 30,000 gas, and a third party that asks a token through
/// `ERC165Checker` gives it no more and takes a call that runs out of it for a no.
/// @dev The tokens are deployed in `setUp`, which forge runs as a transaction of its own: in a
/// test, the first call to an account pays for a cold account, as the first call of a
/// transaction on a chain does. The tests check that they measure what they mean to.
/// @dev The bounds are in units of a cold account access rather than measured numbers, so that
/// they hold for whatever settings the contracts are compiled with. Measured with the settings
/// of foundry.toml, for the three kinds of tokens: the first `supportsInterface` of a transaction
/// takes about 17,000 of the 30,000 gas; a transfer takes about 3,200 gas more than on a beacon
/// proxy token while the token and its forwarder are cold, and a call about 700 gas more once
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

    /// @dev The worst case: nothing on the way was touched before in the transaction, neither the
    /// forwarder nor the vault, its implementation or the bridged token implementation.
    function test_supportsInterface_FitsGasOfERC165CheckerWhenEveryAccountIsCold() public view {
        bytes memory data = abi.encodeCall(IERC165.supportsInterface, (type(IERC165).interfaceId));

        (bool success, bytes memory returnData) = forwarded.staticcall{ gas: ERC165_GAS }(data);
        uint256 gasUsed = vm.lastCallGas().gasTotalUsed;

        assertTrue(success, "out of gas");
        assertTrue(abi.decode(returnData, (bool)));
        // Had the four accounts behind the token been warm, the call would have taken less than
        // the accesses to them alone cost.
        assertGt(gasUsed, 4 * COLD_ACCOUNT_ACCESS, "the accounts were not cold");
        // Room is left for an implementation whose answer costs more than those of today.
        assertLt(gasUsed, ERC165_GAS - 5000, "less than 5,000 gas to spare");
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
        assertGt(hop, COLD_ACCOUNT_ACCESS, "the forwarder was not cold");
        assertLt(hop, 2 * COLD_ACCOUNT_ACCESS, "more than one account more, or a costly hop");

        // Once everything is warm, the hop alone is left.
        bytes memory view_ = abi.encodeCall(IERC165.supportsInterface, (type(IERC165).interfaceId));
        hop = _gasOfView(forwarded, view_) - _gasOfView(viaBeacon, view_);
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
}

/// @dev `ForwarderGasTests` for a legacy ERC721.
contract TestBridgedTokenForwarder_gas_ERC721 is ForwarderERC721Kit, ForwarderGasTests {
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }
}

/// @dev `ForwarderGasTests` for a legacy ERC1155.
contract TestBridgedTokenForwarder_gas_ERC1155 is ForwarderERC1155Kit, ForwarderGasTests {
    function setUp() public override {
        super.setUp();
        _setUpTokens();
    }
}
