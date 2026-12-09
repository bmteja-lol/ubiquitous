// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ConstantProductAMM} from "../src/ConstantProductAMM.sol";
import {MockETH, MockUSDC} from "../src/MockERC20.sol";

/// @notice Batch 1: constructor + mint (add liquidity).
///         The pool never calls transferFrom — users transfer tokens to it and then call mint.
contract ConstantProductAMMTest is Test {
    MockETH internal eth;
    MockUSDC internal usdc;
    ConstantProductAMM internal pool;

    address internal alice = address(0xA11CE);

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

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    /// @dev token0/token1 are sorted by address, which depends on deployment order.
    ///      Look a token's reserve up by token address instead of assuming an index.
    function _reserveFor(uint112 reserve0_, uint112 reserve1_, address token) internal view returns (uint256) {
        return token == pool.token0() ? uint256(reserve0_) : uint256(reserve1_);
    }

    function _sqrt(uint256 y) internal pure returns (uint256 z) {
        if (y > 3) {
            z = y;
            uint256 x = y / 2 + 1;
            while (x < z) {
                z = x;
                x = (y / x + x) / 2;
            }
        } else if (y != 0) {
            z = 1;
        }
    }

    /*//////////////////////////////////////////////////////////////
                            CONSTRUCTOR TESTS
    //////////////////////////////////////////////////////////////*/

    function testConstructorSortsTokens() public {
        // Same pair deployed with the arguments in reverse order must sort identically.
        ConstantProductAMM reversed = new ConstantProductAMM(address(usdc), address(eth));

        (address expected0, address expected1) =
            address(eth) < address(usdc) ? (address(eth), address(usdc)) : (address(usdc), address(eth));

        assertEq(pool.token0(), expected0, "token0 not sorted");
        assertEq(pool.token1(), expected1, "token1 not sorted");
        assertEq(reversed.token0(), expected0, "reversed token0 not sorted");
        assertEq(reversed.token1(), expected1, "reversed token1 not sorted");
        assertLt(uint160(pool.token0()), uint160(pool.token1()), "token0 must be < token1");
    }

    function testConstructorRejectsIdenticalTokens() public {
        vm.expectRevert(bytes("AMM: IDENTICAL_TOKENS"));
        new ConstantProductAMM(address(eth), address(eth));
    }

    function testConstructorRejectsZeroAddress() public {
        vm.expectRevert(bytes("AMM: ZERO_ADDRESS"));
        new ConstantProductAMM(address(0), address(usdc));

        vm.expectRevert(bytes("AMM: ZERO_ADDRESS"));
        new ConstantProductAMM(address(eth), address(0));
    }

    /*//////////////////////////////////////////////////////////////
                               MINT TESTS
    //////////////////////////////////////////////////////////////*/

    function testFirstMintLocksMinimumLiquidity() public {
        uint256 expected = _sqrt(ETH_LIQ * USDC_LIQ) - pool.MINIMUM_LIQUIDITY();

        uint256 liquidity = _addLiquidity(ETH_LIQ, USDC_LIQ);

        assertEq(liquidity, expected, "unexpected first-mint liquidity");
        assertEq(pool.balanceOf(alice), expected, "alice LP mismatch");
        assertEq(pool.balanceOf(address(0)), pool.MINIMUM_LIQUIDITY(), "minimum liquidity not locked");
        assertEq(pool.totalSupply(), expected + pool.MINIMUM_LIQUIDITY(), "totalSupply mismatch");
    }

    function testFirstMintRevertsOnTinyDeposit() public {
        // sqrt(1000 * 1000) - 1000 == 0 -> nothing minted
        vm.startPrank(alice);
        eth.transfer(address(pool), 1_000);
        usdc.transfer(address(pool), 1_000);

        vm.expectRevert(bytes("AMM: INSUFFICIENT_LIQUIDITY_MINTED"));
        pool.mint(alice);
        vm.stopPrank();
    }

    function testSecondMintIsProportional() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);
        uint256 supplyBefore = pool.totalSupply();

        uint256 amountEth = 10e18;
        uint256 amountUsdc = 20_000e6;

        uint256 expected = _min((amountEth * supplyBefore) / ETH_LIQ, (amountUsdc * supplyBefore) / USDC_LIQ);
        uint256 liquidity = _addLiquidity(amountEth, amountUsdc);

        assertEq(liquidity, expected, "second mint not proportional");
        assertEq(pool.totalSupply(), supplyBefore + expected, "supply did not grow by liquidity");
        assertEq(pool.balanceOf(address(0)), pool.MINIMUM_LIQUIDITY(), "locked liquidity changed");
    }

    function testMintOffRatioUsesMinimum() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);
        uint256 supplyBefore = pool.totalSupply();

        // 10 METH is paired with 40k USDC, but the pool ratio only credits ~20k USDC.
        uint256 amountEth = 10e18;
        uint256 amountUsdc = 40_000e6;

        uint256 ethSide = (amountEth * supplyBefore) / ETH_LIQ;
        uint256 usdcSide = (amountUsdc * supplyBefore) / USDC_LIQ;
        assertLt(ethSide, usdcSide, "test setup should be limited by METH");

        uint256 liquidity = _addLiquidity(amountEth, amountUsdc);
        assertEq(liquidity, ethSide, "should credit the limiting side");

        // The excess USDC becomes part of the reserves, owned by LPs.
        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(_reserveFor(r0, r1, address(eth)), ETH_LIQ + amountEth, "METH reserve mismatch");
        assertEq(_reserveFor(r0, r1, address(usdc)), USDC_LIQ + amountUsdc, "USDC reserve mismatch");
    }

    function testMintUpdatesReserves() public {
        (uint112 r0Before, uint112 r1Before) = pool.getReserves();
        assertEq(uint256(r0Before), 0, "reserve0 should start at 0");
        assertEq(uint256(r1Before), 0, "reserve1 should start at 0");

        _addLiquidity(ETH_LIQ, USDC_LIQ);

        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(_reserveFor(r0, r1, address(eth)), ETH_LIQ, "METH reserve not updated");
        assertEq(_reserveFor(r0, r1, address(usdc)), USDC_LIQ, "USDC reserve not updated");

        assertEq(eth.balanceOf(address(pool)), ETH_LIQ, "METH reserve != actual balance");
        assertEq(usdc.balanceOf(address(pool)), USDC_LIQ, "USDC reserve != actual balance");
    }

    /*//////////////////////////////////////////////////////////////
                               SWAP TESTS
    //////////////////////////////////////////////////////////////*/

    event Swap(
        address indexed sender,
        uint256 amount0In,
        uint256 amount1In,
        uint256 amount0Out,
        uint256 amount1Out,
        address indexed to
    );

    function testSwapExactInMatchesFormula() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        uint256 amountIn = 1e18;
        uint256 expected = _quote(address(eth), amountIn);

        // Reference value for a 100 METH / 200,000 USDC pool.
        assertEq(expected, 1_974_316_068, "quote mismatch");

        uint256 usdcBefore = usdc.balanceOf(alice);
        _swapOut(address(eth), amountIn, expected, alice);

        assertEq(usdc.balanceOf(alice) - usdcBefore, expected, "alice did not receive output");

        (uint112 r0, uint112 r1) = pool.getReserves();
        assertEq(_reserveFor(r0, r1, address(eth)), ETH_LIQ + amountIn, "METH reserve mismatch");
        assertEq(_reserveFor(r0, r1, address(usdc)), USDC_LIQ - expected, "USDC reserve mismatch");
    }

    function testSwapChargesFeeAndGrowsK() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        (uint112 r0, uint112 r1) = pool.getReserves();
        uint256 kBefore = uint256(r0) * uint256(r1);

        uint256 amountIn = 1e18;
        uint256 reserveIn = _reserveFor(r0, r1, address(eth));
        uint256 reserveOut = _reserveFor(r0, r1, address(usdc));
        uint256 noFeeOut = (amountIn * reserveOut) / reserveIn;
        uint256 expected = _quote(address(eth), amountIn);

        // The 0.3% fee makes the realized output strictly smaller than a fee-free quote.
        assertLt(expected, noFeeOut, "fee not applied");

        _swapOut(address(eth), amountIn, expected, alice);
        assertEq(pool.totalSupply(), pool.balanceOf(alice) + pool.MINIMUM_LIQUIDITY(), "LP supply changed by swap");

        (uint112 n0, uint112 n1) = pool.getReserves();
        uint256 kAfter = uint256(n0) * uint256(n1);
        assertGt(kAfter, kBefore, "k should grow from fees");
    }

    function testSwapRevertsOnExcessOutput() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        uint256 amountIn = 1e18;
        uint256 expected = _quote(address(eth), amountIn);
        (uint256 amount0Out, uint256 amount1Out) = _outs(address(usdc), expected + 1);

        vm.startPrank(alice);
        eth.transfer(address(pool), amountIn);
        vm.expectRevert(bytes("AMM: K"));
        pool.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();
    }

    function testSwapRevertsWithoutInput() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        uint256 amountOut = _quote(address(eth), 1e18);
        (uint256 amount0Out, uint256 amount1Out) = _outs(address(usdc), amountOut);

        vm.startPrank(alice);
        vm.expectRevert(bytes("AMM: INSUFFICIENT_INPUT_AMOUNT"));
        pool.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();
    }

    function testSwapRevertsOnZeroOutput() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        vm.startPrank(alice);
        vm.expectRevert(bytes("AMM: INSUFFICIENT_OUTPUT_AMOUNT"));
        pool.swap(0, 0, alice);
        vm.stopPrank();
    }

    function testSwapCannotDrainReserve() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        (uint112 r0, uint112 r1) = pool.getReserves();
        uint256 reserveOut = _reserveFor(r0, r1, address(usdc));
        (uint256 amount0Out, uint256 amount1Out) = _outs(address(usdc), reserveOut);

        vm.startPrank(alice);
        vm.expectRevert(bytes("AMM: INSUFFICIENT_LIQUIDITY"));
        pool.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();
    }

    function testSwapBothDirections() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        uint256 ethIn = 1e18;
        uint256 usdcOut = _quote(address(eth), ethIn);
        uint256 usdcBefore = usdc.balanceOf(alice);
        _swapOut(address(eth), ethIn, usdcOut, alice);
        assertEq(usdc.balanceOf(alice), usdcBefore + usdcOut, "METH->USDC failed");

        uint256 usdcIn = usdcOut; // sell back what we just received
        uint256 ethOut = _quote(address(usdc), usdcIn);
        uint256 ethBefore = eth.balanceOf(alice);
        _swapOut(address(usdc), usdcIn, ethOut, alice);

        assertEq(eth.balanceOf(alice), ethBefore + ethOut, "USDC->METH failed");
        assertLt(ethOut, ethIn, "round trip should lose value to fees");
    }

    function testSwapEmitsEvent() public {
        _addLiquidity(ETH_LIQ, USDC_LIQ);

        uint256 amountIn = 1e18;
        uint256 amountOut = _quote(address(eth), amountIn);
        (uint256 amount0Out, uint256 amount1Out) = _outs(address(usdc), amountOut);
        bool ethIsToken0 = address(eth) == pool.token0();

        uint256 amount0In = ethIsToken0 ? amountIn : 0;
        uint256 amount1In = ethIsToken0 ? 0 : amountIn;

        vm.startPrank(alice);
        eth.transfer(address(pool), amountIn);

        vm.expectEmit(true, true, true, true, address(pool));
        emit Swap(alice, amount0In, amount1In, amount0Out, amount1Out, alice);
        pool.swap(amount0Out, amount1Out, alice);
        vm.stopPrank();
    }

    /*//////////////////////////////////////////////////////////////
                             SWAP HELPERS
    //////////////////////////////////////////////////////////////*/

    function _getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        uint256 amountInWithFee = amountIn * 997;
        return (amountInWithFee * reserveOut) / (reserveIn * 1000 + amountInWithFee);
    }

    /// @dev Expected output for `amountIn` of `tokenIn` against current reserves.
    function _quote(address tokenIn, uint256 amountIn) internal view returns (uint256) {
        (uint112 r0, uint112 r1) = pool.getReserves();
        uint256 reserveIn = _reserveFor(r0, r1, tokenIn);
        address tokenOut = tokenIn == address(eth) ? address(usdc) : address(eth);
        uint256 reserveOut = _reserveFor(r0, r1, tokenOut);
        return _getAmountOut(amountIn, reserveIn, reserveOut);
    }

    function _outs(address tokenOut, uint256 amountOut) internal view returns (uint256 amount0Out, uint256 amount1Out) {
        amount0Out = tokenOut == pool.token0() ? amountOut : 0;
        amount1Out = tokenOut == pool.token1() ? amountOut : 0;
    }

    /// @dev Transfer `amountIn` of `tokenIn`, then swap for exactly `amountOut` of the other token.
    function _swapOut(address tokenIn, uint256 amountIn, uint256 amountOut, address to) internal {
        address tokenOut = tokenIn == address(eth) ? address(usdc) : address(eth);
        (uint256 amount0Out, uint256 amount1Out) = _outs(tokenOut, amountOut);

        vm.startPrank(alice);
        if (tokenIn == address(eth)) eth.transfer(address(pool), amountIn);
        else usdc.transfer(address(pool), amountIn);
        pool.swap(amount0Out, amount1Out, to);
        vm.stopPrank();
    }
}
