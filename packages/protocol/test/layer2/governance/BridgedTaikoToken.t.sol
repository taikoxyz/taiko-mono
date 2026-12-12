// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.24;

import "../../shared/CommonTest.sol";
import "src/layer2/mainnet/BridgedTaikoToken.sol";
import "src/shared/common/EssentialContract.sol";

contract BridgedTaikoTokenTest is CommonTest {
    BridgedTaikoToken token;

    function deployBridgedTaikoToken() internal returns (BridgedTaikoToken) {
        return BridgedTaikoToken(
            deploy({
                name: "taiko_token",
                impl: address(new BridgedTaikoToken(deployer, false)),
                data: abi.encodeCall(BridgedTaikoToken.init, (address(0)))
            })
        );
    }

    function setUpOnTaiko() internal override {
        token = deployBridgedTaikoToken();
    }

    function test_init() public view {
        assertEq(token.name(), "Taiko Token");
        assertEq(token.symbol(), "TAIKO");
        assertEq(token.owner(), deployer);
    }

    /// @dev L2 retains legacy ECDSA for delegated accounts until its own implementation upgrade.
    function test_permitAndDelegateBySig_DelegatedOwnerWhenUnrestricted() public onTaiko {
        assertFalse(token.restrictECDSA());
        vm.etch(Alice, abi.encodePacked(hex"ef0100", address(this)));
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 permitHash = keccak256(
            abi.encode(
                keccak256(
                    "Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)"
                ),
                Alice,
                Bob,
                1 ether,
                0,
                deadline
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = _signAsAlice(permitHash);
        token.permit(Alice, Bob, 1 ether, deadline, v, r, s);
        assertEq(token.allowance(Alice, Bob), 1 ether);
        assertEq(token.nonces(Alice), 1);

        bytes32 delegationHash = keccak256(
            abi.encode(
                keccak256("Delegation(address delegatee,uint256 nonce,uint256 expiry)"),
                Carol,
                1,
                deadline
            )
        );
        (v, r, s) = _signAsAlice(delegationHash);
        token.delegateBySig(Carol, 1, deadline, v, r, s);
        assertEq(token.delegates(Alice), Carol);
        assertEq(token.nonces(Alice), 2);
    }

    function _signAsAlice(bytes32 _structHash) private view returns (uint8, bytes32, bytes32) {
        bytes32 digest =
            keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), _structHash));
        return vm.sign(0x1, digest);
    }

    function test_mint_and_burn() public {
        uint256 mintAmount = 1000 ether;
        uint256 burnAmount = 500 ether;

        vm.startPrank(deployer);
        token.mint(Alice, mintAmount);
        assertEq(token.balanceOf(Alice), mintAmount);

        token.mint(deployer, mintAmount);
        assertEq(token.balanceOf(deployer), mintAmount);
        token.burn(burnAmount);
        assertEq(token.balanceOf(deployer), mintAmount - burnAmount);
    }

    function test_mint_unauthorized() public {
        vm.prank(Alice);
        vm.expectRevert();
        token.mint(Bob, 1000 ether);
    }

    function test_burn_unauthorized() public {
        vm.prank(Alice);
        vm.expectRevert();
        token.burn(500 ether);
    }

    function test_canonical() public view {
        (address canonicalAddr, uint256 chainId) = token.canonical();
        assertEq(canonicalAddr, 0x10dea67478c5F8C5E2D90e5E9B26dBe60c54d800);
        assertEq(chainId, 1);
    }

    function test_pause() public {
        uint256 mintAmount = 1000 ether;

        vm.startPrank(deployer);
        token.pause();

        vm.expectRevert(EssentialContract.INVALID_PAUSE_STATUS.selector);
        token.mint(Alice, mintAmount);
    }
}
