// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

/// @notice What one maker operation did to the book, packed into one word and logged after the operation
/// @dev With it the size resting at every level follows from the logs by addition alone: an operation takes
///      `removed` from the previous level of the order's side and, if `placed`, adds the size it asked for at the
///      level it asked for.
///
///      Layout, from the most significant bit:
///        reserved      (7 bits, bits 255..249): zero
///        placed        (1 bit, bit 248): whether the requested size was placed at the requested level. False for a
///                      reduction in place, a cancellation and an operation on a missing order with size zero
///        previousLevel (int24, bits 247..224): the level the order rested at before, zero if it did not exist
///        removed       (uint112, bits 223..112): by how much the operation lowered the size takers can fill at the
///                      previous level, i.e. the remaining size of its head cohort or the size queued behind it
///        filled        (uint112, bits 111..0): how much of the order's size was settled as filled. The owner was
///                      paid this size times the price of the previous level, rounded down
type SetResult is bytes32;

using {placed, previousLevel, removed, filled, parse} for SetResult global;

function placed(SetResult result) pure returns (bool p) {
    assembly ("memory-safe") {
        p := and(shr(248, result), 1)
    }
}

function previousLevel(SetResult result) pure returns (int24 l) {
    assembly ("memory-safe") {
        l := signextend(2, shr(224, result))
    }
}

function removed(SetResult result) pure returns (uint112 r) {
    assembly ("memory-safe") {
        r := and(shr(112, result), 0xffffffffffffffffffffffffffff)
    }
}

function filled(SetResult result) pure returns (uint112 f) {
    assembly ("memory-safe") {
        f := and(result, 0xffffffffffffffffffffffffffff)
    }
}

function parse(SetResult result) pure returns (bool p, int24 l, uint112 r, uint112 f) {
    assembly ("memory-safe") {
        p := and(shr(248, result), 1)
        l := signextend(2, shr(224, result))
        r := and(shr(112, result), 0xffffffffffffffffffffffffffff)
        f := and(result, 0xffffffffffffffffffffffffffff)
    }
}

function createSetResult(bool _placed, int24 _previousLevel, uint112 _removed, uint112 _filled)
    pure
    returns (SetResult result)
{
    assembly ("memory-safe") {
        // result = (placed << 248) | (previousLevel << 224) | (removed << 112) | filled
        result := or(
            or(shl(248, iszero(iszero(_placed))), shl(224, and(_previousLevel, 0xffffff))),
            or(shl(112, and(_removed, 0xffffffffffffffffffffffffffff)), and(_filled, 0xffffffffffffffffffffffffffff))
        )
    }
}
