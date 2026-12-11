// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

/// @notice The parameters of a take from the limit order book, packed into one word
/// @dev Layout, from the most significant bit:
///        amount     (int128, bits 255..128): positive is an exact input, negative is an exact output
///        reserved   (79 bits, bits 127..49): ignored
///        isToken1   (1 bit, bit 48): whether `amount` is denominated in token1
///        startLevel (int24, bits 47..24): the first level visited
///        limitLevel (int24, bits 23..0): the last level visited, i.e. the worst price accepted
///      The amount sign and `isToken1` mean what they mean in SwapParameters: the take consumes asks, visiting
///      levels in increasing order, iff `isExactOut != isToken1`.
type TakeParameters is bytes32;

using {amount, isToken1, startLevel, limitLevel, isExactOut, isPriceIncreasing, parse} for TakeParameters global;

function amount(TakeParameters params) pure returns (int128 a) {
    assembly ("memory-safe") {
        a := sar(128, params)
    }
}

function isToken1(TakeParameters params) pure returns (bool t) {
    assembly ("memory-safe") {
        t := and(shr(48, params), 1)
    }
}

function startLevel(TakeParameters params) pure returns (int24 level) {
    assembly ("memory-safe") {
        level := signextend(2, shr(24, params))
    }
}

function limitLevel(TakeParameters params) pure returns (int24 level) {
    assembly ("memory-safe") {
        level := signextend(2, params)
    }
}

function isExactOut(TakeParameters params) pure returns (bool yes) {
    assembly ("memory-safe") {
        yes := shr(255, params)
    }
}

function isPriceIncreasing(TakeParameters params) pure returns (bool yes) {
    assembly ("memory-safe") {
        yes := xor(shr(255, params), and(shr(48, params), 1))
    }
}

function parse(TakeParameters params) pure returns (int128 a, bool t, int24 start, int24 limit) {
    assembly ("memory-safe") {
        a := sar(128, params)
        t := and(shr(48, params), 1)
        start := signextend(2, shr(24, params))
        limit := signextend(2, params)
    }
}

function createTakeParameters(int128 _amount, bool _isToken1, int24 _startLevel, int24 _limitLevel)
    pure
    returns (TakeParameters p)
{
    assembly ("memory-safe") {
        // p = (amount << 128) | (isToken1 << 48) | (startLevel << 24) | limitLevel
        // the shift drops the dirty upper bits of amount; the other fields are masked
        p := or(
            shl(128, _amount),
            or(shl(48, iszero(iszero(_isToken1))), or(shl(24, and(_startLevel, 0xffffff)), and(_limitLevel, 0xffffff)))
        )
    }
}
