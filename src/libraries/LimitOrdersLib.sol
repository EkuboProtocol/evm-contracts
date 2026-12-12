// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {ICore} from "../interfaces/ICore.sol";
import {ILimitOrders} from "../interfaces/ILimitOrders.sol";
import {ExposedStorageLib} from "./ExposedStorageLib.sol";
import {LimitOrdersStorageLayout} from "./LimitOrdersStorageLayout.sol";
import {StorageSlot} from "../types/storageSlot.sol";
import {Bitmap} from "../types/bitmap.sol";
import {PoolBalanceUpdate} from "../types/poolBalanceUpdate.sol";
import {TakeParameters} from "../types/takeParameters.sol";
import {SetParameters} from "../types/setParameters.sol";
import {LevelHead} from "../types/levelHead.sol";
import {LimitOrderState} from "../types/limitOrderState.sol";
import {levelToPriceX128, mulPriceX128Down} from "../math/levels.sol";

/// @title Limit Orders Library
/// @notice Helper methods for acting on and reading the LimitOrders contract
/// @dev The actions must be called from within a lock of the caller, which ends up owing or being owed the
///      returned amounts
library LimitOrdersLib {
    using ExposedStorageLib for *;

    /// @notice Takes from the book of a pair
    /// @param core The core contract to forward through
    /// @param limitOrders The LimitOrders contract
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param params The parameters of the take
    /// @return update The amounts the locker owes (positive) and is owed (negative)
    function take(ICore core, ILimitOrders limitOrders, address token0, address token1, TakeParameters params)
        internal
        returns (PoolBalanceUpdate update)
    {
        assembly ("memory-safe") {
            let o := mload(0x40)
            // cast sig "forward(address)"
            mstore(o, shl(224, 0x101e8952))
            mstore(add(o, 4), shr(96, shl(96, limitOrders)))
            mstore(add(o, 36), shr(96, shl(96, token0)))
            mstore(add(o, 68), shr(96, shl(96, token1)))
            mstore(add(o, 100), params)

            if iszero(call(gas(), core, 0, o, 132, 0, 32)) {
                returndatacopy(o, 0, returndatasize())
                revert(o, returndatasize())
            }

            update := mload(0)
        }
    }

    /// @notice Makes one order of the locker rest the given size at the given level
    /// @param core The core contract to forward through
    /// @param limitOrders The LimitOrders contract
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param salt The salt identifying the order among the locker's orders on that side of the book
    /// @param params The side, level and size to rest
    /// @return update The amounts the locker owes (positive) and is owed (negative)
    function set(
        ICore core,
        ILimitOrders limitOrders,
        address token0,
        address token1,
        bytes32 salt,
        SetParameters params
    ) internal returns (PoolBalanceUpdate update) {
        assembly ("memory-safe") {
            let o := mload(0x40)
            // cast sig "forward(address)"
            mstore(o, shl(224, 0x101e8952))
            mstore(add(o, 4), shr(96, shl(96, limitOrders)))
            mstore(add(o, 36), shr(96, shl(96, token0)))
            mstore(add(o, 68), shr(96, shl(96, token1)))
            mstore(add(o, 100), salt)
            mstore(add(o, 132), params)

            if iszero(call(gas(), core, 0, o, 164, 0, 32)) {
                returndatacopy(o, 0, returndatasize())
                revert(o, returndatasize())
            }

            update := mload(0)
        }
    }

    /// @notice Applies a batch of maker operations to the book of a pair and nets their amounts
    /// @param core The core contract to forward through
    /// @param limitOrders The LimitOrders contract
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param operations The packed operations, 64 bytes each: the salt followed by the SetParameters. See
    ///                   encodeOperation. Must not be empty
    /// @return update The amounts the locker owes (positive) and is owed (negative)
    function setBatch(ICore core, ILimitOrders limitOrders, address token0, address token1, bytes memory operations)
        internal
        returns (PoolBalanceUpdate update)
    {
        // The book tells its payloads apart by length, and 32 bytes of operations have the length of a take. It
        // rejects every other malformed length itself.
        if (operations.length == 0 || operations.length & 63 != 0) revert ILimitOrders.InvalidPayloadLength();

        assembly ("memory-safe") {
            let o := mload(0x40)
            let length := mload(operations)
            // cast sig "forward(address)"
            mstore(o, shl(224, 0x101e8952))
            mstore(add(o, 4), shr(96, shl(96, limitOrders)))
            mstore(add(o, 36), shr(96, shl(96, token0)))
            mstore(add(o, 68), shr(96, shl(96, token1)))
            mcopy(add(o, 100), add(operations, 32), length)

            if iszero(call(gas(), core, 0, o, add(100, length), 0, 32)) {
                returndatacopy(o, 0, returndatasize())
                revert(o, returndatasize())
            }

            update := mload(0)
        }
    }

    /// @notice Encodes one operation of a set batch. Concatenate the results to build a batch
    /// @param salt The salt identifying the order
    /// @param params The side, level and size to rest
    /// @return operation The 64 byte operation
    function encodeOperation(bytes32 salt, SetParameters params) internal pure returns (bytes memory operation) {
        operation = abi.encodePacked(salt, params);
    }

    /// @notice Reads the head of a level and the total of the cohort queued behind it
    /// @param limitOrders The LimitOrders contract
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book, true for bids
    /// @param level The level to read
    /// @return head The state of the head cohort
    /// @return queued The total size of the queued cohort
    function levelState(ILimitOrders limitOrders, address token0, address token1, bool isToken1, int24 level)
        internal
        view
        returns (LevelHead head, uint112 queued)
    {
        StorageSlot slot = LimitOrdersStorageLayout.levelHeadSlot(
            LimitOrdersStorageLayout.bookId(token0, token1), isToken1, level
        );
        (bytes32 headWord, bytes32 queuedWord) = limitOrders.sload(slot, slot.next());
        head = LevelHead.wrap(headWord);
        queued = uint112(uint256(queuedWord));
    }

    /// @notice Reads one word of the bitmap of live levels of one side of a book
    /// @param limitOrders The LimitOrders contract
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book, true for bids
    /// @param word The index of the word, i.e. the level index shifted right by 8
    /// @return bitmap The bitmap, in which bit i is set iff the level with index (word << 8) + i is live
    function levelBitmap(ILimitOrders limitOrders, address token0, address token1, bool isToken1, uint256 word)
        internal
        view
        returns (Bitmap bitmap)
    {
        bitmap = Bitmap.wrap(
            uint256(
                limitOrders.sload(
                    LimitOrdersStorageLayout.bitmapsSlot(LimitOrdersStorageLayout.bookId(token0, token1), isToken1)
                        .add(word)
                )
            )
        );
    }

    /// @notice Reads the stored state of an order
    /// @param limitOrders The LimitOrders contract
    /// @param owner The owner of the order
    /// @param salt The salt of the order
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book, true for bids
    /// @return state The stored state of the order, zero if it does not exist
    function orderState(
        ILimitOrders limitOrders,
        address owner,
        bytes32 salt,
        address token0,
        address token1,
        bool isToken1
    ) internal view returns (LimitOrderState state) {
        state = LimitOrderState.wrap(
            limitOrders.sload(
                LimitOrdersStorageLayout.orderSlot(
                    owner, salt, LimitOrdersStorageLayout.bookId(token0, token1), isToken1
                )
            )
        );
    }

    /// @notice Computes what an order would pay out if it were cancelled now
    /// @param limitOrders The LimitOrders contract
    /// @param owner The owner of the order
    /// @param salt The salt of the order
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book, true for bids
    /// @return level The level the order rests at
    /// @return unfilled The amount of the sell token that would be refunded
    /// @return proceeds The amount of the buy token that would be paid
    function orderInfo(
        ILimitOrders limitOrders,
        address owner,
        bytes32 salt,
        address token0,
        address token1,
        bool isToken1
    ) internal view returns (int24 level, uint112 unfilled, uint256 proceeds) {
        unchecked {
            uint256 orderCohort;
            uint256 size;
            (orderCohort, level, size) = orderState(limitOrders, owner, salt, token0, token1, isToken1).parse();

            if (size != 0) {
                (LevelHead head,) = levelState(limitOrders, token0, token1, isToken1, level);
                (uint256 cohort,, uint256 total, uint256 remaining) = head.parse();

                uint256 filled;
                if (orderCohort > cohort) {
                    unfilled = uint112(size);
                } else if (orderCohort < cohort) {
                    filled = size;
                } else {
                    uint256 product = size * remaining;
                    unfilled = uint112(product / total);
                    filled = size - unfilled - (product % total == 0 ? 0 : 1);
                }

                if (filled != 0) proceeds = mulPriceX128Down(filled, levelToPriceX128(isToken1 ? -level : level));
            }
        }
    }
}
