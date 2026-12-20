// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {ICore} from "./interfaces/ICore.sol";
import {ILimitOrders} from "./interfaces/ILimitOrders.sol";
import {ExposedStorage} from "./base/ExposedStorage.sol";
import {UsesCore} from "./base/UsesCore.sol";
import {LimitOrdersStorageLayout} from "./libraries/LimitOrdersStorageLayout.sol";
import {Locker} from "./types/locker.sol";
import {StorageSlot} from "./types/storageSlot.sol";
import {Bitmap} from "./types/bitmap.sol";
import {PoolBalanceUpdate, createPoolBalanceUpdate} from "./types/poolBalanceUpdate.sol";
import {TakeParameters} from "./types/takeParameters.sol";
import {SetParameters} from "./types/setParameters.sol";
import {SetResult, createSetResult} from "./types/setResult.sol";
import {LevelHead, createLevelHead, MAX_COHORT} from "./types/levelHead.sol";
import {LimitOrderState, createLimitOrderState} from "./types/limitOrderState.sol";
import {
    requireValidLevel,
    levelToPriceX128,
    mulPriceX128Down,
    mulPriceX128Up,
    divPriceX128Down
} from "./math/levels.sol";

/// @title Ekubo Limit Orders
/// @author Moody Salem <moody@ekubo.org>
/// @notice An onchain limit order book that settles through Core's flash accounting
/// @dev The contract is not a pool extension and uses no Core pool. It never holds tokens: the tokens of every book
///      stay in Core as this contract's saved balances for the pair, and makers and takers settle through the debt
///      of the lock they forward from.
///
///      Each level of each side holds at most two cohorts of makers. Takers fill the head cohort, sharing each fill
///      among its members in proportion to their size. A maker can join the head cohort only while no part of it has
///      been filled; later makers pool in the queued cohort, which becomes the head when the head is exhausted or
///      fully cancelled. A taker therefore writes one word per level however many orders rest there.
///
///      Fills are final. Nothing raises the remaining size of a cohort after a taker lowered it, no action of
///      another account raises the unfilled size of an order or lowers its filled size, and all rounding is against
///      whoever acts: a taker pays rounded up, a maker is refunded and paid rounded down.
///
///      A level has 2**31 - 1 cohort numbers and uses one each time its head cohort is exhausted or emptied. Once
///      they are used up the level takes no more orders. Nothing else about the book changes, and using them up on
///      purpose takes 2**31 operations at that level.
contract LimitOrders is ILimitOrders, ExposedStorage, UsesCore {
    /// @dev The largest size of a cohort, and therefore of an order
    uint256 private constant MAX_SIZE = type(uint112).max;

    constructor(ICore core) UsesCore(core) {}

    /// @notice Executes a take or a batch of maker operations for the locker that forwarded the call
    /// @dev See ILimitOrders for the two payloads. Returns one word, the PoolBalanceUpdate of the locker.
    /// @param original The locker that called Core#forward, which owns the orders of a set batch
    function forwarded_2374103877(Locker original) external onlyCore {
        uint256 token0;
        uint256 token1;
        bytes32 bookId;
        assembly ("memory-safe") {
            token0 := calldataload(36)
            token1 := calldataload(68)
            // equal to LimitOrdersStorageLayout#bookId because the tokens are checked to be clean below
            calldatacopy(0, 36, 64)
            bookId := keccak256(0, 64)
        }

        // token0 < token1 < 2**160 implies that both are clean addresses
        if (token0 >= token1 || token1 >> 160 != 0) revert TokensNotSorted();

        PoolBalanceUpdate update;

        if (msg.data.length == 132) {
            TakeParameters params;
            assembly ("memory-safe") {
                params := calldataload(100)
            }

            update = _take(bookId, params);

            // a take that filled nothing changed nothing
            if (PoolBalanceUpdate.unwrap(update) != bytes32(0)) {
                assembly ("memory-safe") {
                    let o := mload(0x40)
                    mstore(o, shl(96, token0))
                    mstore(add(o, 20), shl(96, token1))
                    // only the defined fields of the parameters are logged
                    mstore(add(o, 40), and(params, 0xffffffffffffffffffffffffffffffff00000000000000000003ffffffffffff))
                    mstore(add(o, 72), update)
                    log0(o, 104)
                }
            }
        } else {
            // 4 byte selector, the original locker, the two tokens, then at least one 64 byte operation
            if (msg.data.length < 164 || (msg.data.length - 100) & 63 != 0) revert InvalidPayloadLength();

            update = _setBatch(original.addr(), bookId);
        }

        // a batch that nets to zero, e.g. moving a quote of the same size, makes no call
        address core = address(CORE);
        assembly ("memory-safe") {
            if update {
                let o := mload(0x40)
                // cast sig "updateSavedBalances(address,address,bytes32,int256,int256)"
                mstore(o, shl(224, 0x187437a1))
                mstore(add(o, 4), token0)
                mstore(add(o, 36), token1)
                mstore(add(o, 68), 0)
                mstore(add(o, 100), sar(128, update))
                mstore(add(o, 132), signextend(15, update))

                if iszero(call(gas(), core, 0, o, 164, 0, 0)) {
                    returndatacopy(o, 0, returndatasize())
                    revert(o, returndatasize())
                }
            }

            mstore(0, update)
            return(0, 32)
        }
    }

    /// @notice Fills the levels of a price window for a taker
    /// @dev Reads no level and no bitmap word outside of [startLevel, limitLevel]
    /// @param bookId The id of the book
    /// @param params The parameters of the take
    /// @return update The amounts the taker owes (positive) and is owed (negative)
    function _take(bytes32 bookId, TakeParameters params) private returns (PoolBalanceUpdate update) {
        unchecked {
            (int128 amount, bool isToken1, int24 startLevel, int24 limitLevel,) = params.parse();

            requireValidLevel(startLevel);
            requireValidLevel(limitLevel);

            bool isExactOut = amount < 0;
            // asks sell token0 and are consumed in increasing order, the direction rule of a Core swap
            bool increasing = isExactOut != isToken1;

            // denominated in the sell token of the makers for an exact output, else in their buy token
            uint256 specified = isExactOut ? uint256(-int256(amount)) : uint256(int256(amount));
            uint256 specifiedRemaining = specified;
            uint256 calculated;

            uint256 index = LimitOrdersStorageLayout.levelIndex(startLevel);
            uint256 limitIndex = LimitOrdersStorageLayout.levelIndex(limitLevel);

            StorageSlot bitmapsSlot = LimitOrdersStorageLayout.bitmapsSlot(bookId, !increasing);
            StorageSlot levelsSlot = LimitOrdersStorageLayout.levelsSlot(bookId, !increasing);

            while (specifiedRemaining != 0 && (increasing ? index <= limitIndex : index >= limitIndex)) {
                StorageSlot wordSlot = bitmapsSlot.add(index >> 8);
                Bitmap bitmap = Bitmap.wrap(uint256(wordSlot.load()));
                Bitmap bitmapBefore = bitmap;

                while (true) {
                    // the next live level in this word at or past the current one, one-based
                    uint256 found = increasing ? bitmap.geSetBit(uint8(index)) : bitmap.leSetBit(uint8(index));
                    if (found == 0) break;

                    index = (index & ~uint256(0xff)) | (found - 1);
                    if (increasing ? index > limitIndex : index < limitIndex) break;

                    int24 level = LimitOrdersStorageLayout.indexToLevel(index);
                    // the price of the makers' sell token in their buy token
                    uint256 priceX128 = levelToPriceX128(increasing ? level : -level);

                    // the most that the taker wants of the sell token at this price
                    uint256 cap = isExactOut ? specifiedRemaining : divPriceX128Down(specifiedRemaining, priceX128);

                    if (cap != 0) {
                        (uint256 filled, bool exhausted) = _fillLevel(levelsSlot.add(index << 1), cap);
                        uint256 cost = mulPriceX128Up(filled, priceX128);

                        if (exhausted) bitmap = bitmap.toggle(uint8(index));

                        if (isExactOut) {
                            specifiedRemaining -= filled;
                            calculated += cost;
                        } else {
                            // filled <= cap implies cost <= specifiedRemaining
                            specifiedRemaining -= cost;
                            calculated += filled;
                        }
                    }

                    // Prices only get worse past this level, so an exact input that cannot pay for one more unit
                    // here ends the take. A fill that leaves the level live always ends this way. What is left of
                    // the input is not spent, unless the taker asked for the whole input to be consumed: then the
                    // book keeps it.
                    if (!isExactOut && specifiedRemaining < (priceX128 >> 128) + (priceX128 << 128 == 0 ? 0 : 1)) {
                        if (!params.consumeAll()) specified -= specifiedRemaining;
                        specifiedRemaining = 0;
                    }

                    if (specifiedRemaining == 0) break;
                }

                if (Bitmap.unwrap(bitmap) != Bitmap.unwrap(bitmapBefore)) {
                    wordSlot.store(bytes32(Bitmap.unwrap(bitmap)));
                }

                // move to the first level of the next word in the direction of the take
                index = increasing ? (index | 0xff) + 1 : (index & ~uint256(0xff)) - 1;
            }

            // The sum cannot have wrapped. For an exact output the fills total at most the specified 2**127 and each
            // costs less than 2**128 times its size, plus 1 per level. For an exact input it is a sum of fills,
            // each below 2**112, over fewer than 2**21 levels. The specified amount is bounded by the int128 it
            // was parsed from.
            if (calculated > uint256(uint128(type(int128).max))) revert AmountOverflow();

            int128 specifiedDelta = int128(int256(specified - specifiedRemaining));
            int128 calculatedDelta = int128(int256(calculated));
            if (isExactOut) {
                specifiedDelta = -specifiedDelta;
            } else {
                calculatedDelta = -calculatedDelta;
            }

            update = isToken1
                ? createPoolBalanceUpdate(calculatedDelta, specifiedDelta)
                : createPoolBalanceUpdate(specifiedDelta, calculatedDelta);
        }
    }

    /// @notice Fills up to `cap` of a live level, promoting the queued cohort if the head is exhausted
    /// @param headSlot The storage slot of the level head
    /// @param cap The most to fill, in the sell token. Must be nonzero
    /// @return filled The amount of the sell token filled
    /// @return exhausted Whether the level has nothing left, in which case its bitmap bit must be cleared
    function _fillLevel(StorageSlot headSlot, uint256 cap) private returns (uint256 filled, bool exhausted) {
        unchecked {
            (uint256 cohort, bool hasQueued, uint256 total, uint256 remaining) = LevelHead.wrap(headSlot.load()).parse();

            filled = remaining < cap ? remaining : cap;
            remaining -= filled;

            if (remaining == 0) {
                // the head cohort is fully filled, which every order in it learns from the cohort number
                cohort++;
                total = 0;

                if (hasQueued) {
                    StorageSlot queuedSlot = headSlot.next();
                    total = uint256(queuedSlot.load());
                    queuedSlot.store(bytes32(0));
                    hasQueued = false;

                    uint256 fromQueued = cap - filled;
                    if (total < fromQueued) fromQueued = total;
                    filled += fromQueued;
                    remaining = total - fromQueued;

                    if (remaining == 0) {
                        cohort++;
                        total = 0;
                    }
                }

                // no cohort has the last number while it has members, so neither increment passed it

                exhausted = remaining == 0;
            }

            headSlot.store(
                LevelHead.unwrap(createLevelHead(uint32(cohort), hasQueued, uint112(total), uint112(remaining)))
            );
        }
    }

    /// @notice Applies the maker operations of a set batch in order, nets their amounts and logs the batch
    /// @param owner The owner of the orders
    /// @param bookId The id of the book
    /// @return update The amounts the owner owes (positive) and is owed (negative)
    function _setBatch(address owner, bytes32 bookId) private returns (PoolBalanceUpdate update) {
        unchecked {
            // each operation changes these by less than 2**241, so no realistic calldata length overflows them
            int256 delta0;
            int256 delta1;

            // The log: the owner and the two tokens, then each operation with what it did, then the update. The
            // memory is reserved because the operations use memory past the free memory pointer as scratch space.
            uint256 logStart;
            uint256 logEnd;
            assembly ("memory-safe") {
                logStart := mload(0x40)
                // 60 bytes, 96 for each 64 byte operation in the calldata, and 32
                mstore(0x40, add(logStart, add(92, mul(96, shr(6, sub(calldatasize(), 100))))))
                mstore(logStart, shl(96, owner))
                calldatacopy(add(logStart, 20), 48, 20)
                calldatacopy(add(logStart, 40), 80, 20)
                logEnd := add(logStart, 60)
            }

            for (uint256 offset = 100; offset < msg.data.length; offset += 64) {
                bytes32 salt;
                SetParameters params;
                assembly ("memory-safe") {
                    salt := calldataload(offset)
                    params := calldataload(add(offset, 32))
                }

                (int256 sellDelta, uint256 proceeds, SetResult result) = _set(owner, salt, bookId, params);

                assembly ("memory-safe") {
                    mstore(logEnd, salt)
                    // only the defined fields of the parameters are logged
                    mstore(add(logEnd, 32), and(params, 0x1ffffffffffffffffffffffffffffffffff))
                    mstore(add(logEnd, 64), result)
                    logEnd := add(logEnd, 96)
                }

                if (params.isToken1()) {
                    delta1 += sellDelta;
                    delta0 -= int256(proceeds);
                } else {
                    delta0 += sellDelta;
                    delta1 -= int256(proceeds);
                }
            }

            if (delta0 != int128(delta0) || delta1 != int128(delta1)) revert AmountOverflow();

            update = createPoolBalanceUpdate(int128(delta0), int128(delta1));

            assembly ("memory-safe") {
                mstore(logEnd, update)
                log0(logStart, sub(add(logEnd, 32), logStart))
            }
        }
    }

    /// @notice Makes one order rest `size` unfilled at `level`
    /// @param owner The owner of the order
    /// @param salt The salt of the order
    /// @param bookId The id of the book
    /// @param params The side, level and size to rest
    /// @return sellDelta The change in the amount of the sell token escrowed for the owner
    /// @return proceeds The amount of the buy token paid to the owner
    /// @return result What the operation did to the book, for the log
    function _set(address owner, bytes32 salt, bytes32 bookId, SetParameters params)
        private
        returns (int256 sellDelta, uint256 proceeds, SetResult result)
    {
        unchecked {
            (bool isToken1, int24 level, uint256 size) = params.parse();

            StorageSlot orderSlot = LimitOrdersStorageLayout.orderSlot(owner, salt, bookId, isToken1);
            (uint256 orderCohort, int24 orderLevel, uint256 orderSize) = LimitOrderState.wrap(orderSlot.load()).parse();

            if (orderSize != 0) {
                StorageSlot headSlot = LimitOrdersStorageLayout.levelHeadSlot(bookId, isToken1, orderLevel);
                (uint256 cohort, bool hasQueued, uint256 total, uint256 remaining) =
                    LevelHead.wrap(headSlot.load()).parse();

                result = createSetResult(false, orderLevel, 0, 0);

                // an order can only be reduced in place, and only at the level it rests at
                bool inPlace = size != 0 && level == orderLevel;
                // how much of the order's size leaves its cohort
                uint256 exiting = orderSize;

                if (orderCohort == cohort) {
                    if (inPlace) {
                        // the smallest size whose unfilled share of the cohort is at least `size`
                        uint256 keep = size;
                        if (remaining != total) {
                            keep = size * total;
                            keep = keep / remaining + (keep % remaining == 0 ? 0 : 1);
                        }
                        if (keep <= orderSize) exiting = orderSize - keep;
                        else inPlace = false;
                    }

                    if (exiting != 0) {
                        // The unfilled share of the slice is refunded rounded down and counted as filled rounded
                        // down too, so a maker cannot cancel in slices to take back what was filled. The cohort
                        // gives up that share rounded up, so the filled size of what stays in it never shrinks and
                        // a cohort that takers touched never looks untouched again.
                        uint256 refund = exiting * remaining;
                        uint256 filled = exiting - refund / total - (refund % total == 0 ? 0 : 1);
                        refund = refund / total;

                        total -= exiting;
                        remaining -= exiting - filled;
                        sellDelta = -int256(refund);

                        if (filled != 0) {
                            proceeds = mulPriceX128Down(filled, levelToPriceX128(isToken1 ? -orderLevel : orderLevel));
                        }
                        result = createSetResult(false, orderLevel, uint112(exiting - filled), uint112(filled));

                        if (remaining == 0) {
                            // Either the cohort is empty, or the unfilled share of every order left in it rounds
                            // down to nothing, which only happens when the whole order was exiting. The cohort is
                            // then fully filled, as if a taker had exhausted it. The next cohort gets a new number,
                            // which also keeps the head word nonzero once a level has been used, so that placing at
                            // it again is not a zero to nonzero write. The increment cannot pass the last number,
                            // which no cohort has while it has members.
                            cohort++;

                            if (hasQueued) {
                                StorageSlot queuedSlot = headSlot.next();
                                total = uint256(queuedSlot.load());
                                remaining = total;
                                queuedSlot.store(bytes32(0));
                                hasQueued = false;
                            } else {
                                total = 0;
                                _flipLevel(bookId, isToken1, orderLevel);
                            }
                        }

                        headSlot.store(
                            LevelHead.unwrap(
                                createLevelHead(uint32(cohort), hasQueued, uint112(total), uint112(remaining))
                            )
                        );
                    }
                } else if (orderCohort < cohort) {
                    // takers exhausted the order's cohort, so it is fully filled
                    inPlace = false;
                    proceeds = mulPriceX128Down(orderSize, levelToPriceX128(isToken1 ? -orderLevel : orderLevel));
                    result = createSetResult(false, orderLevel, 0, uint112(orderSize));
                } else {
                    // the order is queued behind the head cohort and nothing of it is filled
                    if (inPlace && size <= orderSize) exiting = orderSize - size;
                    else inPlace = false;

                    if (exiting != 0) {
                        StorageSlot queuedSlot = headSlot.next();
                        uint256 queued = uint256(queuedSlot.load()) - exiting;
                        queuedSlot.store(bytes32(queued));
                        sellDelta = -int256(exiting);
                        result = createSetResult(false, orderLevel, uint112(exiting), 0);

                        if (queued == 0) {
                            headSlot.store(
                                LevelHead.unwrap(
                                    createLevelHead(uint32(cohort), false, uint112(total), uint112(remaining))
                                )
                            );
                        }
                    }
                }

                if (inPlace) {
                    if (exiting != 0) {
                        orderSlot.store(
                            LimitOrderState.unwrap(
                                createLimitOrderState(uint32(orderCohort), orderLevel, uint112(orderSize - exiting))
                            )
                        );
                    }
                    return (sellDelta, proceeds, result);
                }
            }

            if (size != 0) {
                requireValidLevel(level);

                StorageSlot headSlot = LimitOrdersStorageLayout.levelHeadSlot(bookId, isToken1, level);
                (uint256 cohort, bool hasQueued, uint256 total, uint256 remaining) =
                    LevelHead.wrap(headSlot.load()).parse();

                if (remaining == total) {
                    // Nothing of the head cohort is filled, so the order joins it, unless the level has used up its
                    // cohort numbers. Nobody is queued behind it either: a cohort is only queued behind a head that
                    // takers touched, and such a head never looks untouched again.
                    if (cohort == MAX_COHORT) revert CohortOverflow();
                    if (total == 0) _flipLevel(bookId, isToken1, level);

                    total += size;
                    if (total > MAX_SIZE) revert SizeOverflow();

                    headSlot.store(
                        LevelHead.unwrap(createLevelHead(uint32(cohort), false, uint112(total), uint112(total)))
                    );
                } else {
                    // The queued cohort takes the next number, which must not be the last one: every promotion
                    // relies on a cohort with members having a number after it.
                    if (cohort >= MAX_COHORT - 1) revert CohortOverflow();

                    StorageSlot queuedSlot = headSlot.next();
                    uint256 queued = uint256(queuedSlot.load()) + size;
                    if (queued > MAX_SIZE) revert SizeOverflow();
                    queuedSlot.store(bytes32(queued));

                    if (!hasQueued) {
                        headSlot.store(
                            LevelHead.unwrap(createLevelHead(uint32(cohort), true, uint112(total), uint112(remaining)))
                        );
                    }

                    cohort++;
                }

                sellDelta += int256(size);
                orderSlot.store(LimitOrderState.unwrap(createLimitOrderState(uint32(cohort), level, uint112(size))));
                // bit 248 of a SetResult: the size was placed
                result = SetResult.wrap(SetResult.unwrap(result) | bytes32(uint256(1) << 248));
            } else if (orderSize != 0) {
                orderSlot.store(bytes32(0));
            }
        }
    }

    /// @notice Flips the bit of a level in the bitmap of its side
    /// @dev The bit of a level is set iff the remaining size of its head cohort is nonzero
    function _flipLevel(bytes32 bookId, bool isToken1, int24 level) private {
        unchecked {
            uint256 index = LimitOrdersStorageLayout.levelIndex(level);
            StorageSlot wordSlot = LimitOrdersStorageLayout.bitmapsSlot(bookId, isToken1).add(index >> 8);
            wordSlot.store(wordSlot.load() ^ bytes32(1 << (index & 0xff)));
        }
    }
}
