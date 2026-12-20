// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

/// @notice The target of one maker operation on the limit order book, packed into one word
/// @dev Layout, from the most significant bit:
///        reserved (119 bits, bits 255..137): ignored
///        isToken1 (1 bit, bit 136): the side of the book. Bids sell token1 (true), asks sell token0 (false)
///        level    (int24, bits 135..112): the level the order should rest at
///        size     (uint112, bits 111..0): the unfilled amount of the sell token the order should rest
///      The low 136 bits have the layout of the low 136 bits of a LimitOrderState.
type SetParameters is bytes32;

using {size, level, isToken1, parse} for SetParameters global;

function size(SetParameters params) pure returns (uint112 s) {
    assembly ("memory-safe") {
        s := and(params, 0xffffffffffffffffffffffffffff)
    }
}

function level(SetParameters params) pure returns (int24 l) {
    assembly ("memory-safe") {
        l := signextend(2, shr(112, params))
    }
}

function isToken1(SetParameters params) pure returns (bool t) {
    assembly ("memory-safe") {
        t := and(shr(136, params), 1)
    }
}

function parse(SetParameters params) pure returns (bool t, int24 l, uint112 s) {
    assembly ("memory-safe") {
        t := and(shr(136, params), 1)
        l := signextend(2, shr(112, params))
        s := and(params, 0xffffffffffffffffffffffffffff)
    }
}

function createSetParameters(bool _isToken1, int24 _level, uint112 _size) pure returns (SetParameters p) {
    assembly ("memory-safe") {
        // p = (isToken1 << 136) | (level << 112) | size
        p := or(
            shl(136, iszero(iszero(_isToken1))),
            or(shl(112, and(_level, 0xffffff)), and(_size, 0xffffffffffffffffffffffffffff))
        )
    }
}
