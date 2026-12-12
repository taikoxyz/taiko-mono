// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "test/shared/CommonTest.sol";

contract TaikoTokenTest is CommonTest {
    // Same type hash as OZ ERC20VotesUpgradeable's `_DELEGATION_TYPEHASH`.
    bytes32 private constant _DELEGATION_TYPEHASH =
        keccak256("Delegation(address delegatee,uint256 nonce,uint256 expiry)");
    uint256 private constant _SIGNER_PK = 0xA11CE;

    TaikoToken internal token;

    event VotingPowerRenounced(address indexed account);
    event DelegateChanged(
        address indexed delegator, address indexed fromDelegate, address indexed toDelegate
    );

    function setUpOnEthereum() internal override {
        token = deployTaikoToken();
    }

    function _seed(address _to, uint256 _amount) internal {
        assertTrue(token.transfer(_to, _amount));
        vm.prank(_to);
        token.delegate(_to);
    }

    function _advance() internal {
        mineOneBlockAndWrap(1);
    }

    /// @dev Signs an EIP-712 `Delegation` for `delegateBySig` against the token's domain.
    function _signDelegation(
        uint256 _pk,
        address _delegatee,
        uint256 _nonce,
        uint256 _expiry
    )
        internal
        view
        returns (uint8 v_, bytes32 r_, bytes32 s_)
    {
        bytes32 structHash =
            keccak256(abi.encode(_DELEGATION_TYPEHASH, _delegatee, _nonce, _expiry));
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (v_, r_, s_) = vm.sign(_pk, digest);
    }

    function test_init() public view {
        assertEq(token.name(), "Taiko Token");
        assertEq(token.symbol(), "TAIKO");
        assertEq(token.totalSupply(), 1_000_000_000 ether);
    }

    function test_renounceVotingPower_succeeds() public {
        _seed(Alice, 100 ether);
        _advance();

        assertEq(token.getVotes(Alice), 100 ether);
        assertFalse(token.hasRenouncedVotingPower(Alice));

        vm.expectEmit();
        emit VotingPowerRenounced(Alice);
        vm.prank(Alice);
        token.renounceVotingPower();

        assertTrue(token.hasRenouncedVotingPower(Alice));
        assertEq(token.getVotes(Alice), 0);
    }

    function test_renounceVotingPower_doesNotReduceTotalVotingSupply() public {
        _seed(Alice, 100 ether);
        _seed(Bob, 50 ether);
        _advance();

        uint256 t1 = block.timestamp - 1;
        uint256 supplyBefore = token.getPastTotalSupply(t1);

        vm.prank(Alice);
        token.renounceVotingPower();
        _advance();

        uint256 t2 = block.timestamp - 1;
        uint256 supplyAfter = token.getPastTotalSupply(t2);

        assertEq(supplyAfter, supplyBefore);
        assertEq(token.getPastVotes(Alice, t2), 0);
        assertEq(token.getPastVotes(Bob, t2), 50 ether);
    }

    function test_renounceVotingPower_RevertWhen_AlreadyRenounced() public {
        vm.startPrank(Alice);
        token.renounceVotingPower();

        vm.expectRevert(TaikoToken.TT_VOTING_POWER_RENOUNCED.selector);
        token.renounceVotingPower();
        vm.stopPrank();
    }

    function test_renounceVotingPower_RevertWhen_HardcodedNonVotingAccount() public {
        vm.prank(token.TAIKO_FOUNDATION_TREASURY());
        vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
        token.renounceVotingPower();

        vm.prank(token.TAIKO_DAO_CONTROLLER());
        vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
        token.renounceVotingPower();

        vm.prank(token.TAIKO_ERC20_VAULT());
        vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
        token.renounceVotingPower();
    }

    function test_delegate_afterRenounce_doesNotRestoreVotes() public {
        _seed(Alice, 100 ether);
        vm.prank(Alice);
        token.renounceVotingPower();

        vm.prank(Alice);
        token.delegate(Bob);
        _advance();

        assertEq(token.getVotes(Alice), 0);
        assertEq(token.getPastVotes(Alice, block.timestamp - 1), 0);
    }

    function test_getPastVotes_returnsZeroForRenouncedAccount() public {
        _seed(Alice, 100 ether);
        _advance();

        uint256 tBefore = block.timestamp - 1;
        assertEq(token.getPastVotes(Alice, tBefore), 100 ether);

        vm.prank(Alice);
        token.renounceVotingPower();
        _advance();

        assertEq(token.getPastVotes(Alice, tBefore), 0);
        assertEq(token.getPastVotes(Alice, block.timestamp - 1), 0);
    }

    function test_renouncedAccount_canStillTransferAndReceive() public {
        _seed(Alice, 100 ether);

        vm.prank(Alice);
        token.renounceVotingPower();

        vm.prank(Alice);
        assertTrue(token.transfer(Bob, 30 ether));
        assertEq(token.balanceOf(Alice), 70 ether);
        assertEq(token.balanceOf(Bob), 30 ether);

        assertTrue(token.transfer(Alice, 10 ether));
        assertEq(token.balanceOf(Alice), 80 ether);

        _advance();
        assertEq(token.getVotes(Alice), 0);
        assertEq(token.getPastVotes(Alice, block.timestamp - 1), 0);
    }

    function test_hasRenouncedVotingPower_returnsExpected() public {
        assertFalse(token.hasRenouncedVotingPower(Alice));
        assertFalse(token.hasRenouncedVotingPower(Bob));

        vm.prank(Alice);
        token.renounceVotingPower();

        assertTrue(token.hasRenouncedVotingPower(Alice));
        assertFalse(token.hasRenouncedVotingPower(Bob));
    }

    function test_inboundDelegatorLosesPower_whenDelegateRenounces() public {
        assertTrue(token.transfer(Bob, 75 ether));
        vm.prank(Bob);
        token.delegate(Alice);
        _advance();

        assertEq(token.getVotes(Alice), 75 ether);

        vm.prank(Alice);
        token.renounceVotingPower();
        _advance();

        uint256 t = block.timestamp - 1;
        assertEq(token.getVotes(Alice), 0);
        assertEq(token.getPastVotes(Alice, t), 0);

        vm.prank(Bob);
        token.delegate(Carol);
        _advance();

        assertEq(token.getVotes(Carol), 75 ether);
    }

    // ---------------------------------------------------------------
    // init2
    // ---------------------------------------------------------------

    function test_init2_SelfDelegatesNonVotingAccounts() public {
        // `deployTaikoToken` only runs `init`, so no non-voting account has delegated yet.
        address[] memory accounts = token.getNonVotingAccounts();
        for (uint256 i; i < accounts.length; ++i) {
            assertEq(token.delegates(accounts[i]), address(0));
        }

        // Fund the treasury first, so its self-delegation has to move real voting units.
        assertTrue(token.transfer(token.TAIKO_FOUNDATION_TREASURY(), 10 ether));

        // `init2` calls the parent `_delegate` directly, so non-voting accounts still self-delegate.
        token.init2();

        for (uint256 i; i < accounts.length; ++i) {
            assertEq(token.delegates(accounts[i]), accounts[i]);
        }

        _advance();
        assertEq(token.getPastTotalSupply(block.timestamp - 1), token.totalSupply() - 10 ether);
    }

    // ---------------------------------------------------------------
    // delegate
    // ---------------------------------------------------------------

    function test_delegate_RevertWhen_DelegateeIsNonVotingAccount() public {
        _seed(Alice, 100 ether);

        address[] memory accounts = token.getNonVotingAccounts();
        for (uint256 i; i < accounts.length; ++i) {
            vm.prank(Alice);
            vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
            token.delegate(accounts[i]);
        }

        assertEq(token.delegates(Alice), Alice);
        assertEq(token.getVotes(Alice), 100 ether);
    }

    function test_delegate_RevertWhen_DelegatorIsNonVotingAccount() public {
        token.init2();

        vm.prank(token.TAIKO_FOUNDATION_TREASURY());
        vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
        token.delegate(Alice);

        vm.prank(token.TAIKO_DAO_CONTROLLER());
        vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
        token.delegate(Alice);

        vm.prank(token.TAIKO_ERC20_VAULT());
        vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
        token.delegate(Alice);

        // The self-delegation set by `init2` stays in place.
        assertEq(
            token.delegates(token.TAIKO_FOUNDATION_TREASURY()), token.TAIKO_FOUNDATION_TREASURY()
        );
        assertEq(token.delegates(token.TAIKO_DAO_CONTROLLER()), token.TAIKO_DAO_CONTROLLER());
        assertEq(token.delegates(token.TAIKO_ERC20_VAULT()), token.TAIKO_ERC20_VAULT());
    }

    // ---------------------------------------------------------------
    // delegateBySig
    // ---------------------------------------------------------------

    function test_delegateBySig_RevertWhen_DelegateeIsNonVotingAccount() public {
        address signer = vm.addr(_SIGNER_PK);
        _seed(signer, 100 ether);
        _advance();

        uint256 supplyBefore = token.getPastTotalSupply(block.timestamp - 1);
        uint256 expiry = block.timestamp + 1 hours;

        // Each attempt reverts, so the nonce is never consumed and stays 0.
        address[] memory accounts = token.getNonVotingAccounts();
        for (uint256 i; i < accounts.length; ++i) {
            (uint8 v, bytes32 r, bytes32 s) = _signDelegation(_SIGNER_PK, accounts[i], 0, expiry);
            vm.prank(Carol); // anyone may relay a signed delegation
            vm.expectRevert(TaikoToken.TT_NON_VOTING_ACCOUNT.selector);
            token.delegateBySig(accounts[i], 0, expiry, v, r, s);
        }

        assertEq(token.nonces(signer), 0);
        assertEq(token.delegates(signer), signer);
        assertEq(token.getVotes(signer), 100 ether);

        // The voting supply is unchanged.
        _advance();
        assertEq(token.getPastTotalSupply(block.timestamp - 1), supplyBefore);
    }

    function test_delegateBySig_RevertWhen_SignerHasCode() public {
        address signer = vm.addr(_SIGNER_PK);
        _seed(signer, 100 ether);
        uint256 expiry = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signDelegation(_SIGNER_PK, Bob, 0, expiry);
        vm.etch(signer, hex"00");

        vm.expectRevert(TaikoTokenBase.TT_SIGNER_HAS_CODE.selector);
        token.delegateBySig(Bob, 0, expiry, v, r, s);
        assertEq(token.nonces(signer), 0);
        assertEq(token.delegates(signer), signer);

        vm.prank(signer);
        token.delegate(Bob);
        assertEq(token.getVotes(Bob), 100 ether);
    }

    function test_delegateBySig_MovesVotesToVotingAccount() public {
        address signer = vm.addr(_SIGNER_PK);
        _seed(signer, 100 ether);

        uint256 expiry = block.timestamp + 1 hours;
        (uint8 v, bytes32 r, bytes32 s) = _signDelegation(_SIGNER_PK, Bob, 0, expiry);

        vm.expectEmit();
        emit DelegateChanged(signer, signer, Bob);
        vm.prank(Carol); // anyone may relay a signed delegation
        token.delegateBySig(Bob, 0, expiry, v, r, s);
        _advance();

        assertEq(token.delegates(signer), Bob);
        assertEq(token.nonces(signer), 1);
        assertEq(token.getVotes(signer), 0);
        assertEq(token.getVotes(Bob), 100 ether);
        assertEq(token.getPastVotes(Bob, block.timestamp - 1), 100 ether);
    }

    // ---------------------------------------------------------------
    // getVotes
    // ---------------------------------------------------------------

    function test_getVotes_ReturnsZeroForNonVotingAccounts() public {
        // Self-delegate the non-voting accounts, then fund them so their raw checkpoints hold
        // votes. address(0) cannot receive tokens and stays at zero.
        token.init2();
        assertTrue(token.transfer(token.TAIKO_FOUNDATION_TREASURY(), 10 ether));
        assertTrue(token.transfer(token.TAIKO_DAO_CONTROLLER(), 20 ether));
        assertTrue(token.transfer(token.TAIKO_ERC20_VAULT(), 30 ether));
        _seed(Alice, 100 ether);
        _advance();

        uint256 t = block.timestamp - 1;
        address[] memory accounts = token.getNonVotingAccounts();
        for (uint256 i; i < accounts.length; ++i) {
            assertEq(token.delegates(accounts[i]), accounts[i]);
            assertEq(token.getVotes(accounts[i]), 0);
            assertEq(token.getPastVotes(accounts[i], t), 0);
        }

        // Voting accounts are unaffected, and the voting supply excludes the 60 ether held by
        // the non-voting accounts.
        assertEq(token.getVotes(Alice), 100 ether);
        assertEq(token.getPastTotalSupply(t), token.totalSupply() - 60 ether);
    }
}
