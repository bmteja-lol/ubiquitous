// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ConstantProductAMM} from "../src/ConstantProductAMM.sol";
import {MockETH, MockUSDC} from "../src/MockERC20.sol";

/// @notice Batch 3: burn (remove liquidity) + LP token (ERC-20) behaviour.
contract BurnAndLPTokenTest is Test {
    MockETH internal eth;
    MockUSDC internal usdc;
    ConstantProductAMM internal pool;

    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal carol = address(0xCA401);

    uint256 internal constant ETH_LIQ = 100e18;
    uint256 internal constant USDC_LIQ = 200_000e6;

    function setUp() public {
        eth = new MockETH();
        usdc = new MockUSDC();
        pool = new ConstantProductAMM(address(eth), address(usdc));

        eth.mint(alice, 1_000e18);
        usdc.mint(alice, 1_000_000e6);
    }

    /*//////////////////////////////////////////////////////////////
                               HELPERS
    //////////////////////////////////////////////////////////////*/

    function _addLiquidity(uint256 amountEth, uint256 amountUsdc) internal returns (uint256 liquidity) {
        vm.startPrank(alice);
        eth.transfer(address(pool), amountEth);
        usdc.transfer(address(pool), amountUsdc);
        liquidity = pool.mint(alice);
        vm.stopPrank();
    }

    function _balanceOf(address token, address who) internal view returns (uint256) {
        return token == address(eth) ? eth.balanceOf(who) : usdc.balanceOf(who);
    }

    /// @dev Map a (amount0, amount1) pair to the amount belonging to `token`.
    function _amountFor(address token, uint256 amount0, uint256 amount1) internal view returns (uint256) {
        return token == pool.token0() ? amount0 : amount1;
    }

    /// @dev Transfer LP into the pool, then burn, returning the withdrawn token amounts.
    function _burn(address who, uint256 lpAmount) internal returns (uint256 amount0, uint256 amount1) {
        vm.startPrank(who);
        pool.transfer(address(pool), lpAmount);
        (amount0, amount1) = pool.burn(who);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                               BURN TESTS
    //////////////////////////////////////////////////////////////*/

    function testBurnReturnsProportionalAssets() public {
        uint256 liq = _addLiquidity(ETH_LIQ, USDC_LIQ);
        uint256 ts = pool.totalSupply();

        uint256 b0 = _balanceOf(pool.token0(), address(pool));
        uint256 b1 = _balanceOf(pool.token1(), address(pool));
        uint256 expected0 = (liq * b0) / ts;
        uint256 expected1 = (liq * b1) / ts;

        uint256 ethBefore = eth.balanceOf(alice);
        uint256 usdcBefore = usdc.balanceOf(alice);

        (uint256 amount0, uint256 amount1) = _burn(alice, liq);

        assertEq(amount0, expected0, "amount0 not proportional");
        assertEq(amount1, expected1, "amount1 not proportional");
        assertEq(eth.balanceOf(alice) - ethBefore, _amountFor(address(eth), expected0, expected1), "METH not returned");
        assertEq(usdc.balanceOf(alice) - usdcBefore, _amountFor(address(usdc), expected0, expected1), "USDC not returned");
        assertEq(pool.balanceOf(alice), 0, "all LP should be burned");
    }

    function testBurnRoundsDown() public {
        uint256 liq = _addLiquidity(ETH_LIQ, USDC_LIQ);
        uint256 ts = pool.totalSupply();

        // Deliberately not a round number, so the division cannot be exact.
        uint256 lpAmount = 1_234_567_890_123;
        assertLt(lpAmount, liq, "test LP must be below total user liquidity");

        uint256 b0 = _balanceOf(pool.token0(), address(pool));
        uint256 b1 = _balanceOf(pool.token1(), address(pool));
        uint256 expected0 = (lpAmount * b0) / ts;
        uint256 expected1 = (lpAmount * b1) / ts;

        (uint256 amount0, uint256 amount1) = _burn(alice, lpAmount);

        assertEq(amount0, expected0, "amount0 must round down");
        assertEq(amount1, expected1, "amount1 must round down");
        assertEq(pool.balanceOf(alice), liq - lpAmount, "wrong remaining LP");
    }

    function testBurnRevertsOnZeroLiquidity() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        // No LP transferred to the pool -> nothing to burn.
        vm.startPrank(alice);
        vm.expectRevert(bytes("AMM: INSUFFICIENT_LIQUIDITY_BURNED"));
        pool.burn(alice);
        vm.stopPrank();
    }

    function testFullBurnLeavesLockedDust() public {
        uint256 liq = _addLiquidity(ETH_LIQ, USDC_LIQ);
        uint256 ts = pool.totalSupply();

        uint256 b0 = _balanceOf(pool.token0(), address(pool));
        uint256 b1 = _balanceOf(pool.token1(), address(pool));
        uint256 burned0 = (liq * b0) / ts;
        uint256 burned1 = (liq * b1) / ts;

        _burn(alice, liq);

        // Only the permanently locked LP remains.
        assertEq(pool.totalSupply(), pool.MINIMUM_LIQUIDITY(), "locked LP supply changed");
        assertEq(pool.balanceOf(address(0)), pool.MINIMUM_LIQUIDITY(), "locked LP missing");

        // The proportional rounding leaves a dust amount behind, owned by the locked LP.
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(uint256(r0), b0 - burned0, "reserve0 dust mismatch");
        assertEq(uint256(r1), b1 - burned1, "reserve1 dust mismatch");
        assertGt(uint256(r0) + uint256(r1), 0, "pool fully drained");
    }

    /*//////////////////////////////////////////////////////////////
                              LP TOKEN TESTS
    //////////////////////////////////////////////////////////////*/

    function testLpTransferAndApprove() public {
        uint256 liq = _addLiquidity(ETH_LIQ, USDC_LIQ);
        uint256 amount = liq / 10;

        vm.prank(alice);
        pool.transfer(bob, amount);
        assertEq(pool.balanceOf(alice), liq - amount, "alice LP after transfer");
        assertEq(pool.balanceOf(bob), amount, "bob LP after transfer");

        uint256 half = amount / 2;
        vm.prank(alice);
        pool.approve(bob, half);
        assertEq(pool.allowance(alice, bob), half, "allowance not set");

        vm.prank(bob);
        pool.transferFrom(alice, carol, half);

        assertEq(pool.balanceOf(carol), half, "carol LP after transferFrom");
        assertEq(pool.balanceOf(alice), liq - amount - half, "alice LP after transferFrom");
        assertEq(pool.allowance(alice, bob), 0, "allowance not decremented");
    }

    function testLpTransferFromInfiniteAllowance() public {
        uint256 liq = _addLiquidity(ETH_LIQ, USDC_LIQ);

        vm.prank(alice);
        pool.approve(bob, type(uint256).max);

        vm.prank(bob);
        pool.transferFrom(alice, carol, liq);

        assertEq(pool.allowance(alice, bob), type(uint256).max, "infinite allowance consumed");
        assertEq(pool.balanceOf(carol), liq, "carol LP mismatch");
        assertEq(pool.balanceOf(alice), 0, "alice LP mismatch");
    }
}
