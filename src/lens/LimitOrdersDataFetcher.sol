// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {BaseLocker} from "../base/BaseLocker.sol";
import {UsesCore} from "../base/UsesCore.sol";
import {ICore} from "../interfaces/ICore.sol";
import {ILimitOrders} from "../interfaces/ILimitOrders.sol";
import {LimitOrdersLib} from "../libraries/LimitOrdersLib.sol";
import {LimitOrdersStorageLayout} from "../libraries/LimitOrdersStorageLayout.sol";
import {StorageSlot} from "../types/storageSlot.sol";
import {Bitmap} from "../types/bitmap.sol";
import {LevelHead} from "../types/levelHead.sol";
import {PoolBalanceUpdate} from "../types/poolBalanceUpdate.sol";
import {TakeParameters} from "../types/takeParameters.sol";
import {MIN_LEVEL, MAX_LEVEL} from "../math/levels.sol";

/// @notice The resting size of one live level
struct LevelDepth {
    /// @dev The level, whose price is 1.000001^(100 * level) token1 per token0
    int24 level;
    /// @dev The size of the cohort being filled that takers have not consumed, in the sell token of the side
    uint112 remaining;
    /// @dev The size of the cohort queued behind it, in the sell token of the side
    uint112 queued;
}

/// @title Limit Orders Data Fetcher
/// @notice Returns the depth, the best live levels and take quotes for the books of the LimitOrders contract
/// @dev The book keeps no cached best level, so the best level of a side is found by scanning its bitmap, one
///      storage word per 256 levels at about 2,700 gas each: up to 6,934 words and about 18.6 million gas for
///      the whole level range of one side. This is meant for eth_call only. getBestLevels and getDepth scan the
///      asks up from the lowest level and the bids down from the highest, which adds up to at least the whole
///      range once for any book: more than the 2^24 gas limit of a transaction, which some RPC endpoints apply
///      to calls as well. A caller that cannot rely on a higher limit should read the range in windows with
///      getDepthInRange.
contract LimitOrdersDataFetcher is UsesCore, BaseLocker {
    using LimitOrdersLib for *;

    /// @dev The number of bitmap words read per call to the LimitOrders contract
    uint256 private constant WORDS_PER_CALL = 128;

    /// @notice The LimitOrders contract this lens reads
    ILimitOrders public immutable LIMIT_ORDERS;

    constructor(ICore core, ILimitOrders _limitOrders) UsesCore(core) BaseLocker(core) {
        LIMIT_ORDERS = _limitOrders;
    }

    /// @notice Returns the best live level of each side of a book
    /// @dev Takers pass these as the start level of a take. Scans the asks up from the lowest level and the bids
    ///      down from the highest: see the contract notes on gas
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @return hasAsk Whether any ask is live
    /// @return bestAsk The lowest live ask level
    /// @return hasBid Whether any bid is live
    /// @return bestBid The highest live bid level
    function getBestLevels(address token0, address token1)
        external
        view
        returns (bool hasAsk, int24 bestAsk, bool hasBid, int24 bestBid)
    {
        int24[] memory asks = _findLiveLevels(token0, token1, false, MIN_LEVEL, MAX_LEVEL, 1);
        if (asks.length != 0) (hasAsk, bestAsk) = (true, asks[0]);

        int24[] memory bids = _findLiveLevels(token0, token1, true, MAX_LEVEL, MIN_LEVEL, 1);
        if (bids.length != 0) (hasBid, bestBid) = (true, bids[0]);
    }

    /// @notice Returns the live levels of both sides of a book, best first
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param maxLevels The most levels to return per side
    /// @return asks The live ask levels, in increasing level order. Sizes are in token0
    /// @return bids The live bid levels, in decreasing level order. Sizes are in token1
    function getDepth(address token0, address token1, uint256 maxLevels)
        external
        view
        returns (LevelDepth[] memory asks, LevelDepth[] memory bids)
    {
        asks = getDepthInRange(token0, token1, false, MIN_LEVEL, MAX_LEVEL, maxLevels);
        bids = getDepthInRange(token0, token1, true, MAX_LEVEL, MIN_LEVEL, maxLevels);
    }

    /// @notice Returns the live levels of one side of a book within a window, in the order a take visits them
    /// @dev Reads only the bitmap words of the window, as a take does
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book: false for asks, visited in increasing order, true for bids
    /// @param startLevel The first level of the window
    /// @param limitLevel The last level of the window. A window whose start is past its limit is empty
    /// @param maxLevels The most levels to return
    /// @return levels The live levels of the window, best first
    function getDepthInRange(
        address token0,
        address token1,
        bool isToken1,
        int24 startLevel,
        int24 limitLevel,
        uint256 maxLevels
    ) public view returns (LevelDepth[] memory levels) {
        int24[] memory live = _findLiveLevels(token0, token1, isToken1, startLevel, limitLevel, maxLevels);

        levels = new LevelDepth[](live.length);
        for (uint256 i = 0; i < live.length; i++) {
            (LevelHead head, uint112 queued) = LIMIT_ORDERS.levelState(token0, token1, isToken1, live[i]);
            levels[i] = LevelDepth({level: live[i], remaining: head.remaining(), queued: queued});
        }
    }

    /// @notice Returns what the order would pay out if it were cancelled now
    /// @param owner The owner of the order
    /// @param salt The salt of the order
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book, true for bids
    /// @return level The level the order rests at
    /// @return unfilled The amount of the sell token that would be refunded
    /// @return proceeds The amount of the buy token that would be paid
    function getOrderInfo(address owner, bytes32 salt, address token0, address token1, bool isToken1)
        external
        view
        returns (int24 level, uint112 unfilled, uint256 proceeds)
    {
        (level, unfilled, proceeds) = LIMIT_ORDERS.orderInfo(owner, salt, token0, token1, isToken1);
    }

    /// @notice Quotes a take against the current book by executing it and reverting
    /// @dev Not a view function because it takes a lock, but it never changes state. Call it with eth_call
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param params The parameters of the take
    /// @return update The amounts the taker would owe (positive) and be owed (negative)
    function quote(address token0, address token1, TakeParameters params) external returns (PoolBalanceUpdate update) {
        bytes memory result = lockAndExpectRevert(abi.encode(token0, token1, params));

        // a take that reverts on its own is bubbled up, with a marker this lens does not produce
        if (result.length != 64 || bytes32(result) != QUOTE_MARKER) {
            assembly ("memory-safe") {
                revert(add(result, 32), mload(result))
            }
        }

        assembly ("memory-safe") {
            update := mload(add(result, 64))
        }
    }

    /// @dev Prefixes the revert data of a successful quote. Generated using: cast keccak "LimitOrdersDataFetcher#QUOTE"
    bytes32 private constant QUOTE_MARKER = 0x1730b1078f13fb227e1f821bdee1adfb75158f4e080937952a15eda9296a4dd4;

    function handleLockData(uint256, bytes memory data) internal override returns (bytes memory) {
        (address token0, address token1, TakeParameters params) = abi.decode(data, (address, address, TakeParameters));

        PoolBalanceUpdate update = CORE.take(LIMIT_ORDERS, token0, token1, params);

        bytes32 marker = QUOTE_MARKER;
        assembly ("memory-safe") {
            mstore(0, marker)
            mstore(32, update)
            revert(0, 64)
        }
    }

    /// @notice Finds the live levels of one side within a window, in the order a take visits them
    function _findLiveLevels(
        address token0,
        address token1,
        bool isToken1,
        int24 startLevel,
        int24 limitLevel,
        uint256 maxLevels
    ) private view returns (int24[] memory live) {
        unchecked {
            live = new int24[](maxLevels);
            uint256 count;

            // asks are visited in increasing order
            bool increasing = !isToken1;

            // Only the part of the window within the level range can hold orders. A window that starts past its
            // limit is empty: the indices below are ordered as the levels are, so the loop does not run.
            if (increasing) {
                if (startLevel < MIN_LEVEL) startLevel = MIN_LEVEL;
                if (limitLevel > MAX_LEVEL) limitLevel = MAX_LEVEL;
            } else {
                if (startLevel > MAX_LEVEL) startLevel = MAX_LEVEL;
                if (limitLevel < MIN_LEVEL) limitLevel = MIN_LEVEL;
            }

            uint256 index = LimitOrdersStorageLayout.levelIndex(startLevel);
            uint256 limitIndex = LimitOrdersStorageLayout.levelIndex(limitLevel);
            StorageSlot bitmapsSlot =
                LimitOrdersStorageLayout.bitmapsSlot(LimitOrdersStorageLayout.bookId(token0, token1), isToken1);

            while (count < maxLevels && (increasing ? index <= limitIndex : index >= limitIndex)) {
                // the words from the current one through the limit, at most WORDS_PER_CALL of them
                uint256 word = index >> 8;
                uint256 wordCount = increasing ? (limitIndex >> 8) - word + 1 : word - (limitIndex >> 8) + 1;
                if (wordCount > WORDS_PER_CALL) wordCount = WORDS_PER_CALL;

                uint256[] memory words = _loadBitmaps(bitmapsSlot, word, wordCount, increasing);

                for (uint256 i = 0; i < wordCount && count < maxLevels; i++) {
                    Bitmap bitmap = Bitmap.wrap(words[i]);

                    while (count < maxLevels) {
                        uint256 found = increasing ? bitmap.geSetBit(uint8(index)) : bitmap.leSetBit(uint8(index));
                        if (found == 0) break;

                        index = (index & ~uint256(0xff)) | (found - 1);
                        if (increasing ? index > limitIndex : index < limitIndex) break;

                        live[count++] = LimitOrdersStorageLayout.indexToLevel(index);
                        bitmap = bitmap.toggle(uint8(index));
                    }

                    index = increasing ? (index | 0xff) + 1 : (index & ~uint256(0xff)) - 1;
                }
            }

            assembly ("memory-safe") {
                mstore(live, count)
            }
        }
    }

    /// @notice Reads consecutive bitmap words in one call, in the direction of the scan
    function _loadBitmaps(StorageSlot bitmapsSlot, uint256 word, uint256 wordCount, bool increasing)
        private
        view
        returns (uint256[] memory words)
    {
        address target = address(LIMIT_ORDERS);
        words = new uint256[](wordCount);

        assembly ("memory-safe") {
            let o := mload(0x40)
            // cast sig "sload()"
            mstore(o, shl(224, 0x380eb4e0))
            for { let i := 0 } lt(i, wordCount) { i := add(i, 1) } {
                let w := sub(word, i)
                if increasing { w := add(word, i) }
                mstore(add(add(o, 4), shl(5, i)), add(bitmapsSlot, w))
            }

            if iszero(staticcall(gas(), target, o, add(4, shl(5, wordCount)), add(words, 32), shl(5, wordCount))) {
                revert(0, 0)
            }
        }
    }
}
