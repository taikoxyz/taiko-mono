// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "../CommonTest.sol";
import "../helpers/FreeMintERC20Token.sol";

// PrankDestBridge lets us simulate a transaction to the ERC20Vault
// from a named Bridge, without having to test/run through the real Bridge code,
// outside the scope of the unit tests in the ERC20Vault.
contract PrankDestBridge {
    ERC20Vault destERC20Vault;
    TContext ctx;

    struct TContext {
        bytes32 msgHash; // messageHash
        address sender;
        uint64 srcChainId;
    }

    constructor(ERC20Vault _erc20Vault) {
        destERC20Vault = _erc20Vault;
    }

    function setERC20Vault(address addr) public {
        destERC20Vault = ERC20Vault(addr);
    }

    function context() public view returns (TContext memory) {
        return ctx;
    }

    function sendReceiveERC20ToERC20Vault(
        ERC20Vault.CanonicalERC20 calldata canonicalToken,
        address from,
        address to,
        uint64 amount,
        bytes32 msgHash,
        address srcChainERC20Vault,
        uint64 srcChainId,
        uint256 mockLibInvokeMsgValue
    )
        public
    {
        ctx.sender = srcChainERC20Vault;
        ctx.msgHash = msgHash;
        ctx.srcChainId = srcChainId;

        // Stands in for `Bridge._invokeMessageCall`.
        destERC20Vault.onMessageInvocation{
            value: mockLibInvokeMsgValue
        }(abi.encode(canonicalToken, from, to, amount));

        ctx.sender = address(0);
        ctx.msgHash = bytes32(0);
        ctx.srcChainId = 0;
    }
}

/// @dev What the ERC20Vault tests that deliver through `PrankDestBridge` share. The leaf deploys the
/// vault and the token in `setUpOnEthereum`.
abstract contract ERC20VaultTestBase is CommonTest {
    ERC20Vault internal eVault;
    FreeMintERC20Token internal eERC20Token1;
    PrankDestBridge internal tBridge;

    function setUpOnTaiko() internal virtual override {
        tBridge = new PrankDestBridge(eVault);
        register("bridge", address(tBridge));
    }

    function _canonical() internal view returns (ERC20Vault.CanonicalERC20 memory) {
        return _canonical(eERC20Token1, taikoChainId);
    }

    function _canonical(
        FreeMintERC20Token _token,
        uint64 _chainId
    )
        internal
        view
        returns (ERC20Vault.CanonicalERC20 memory)
    {
        return ERC20Vault.CanonicalERC20({
            chainId: _chainId,
            addr: address(_token),
            decimals: _token.decimals(),
            symbol: _token.symbol(),
            name: _token.name()
        });
    }

    /// @dev Delivers `_amount` of `_ctoken` to Bob, the way the bridge delivers a `sendToken` from
    /// the other chain.
    function _receive(ERC20Vault.CanonicalERC20 memory _ctoken, uint64 _amount) internal {
        tBridge.sendReceiveERC20ToERC20Vault(
            _ctoken, Alice, Bob, _amount, bytes32(0), address(eVault), ethereumChainId, 0
        );
    }

    /// @dev Builds a message shaped like one this vault would have sent, so it can be handed back
    /// through `onMessageRecalled`.
    function _recallMessage(
        ERC20Vault.CanonicalERC20 memory _ctoken,
        uint64 _amount
    )
        internal
        view
        returns (IBridge.Message memory)
    {
        bytes memory inner = abi.encode(_ctoken, Alice, Bob, uint256(_amount));
        return IBridge.Message({
            id: 0,
            fee: 0,
            gasLimit: 0,
            from: address(eVault),
            srcChainId: taikoChainId,
            srcOwner: Alice,
            destChainId: ethereumChainId,
            destOwner: Alice,
            to: address(0),
            value: 0,
            data: abi.encodeCall(ERC20Vault.onMessageInvocation, (inner))
        });
    }
}
