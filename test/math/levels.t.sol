// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Test} from "forge-std/Test.sol";
import {
    LEVEL_TICK_SPACING,
    MIN_LEVEL,
    MAX_LEVEL,
    InvalidLevel,
    requireValidLevel,
    levelToPriceX128,
    mulPriceX128Down,
    mulPriceX128Up,
    divPriceX128Down
} from "../../src/math/levels.sol";
import {MIN_TICK, MAX_TICK} from "../../src/math/constants.sol";
import {tickToSqrtRatio, InvalidTick} from "../../src/math/ticks.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

contract LevelsTest is Test {
    uint256 constant Q128 = 1 << 128;

    /// forge-config: default.allow_internal_expect_revert = true
    function test_requireValidLevel(int24 level) public {
        if (level < MIN_LEVEL || level > MAX_LEVEL) {
            vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, level));
        }
        requireValidLevel(level);
    }

    function test_requireValidLevel_boundaries() public pure {
        requireValidLevel(MIN_LEVEL);
        requireValidLevel(MAX_LEVEL);
        requireValidLevel(0);
    }

    /// forge-config: default.allow_internal_expect_revert = true
    function test_requireValidLevel_firstRejected() public {
        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, MAX_LEVEL + 1));
        requireValidLevel(MAX_LEVEL + 1);
    }

    /// forge-config: default.allow_internal_expect_revert = true
    function test_requireValidLevel_firstRejectedBelow() public {
        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, MIN_LEVEL - 1));
        requireValidLevel(MIN_LEVEL - 1);
    }

    /// forge-config: default.allow_internal_expect_revert = true
    function test_requireValidLevel_ignoresDirtyUpperBits(int24 level, uint256 dirt) public {
        level = int24(bound(level, MIN_LEVEL, MAX_LEVEL));
        int24 dirty;
        assembly ("memory-safe") {
            dirty := or(and(level, 0xffffff), shl(24, dirt))
        }
        requireValidLevel(dirty);
    }

    function test_levelRangeIsTheTickRange() public pure {
        assertEq(int256(MAX_LEVEL), int256(MAX_TICK) / LEVEL_TICK_SPACING);
        assertEq(int256(MIN_LEVEL), int256(MIN_TICK) / LEVEL_TICK_SPACING);
        assertEq(MIN_LEVEL, -MAX_LEVEL);
        // one more level in either direction is outside of the tick range
        assertGt((int256(MAX_LEVEL) + 1) * LEVEL_TICK_SPACING, int256(MAX_TICK));
    }

    /// @dev Reference values are floor(1.000001^(100 * level) * 2**128) computed with 200 digit decimals
    function test_levelToPriceX128_examples() public pure {
        assertEq(levelToPriceX128(0), Q128);

        _assertPrice(1, 340316396842083298561446798436459715945);
        _assertPrice(-1, 340248340402613897589817814458911858597);
        _assertPrice(100, 343702259845779918805658838718623191563);
        _assertPrice(-100, 336896502482329913659821331655133137949);
        // 6932 levels is one doubling of the price
        _assertPrice(6932, 680600445943409436361928632019754252686);
        _assertPrice(-6932, 170132255903552663375964971364753314690);
        _assertPrice(250000, 24501691303578264137873853261530382620115105482395);
        _assertPrice(-250000, 4725881483145032653014896883);
        _assertPrice(880000, 56199796570376663325273103967749239384158698193437891929504684571514524071797);
        _assertPrice(MAX_LEVEL, 115782424122616857174244222891191588926584279230367903490803420478065673670193);

        // at the low end the Q128.128 container has only a few significant bits left
        assertEq(levelToPriceX128(-880000), 2);
        assertEq(levelToPriceX128(MIN_LEVEL), 1);
    }

    function _assertPrice(int24 level, uint256 expected) private pure {
        // within 1e-15 of the exact value
        assertApproxEqRel(levelToPriceX128(level), expected, 1e3);
    }

    function test_levelToPriceX128_isTheSquareOfTheSqrtRatio(int24 level) public pure {
        level = int24(bound(level, MIN_LEVEL, MAX_LEVEL));
        uint256 sqrtRatio = tickToSqrtRatio(int32(level) * LEVEL_TICK_SPACING).toFixed();
        assertEq(levelToPriceX128(level), FixedPointMathLib.fullMulDiv(sqrtRatio, sqrtRatio, Q128));
    }

    function test_levelToPriceX128_isNonDecreasing(int24 level) public pure {
        level = int24(bound(level, MIN_LEVEL, MAX_LEVEL - 1));
        assertLe(levelToPriceX128(level), levelToPriceX128(level + 1));
    }

    function test_levelToPriceX128_isStrictlyIncreasingWhereItHasPrecision(int24 level) public pure {
        // from 2**-64 up, adjacent levels differ by one basis point
        level = int24(bound(level, -440000, MAX_LEVEL - 1));
        uint256 lower = levelToPriceX128(level);
        uint256 upper = levelToPriceX128(level + 1);
        assertLt(lower, upper);
        // 1.000001^100 = 1.000100004950...
        assertApproxEqRel(FixedPointMathLib.fullMulDiv(upper, 1e18, lower), 1.00010000495e18, 1e8);
    }

    function test_levelToPriceX128_bounds() public pure {
        assertEq(levelToPriceX128(MIN_LEVEL), 1);
        // the highest price is just below 2**128, so it fits the container
        assertGt(levelToPriceX128(MAX_LEVEL), 1 << 255);
    }

    function test_levelToPriceX128_oppositeLevelsAreReciprocal(int24 level) public pure {
        // where both prices have precision their product is 1 to within 1e-15
        level = int24(bound(level, -440000, 440000));
        uint256 product = FixedPointMathLib.fullMulDiv(levelToPriceX128(level), levelToPriceX128(-level), Q128);
        assertApproxEqRel(product, Q128, 1e3);
    }

    /// forge-config: default.allow_internal_expect_revert = true
    function test_levelToPriceX128_revertsOutsideTheRange(int24 level) public {
        vm.assume(level < MIN_LEVEL || level > MAX_LEVEL);
        vm.expectRevert(abi.encodeWithSelector(InvalidTick.selector, int32(level) * LEVEL_TICK_SPACING));
        levelToPriceX128(level);
    }

    function test_mulPriceX128Down(uint128 amount, uint256 priceX128) public pure {
        assertEq(mulPriceX128Down(amount, priceX128), FixedPointMathLib.fullMulDiv(amount, priceX128, Q128));
    }

    function test_mulPriceX128Up(uint128 amount, uint256 priceX128) public pure {
        assertEq(mulPriceX128Up(amount, priceX128), FixedPointMathLib.fullMulDivUp(amount, priceX128, Q128));
    }

    function test_mulPriceX128_extremes() public pure {
        // (2^128 - 1) * (2^256 - 1) / 2^128 = 2^256 - 2^128 - 1 + 2^-128
        assertEq(mulPriceX128Down(type(uint128).max, type(uint256).max), type(uint256).max - Q128);
        assertEq(mulPriceX128Up(type(uint128).max, type(uint256).max), type(uint256).max - Q128 + 1);
        assertEq(mulPriceX128Down(1, 1), 0);
        assertEq(mulPriceX128Up(1, 1), 1);
        assertEq(mulPriceX128Up(0, type(uint256).max), 0);
        assertEq(mulPriceX128Up(5, Q128), 5);
        assertEq(mulPriceX128Down(5, Q128), 5);
    }

    function test_divPriceX128Down(uint128 amount, uint256 priceX128) public pure {
        priceX128 = bound(priceX128, 1, type(uint256).max);
        assertEq(divPriceX128Down(amount, priceX128), FixedPointMathLib.fullMulDiv(amount, Q128, priceX128));
    }

    function test_divPriceX128Down_zeroPrice(uint128 amount) public pure {
        assertEq(divPriceX128Down(amount, 0), 0);
    }

    /// @dev What an exact input buys never costs more than the input: the property a take relies on
    function test_divThenMulNeverExceedsTheInput(uint128 input, int24 level) public pure {
        level = int24(bound(level, MIN_LEVEL, MAX_LEVEL));
        uint256 priceX128 = levelToPriceX128(level);
        uint256 bought = divPriceX128Down(input, priceX128);
        if (bought < Q128) assertLe(mulPriceX128Up(bought, priceX128), input);
    }
}
