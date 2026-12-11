// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {tickToSqrtRatio} from "./ticks.sol";

// Level Math Library
// The limit order book rests orders on a fixed grid of price levels, one every LEVEL_TICK_SPACING ticks.
// The price of a level is 1.000001^(LEVEL_TICK_SPACING * level), in units of token1 per token0.

/// @dev The number of ticks between two adjacent levels. Adjacent levels are 1.00005 basis points apart.
int32 constant LEVEL_TICK_SPACING = 100;

/// @dev The largest valid level, floor(MAX_TICK / LEVEL_TICK_SPACING)
int24 constant MAX_LEVEL = 887228;

/// @dev The smallest valid level, ceil(MIN_TICK / LEVEL_TICK_SPACING)
int24 constant MIN_LEVEL = -887228;

/// @notice Thrown when a level is outside [MIN_LEVEL, MAX_LEVEL]
/// @param level The invalid level
error InvalidLevel(int24 level);

/// @notice Reverts unless the level is within [MIN_LEVEL, MAX_LEVEL]
/// @param level The level to validate
function requireValidLevel(int24 level) pure {
    assembly ("memory-safe") {
        // a level below MIN_LEVEL wraps the sum to a huge unsigned value
        if gt(add(signextend(2, level), MAX_LEVEL), 1774456) {
            // cast sig "InvalidLevel(int24)"
            mstore(0, 0x6b85666b)
            mstore(32, signextend(2, level))
            revert(28, 36)
        }
    }
}

/// @notice Computes the price 1.000001^(LEVEL_TICK_SPACING * level) as a Q128.128 number, rounded down
/// @dev Reverts with InvalidTick if the level is outside [MIN_LEVEL, MAX_LEVEL].
///      The result is at least 1 and non-decreasing in the level. Its relative error is bounded by the precision of
///      the 96 bit sqrt ratio and by the Q128.128 container, which holds only log2(price) + 128 significant bits.
///      The book is solvent for any fixed price, so the precision only determines how close the price of a level
///      is to the ideal one.
/// @param level The level to compute the price of
/// @return priceX128 The price of the level as a Q128.128 number
function levelToPriceX128(int24 level) pure returns (uint256 priceX128) {
    unchecked {
        // an int24 times 100 always fits in an int32
        uint256 sqrtRatio = tickToSqrtRatio(int32(level) * LEVEL_TICK_SPACING).toFixed();

        assembly ("memory-safe") {
            // sqrtRatio is a 64.128 number below 2**192, so its square is below 2**384
            // and the quotient by 2**128 fits in 256 bits
            let lo := mul(sqrtRatio, sqrtRatio)
            let mm := mulmod(sqrtRatio, sqrtRatio, not(0))
            let hi := sub(sub(mm, lo), lt(mm, lo))
            priceX128 := or(shl(128, hi), shr(128, lo))
        }
    }
}

/// @notice Computes floor(amount * priceX128 / 2**128)
/// @dev Only safe if amount is below 2**128, in which case the result always fits in 256 bits
function mulPriceX128Down(uint256 amount, uint256 priceX128) pure returns (uint256 result) {
    assembly ("memory-safe") {
        let lo := mul(amount, priceX128)
        let mm := mulmod(amount, priceX128, not(0))
        // the high word of the 512 bit product is below 2**128 because amount is
        result := or(shl(128, sub(sub(mm, lo), lt(mm, lo))), shr(128, lo))
    }
}

/// @notice Computes ceil(amount * priceX128 / 2**128)
/// @dev Only safe if amount is below 2**128, in which case the result always fits in 256 bits
function mulPriceX128Up(uint256 amount, uint256 priceX128) pure returns (uint256 result) {
    assembly ("memory-safe") {
        let lo := mul(amount, priceX128)
        let mm := mulmod(amount, priceX128, not(0))
        result := add(or(shl(128, sub(sub(mm, lo), lt(mm, lo))), shr(128, lo)), iszero(iszero(shl(128, lo))))
    }
}

/// @notice Computes floor(amount * 2**128 / priceX128)
/// @dev Only safe if amount is below 2**128. Returns 0 if priceX128 is zero, which no valid level produces
function divPriceX128Down(uint256 amount, uint256 priceX128) pure returns (uint256 result) {
    assembly ("memory-safe") {
        result := div(shl(128, amount), priceX128)
    }
}
