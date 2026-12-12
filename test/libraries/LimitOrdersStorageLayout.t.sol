// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Test} from "forge-std/Test.sol";
import {LimitOrdersStorageLayout} from "../../src/libraries/LimitOrdersStorageLayout.sol";
import {StorageSlot} from "../../src/types/storageSlot.sol";
import {MIN_LEVEL, MAX_LEVEL} from "../../src/math/levels.sol";

contract LimitOrdersStorageLayoutTest is Test {
    function test_offsets() public pure {
        assertEq(LimitOrdersStorageLayout.BITMAPS_OFFSET, uint256(keccak256("LimitOrdersStorageLayout#BITMAPS_OFFSET")));
        assertEq(LimitOrdersStorageLayout.LEVELS_OFFSET, uint256(keccak256("LimitOrdersStorageLayout#LEVELS_OFFSET")));
        assertEq(LimitOrdersStorageLayout.ORDERS_OFFSET, uint256(keccak256("LimitOrdersStorageLayout#ORDERS_OFFSET")));
    }

    function test_bookId(address token0, address token1) public pure {
        assertEq(LimitOrdersStorageLayout.bookId(token0, token1), keccak256(abi.encode(token0, token1)));
    }

    function test_bookId_ignoresDirtyUpperBits(address token0, address token1, uint96 dirt0, uint96 dirt1) public pure {
        address dirty0;
        address dirty1;
        assembly ("memory-safe") {
            dirty0 := or(token0, shl(160, dirt0))
            dirty1 := or(token1, shl(160, dirt1))
        }
        assertEq(LimitOrdersStorageLayout.bookId(dirty0, dirty1), LimitOrdersStorageLayout.bookId(token0, token1));
    }

    function test_levelIndex_roundTripsAndPreservesOrder(int24 a, int24 b) public pure {
        uint256 indexA = LimitOrdersStorageLayout.levelIndex(a);
        uint256 indexB = LimitOrdersStorageLayout.levelIndex(b);
        assertLt(indexA, 1 << 24);
        assertEq(LimitOrdersStorageLayout.indexToLevel(indexA), a);
        assertEq(a < b, indexA < indexB);
    }

    function test_levelIndex_levelZeroStartsABitmapWord() public pure {
        assertEq(LimitOrdersStorageLayout.levelIndex(0), 0x800000);
        assertEq(LimitOrdersStorageLayout.levelIndex(0) & 0xff, 0);
        assertEq(LimitOrdersStorageLayout.levelIndex(-1) & 0xff, 0xff);
    }

    function test_levelHeadSlot_isTwoWordsPerLevelFromTheLevelsSlot(bytes32 id, bool isToken1, int24 level)
        public
        pure
    {
        assertEq(
            StorageSlot.unwrap(LimitOrdersStorageLayout.levelHeadSlot(id, isToken1, level)),
            StorageSlot.unwrap(
                LimitOrdersStorageLayout.levelsSlot(id, isToken1).add(LimitOrdersStorageLayout.levelIndex(level) << 1)
            )
        );
    }

    function test_levelHeadSlot_ignoresDirtyUpperBits(bytes32 id, bool isToken1, int24 level, uint256 dirt)
        public
        pure
    {
        int24 dirty;
        assembly ("memory-safe") {
            dirty := or(and(level, 0xffffff), shl(24, dirt))
        }
        assertEq(
            StorageSlot.unwrap(LimitOrdersStorageLayout.levelHeadSlot(id, isToken1, dirty)),
            StorageSlot.unwrap(LimitOrdersStorageLayout.levelHeadSlot(id, isToken1, level))
        );
    }

    /// @dev Within one book, the head and queued slots of all levels of both sides are distinct
    function test_noCollisions_levelSlots(
        bytes32 id,
        bool sideA,
        int24 levelA,
        bool queuedA,
        bool sideB,
        int24 levelB,
        bool queuedB
    ) public pure {
        vm.assume(sideA != sideB || levelA != levelB || queuedA != queuedB);
        StorageSlot a = LimitOrdersStorageLayout.levelHeadSlot(id, sideA, levelA);
        StorageSlot b = LimitOrdersStorageLayout.levelHeadSlot(id, sideB, levelB);
        if (queuedA) a = a.next();
        if (queuedB) b = b.next();
        assertNotEq(StorageSlot.unwrap(a), StorageSlot.unwrap(b));
    }

    /// @dev Within one book, the bitmap words of both sides are distinct
    function test_noCollisions_bitmapSlots(bytes32 id, bool sideA, uint16 wordA, bool sideB, uint16 wordB) public pure {
        vm.assume(sideA != sideB || wordA != wordB);
        assertNotEq(
            StorageSlot.unwrap(LimitOrdersStorageLayout.bitmapsSlot(id, sideA).add(wordA)),
            StorageSlot.unwrap(LimitOrdersStorageLayout.bitmapsSlot(id, sideB).add(wordB))
        );
    }

    /// @dev Within one book, no bitmap word is a level slot
    function test_noCollisions_bitmapSlots_levelSlots(
        bytes32 id,
        bool sideA,
        uint16 word,
        bool sideB,
        int24 level,
        bool isQueued
    ) public pure {
        StorageSlot a = LimitOrdersStorageLayout.bitmapsSlot(id, sideA).add(word);
        StorageSlot b = LimitOrdersStorageLayout.levelHeadSlot(id, sideB, level);
        if (isQueued) b = b.next();
        assertNotEq(StorageSlot.unwrap(a), StorageSlot.unwrap(b));
    }

    function test_bitmapWordsOfValidLevelsFitTheSideRange() public pure {
        assertLt(LimitOrdersStorageLayout.levelIndex(MAX_LEVEL) >> 8, 1 << 16);
        // the valid levels span 6,932 words
        assertEq(
            (LimitOrdersStorageLayout.levelIndex(MAX_LEVEL) >> 8)
                - (LimitOrdersStorageLayout.levelIndex(MIN_LEVEL) >> 8) + 1,
            6932
        );
    }

    function test_orderSlot(address owner, bytes32 salt, bytes32 id, bool isToken1) public pure {
        unchecked {
            assertEq(
                uint256(StorageSlot.unwrap(LimitOrdersStorageLayout.orderSlot(owner, salt, id, isToken1))),
                uint256(keccak256(abi.encode(owner, salt, id, isToken1))) + LimitOrdersStorageLayout.ORDERS_OFFSET
            );
        }
    }

    function test_orderSlot_ignoresDirtyUpperBits(
        address owner,
        bytes32 salt,
        bytes32 id,
        uint96 dirt,
        uint256 dirtyBool
    ) public pure {
        vm.assume(dirtyBool != 0);
        address dirtyOwner;
        bool dirtyIsToken1;
        assembly ("memory-safe") {
            dirtyOwner := or(owner, shl(160, dirt))
            dirtyIsToken1 := dirtyBool
        }
        assertEq(
            StorageSlot.unwrap(LimitOrdersStorageLayout.orderSlot(dirtyOwner, salt, id, dirtyIsToken1)),
            StorageSlot.unwrap(LimitOrdersStorageLayout.orderSlot(owner, salt, id, true))
        );
    }

    function test_noCollisions_orderSlots(
        address ownerA,
        bytes32 saltA,
        bytes32 idA,
        bool sideA,
        address ownerB,
        bytes32 saltB,
        bytes32 idB,
        bool sideB
    ) public pure {
        vm.assume(ownerA != ownerB || saltA != saltB || idA != idB || sideA != sideB);
        assertNotEq(
            StorageSlot.unwrap(LimitOrdersStorageLayout.orderSlot(ownerA, saltA, idA, sideA)),
            StorageSlot.unwrap(LimitOrdersStorageLayout.orderSlot(ownerB, saltB, idB, sideB))
        );
    }
}
