// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

/// @notice The state of one resting limit order, packed into one word
/// @dev Layout, from the most significant bit:
///        reserved (88 bits, bits 255..168): always zero
///        cohort   (uint32, bits 167..136): the cohort of the level the order belongs to
///        level    (int24, bits 135..112): the level the order rests at
///        size     (uint112, bits 111..0): the order's share of its cohort's total, in the sell token
///      An order with zero size does not exist and is stored as the zero word.
///      The cohort field is one bit wider than a level's 31 bit cohort number. A queued order is numbered one above
///      the head cohort, which the book only allows below the last number, so the top bit is always zero.
type LimitOrderState is bytes32;

using {cohort, level, size, parse} for LimitOrderState global;

function cohort(LimitOrderState state) pure returns (uint32 c) {
    assembly ("memory-safe") {
        c := and(shr(136, state), 0xffffffff)
    }
}

function level(LimitOrderState state) pure returns (int24 l) {
    assembly ("memory-safe") {
        l := signextend(2, shr(112, state))
    }
}

function size(LimitOrderState state) pure returns (uint112 s) {
    assembly ("memory-safe") {
        s := and(state, 0xffffffffffffffffffffffffffff)
    }
}

function parse(LimitOrderState state) pure returns (uint32 c, int24 l, uint112 s) {
    assembly ("memory-safe") {
        c := and(shr(136, state), 0xffffffff)
        l := signextend(2, shr(112, state))
        s := and(state, 0xffffffffffffffffffffffffffff)
    }
}

function createLimitOrderState(uint32 _cohort, int24 _level, uint112 _size) pure returns (LimitOrderState s) {
    assembly ("memory-safe") {
        // s = (cohort << 136) | (level << 112) | size
        s := or(
            shl(136, and(_cohort, 0xffffffff)),
            or(shl(112, and(_level, 0xffffff)), and(_size, 0xffffffffffffffffffffffffffff))
        )
    }
}
