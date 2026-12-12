// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

/// @notice The state of the cohort being filled at one level of one side of a book, packed into one word
/// @dev Layout, from the most significant bit:
///        cohort    (uint31, bits 255..225): the number of the head cohort. Only ever increases
///        hasQueued (1 bit, bit 224): whether the queued cohort, numbered cohort + 1, has any size
///        total     (uint112, bits 223..112): the sum of the sizes of the orders in the head cohort
///        remaining (uint112, bits 111..0): how much of `total` takers have not consumed yet
///      All sizes are in the sell token of the side. `remaining <= total` always.
type LevelHead is bytes32;

using {cohort, hasQueued, total, remaining, parse} for LevelHead global;

/// @dev The largest cohort number a level can reach. A transition that would exceed it reverts.
uint256 constant MAX_COHORT = 0x7fffffff;

function cohort(LevelHead head) pure returns (uint32 c) {
    assembly ("memory-safe") {
        c := shr(225, head)
    }
}

function hasQueued(LevelHead head) pure returns (bool q) {
    assembly ("memory-safe") {
        q := and(shr(224, head), 1)
    }
}

function total(LevelHead head) pure returns (uint112 t) {
    assembly ("memory-safe") {
        t := and(shr(112, head), 0xffffffffffffffffffffffffffff)
    }
}

function remaining(LevelHead head) pure returns (uint112 r) {
    assembly ("memory-safe") {
        r := and(head, 0xffffffffffffffffffffffffffff)
    }
}

function parse(LevelHead head) pure returns (uint32 c, bool q, uint112 t, uint112 r) {
    assembly ("memory-safe") {
        c := shr(225, head)
        q := and(shr(224, head), 1)
        t := and(shr(112, head), 0xffffffffffffffffffffffffffff)
        r := and(head, 0xffffffffffffffffffffffffffff)
    }
}

/// @dev `_cohort` must not exceed MAX_COHORT: the shift drops any higher bits
function createLevelHead(uint32 _cohort, bool _hasQueued, uint112 _total, uint112 _remaining)
    pure
    returns (LevelHead h)
{
    assembly ("memory-safe") {
        // h = (cohort << 225) | (hasQueued << 224) | (total << 112) | remaining
        h := or(
            or(shl(225, _cohort), shl(224, iszero(iszero(_hasQueued)))),
            or(shl(112, and(_total, 0xffffffffffffffffffffffffffff)), and(_remaining, 0xffffffffffffffffffffffffffff))
        )
    }
}
