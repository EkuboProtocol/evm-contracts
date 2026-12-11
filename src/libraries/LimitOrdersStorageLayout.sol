// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {StorageSlot} from "../types/storageSlot.sol";

/// @title Limit Orders Storage Layout
/// @notice Library providing functions to compute the storage locations for the LimitOrders contract
/// @dev A book is identified by keccak256(token0, token1). The book id is used as a base slot and the following
///      relative offsets are allocated from it, where `side` is 1 for bids (orders selling token1) and 0 for asks:
///        [BITMAPS_OFFSET + (side << 16), + type(uint16).max]: bitmaps of the levels with a nonzero remaining size
///        [LEVELS_OFFSET + (side << 25), + type(uint25).max]: two words per level, the head followed by the
///          queued total
///      Order states are stored at keccak256(owner, salt, bookId, side) + ORDERS_OFFSET.
///      Slot arithmetic is modulo 2**256. The families cannot overlap unless two keccak256 outputs offset by these
///      constants land within 2**26 of each other.
library LimitOrdersStorageLayout {
    /// @dev Generated using: cast keccak "LimitOrdersStorageLayout#BITMAPS_OFFSET"
    uint256 internal constant BITMAPS_OFFSET = 0xca964d35198c1297d3b6c28fb48ae7530e8d0ae21d0d427a12f83c3d49e4b2df;
    /// @dev Generated using: cast keccak "LimitOrdersStorageLayout#LEVELS_OFFSET"
    uint256 internal constant LEVELS_OFFSET = 0xb82294549807ef52c6f5b5760b8d737ceb017955058f25534976edb072b412ef;
    /// @dev Generated using: cast keccak "LimitOrdersStorageLayout#ORDERS_OFFSET"
    uint256 internal constant ORDERS_OFFSET = 0xfff42b693a32667d9852b795d906b30024174b16ab83549e6a0c6dcd1ab44824;

    /// @dev Added to a level to get its unsigned index. Maps every int24 to [0, 2**24), preserving order.
    uint256 internal constant LEVEL_INDEX_OFFSET = 0x800000;

    /// @notice Computes the id of the book for a pair of tokens
    /// @param token0 The token with the lower address
    /// @param token1 The token with the higher address
    /// @return id The base storage slot of the book
    function bookId(address token0, address token1) internal pure returns (bytes32 id) {
        assembly ("memory-safe") {
            mstore(0, shr(96, shl(96, token0)))
            mstore(32, shr(96, shl(96, token1)))
            id := keccak256(0, 64)
        }
    }

    /// @notice Computes the unsigned index of a level, which orders levels the same way as the level itself
    /// @param level The level
    /// @return index The index of the level, in [0, 2**24)
    function levelIndex(int24 level) internal pure returns (uint256 index) {
        assembly ("memory-safe") {
            index := add(signextend(2, level), LEVEL_INDEX_OFFSET)
        }
    }

    /// @notice Computes the level of an unsigned index, the inverse of levelIndex
    /// @param index The index of the level, in [0, 2**24)
    /// @return level The level
    function indexToLevel(uint256 index) internal pure returns (int24 level) {
        assembly ("memory-safe") {
            level := sub(index, LEVEL_INDEX_OFFSET)
        }
    }

    /// @notice Computes the storage slot of the first bitmap word of one side of a book
    /// @dev The bit for the level with index i is bit (i & 0xff) of the word at offset (i >> 8) from this slot
    /// @param id The id of the book
    /// @param isToken1 The side of the book, true for bids
    /// @return firstSlot The storage slot of the word for level indices 0 through 255
    function bitmapsSlot(bytes32 id, bool isToken1) internal pure returns (StorageSlot firstSlot) {
        assembly ("memory-safe") {
            firstSlot := add(id, add(BITMAPS_OFFSET, shl(16, iszero(iszero(isToken1)))))
        }
    }

    /// @notice Computes the storage slot of the head of the level with index 0 of one side of a book
    /// @dev The head of the level with index i is at offset 2 * i from this slot, followed by its queued total
    /// @param id The id of the book
    /// @param isToken1 The side of the book, true for bids
    /// @return firstSlot The storage slot of the head of the level with index 0
    function levelsSlot(bytes32 id, bool isToken1) internal pure returns (StorageSlot firstSlot) {
        assembly ("memory-safe") {
            firstSlot := add(id, add(LEVELS_OFFSET, shl(25, iszero(iszero(isToken1)))))
        }
    }

    /// @notice Computes the storage slot of the head of a level, which is followed by the level's queued total
    /// @param id The id of the book
    /// @param isToken1 The side of the book, true for bids
    /// @param level The level
    /// @return slot The storage slot of the level head. The next slot holds the queued total
    function levelHeadSlot(bytes32 id, bool isToken1, int24 level) internal pure returns (StorageSlot slot) {
        assembly ("memory-safe") {
            slot := add(
                id,
                add(
                    LEVELS_OFFSET,
                    add(shl(25, iszero(iszero(isToken1))), shl(1, add(signextend(2, level), LEVEL_INDEX_OFFSET)))
                )
            )
        }
    }

    /// @notice Computes the storage slot of the state of an order
    /// @param owner The owner of the order, i.e. the locker that placed it
    /// @param salt The salt the owner chose for the order
    /// @param id The id of the book
    /// @param isToken1 The side of the book, true for bids
    /// @return slot The storage slot of the order state
    function orderSlot(address owner, bytes32 salt, bytes32 id, bool isToken1)
        internal
        pure
        returns (StorageSlot slot)
    {
        assembly ("memory-safe") {
            let free := mload(0x40)
            mstore(free, shr(96, shl(96, owner)))
            mstore(add(free, 0x20), salt)
            mstore(add(free, 0x40), id)
            mstore(add(free, 0x60), iszero(iszero(isToken1)))
            slot := add(keccak256(free, 128), ORDERS_OFFSET)
        }
    }
}
