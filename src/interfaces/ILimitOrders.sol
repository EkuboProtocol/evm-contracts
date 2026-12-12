// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity >=0.8.30;

import {IExposedStorage} from "./IExposedStorage.sol";
import {IForwardee} from "./IFlashAccountant.sol";

/// @title Limit Orders Interface
/// @notice An onchain limit order book whose tokens stay in Core as saved balances
/// @dev The book is acted on only through Core#forward, with one of two payloads following the forwardee address.
///      Both return a PoolBalanceUpdate as the only return word: the change in the locker's debt for each token,
///      positive where the locker owes Core and negative where Core owes the locker.
///
///      Take, exactly 96 bytes: (token0, token1, TakeParameters). Fills every live level from startLevel through
///      limitLevel, in increasing order for asks and decreasing order for bids, until the amount is filled, and
///      returns what was consumed. A level is one pooled size: a take cannot choose orders within it, and it fills
///      each level completely before the next. Starting past a live level skips it, which only costs the taker.
///
///      An exact input ends once what is left of it cannot pay for one more unit at the level it just filled or at
///      the next live level, and that remainder is not spent. With `consumeAll` set the book keeps the remainder
///      instead, so that the take consumes exactly its input unless the window runs out of levels, which a route
///      that feeds one hop into the next needs. The remainder is worth less than one unit of the output at the
///      price of a level inside the window, which is only small if the limit level is close: use `consumeAll`
///      with a limit level you accept and a minimum output.
///
///      Set batch, 64 + 64 * n bytes for n >= 1: (token0, token1, (salt, SetParameters) * n). After each operation
///      the order of the locker identified by (salt, token0, token1, side) rests `size` unfilled at `level`:
///        - the same level and a size not above the unfilled size: the difference exits and the rest keeps its
///          place. In a partly filled cohort the rest can fall short of the requested size by 1 due to rounding
///        - anything else: the order is settled in full and the requested size is placed at the back of the level
///      Refunds, proceeds and deposits of the whole batch are netted.
///
///      A partly filled cohort is shared in proportion to size, and each share is rounded down. An order that
///      leaves at once therefore gets back, as refund plus filled size, at least its size minus 1, whatever other
///      makers did before. Each slice an order leaves in can lose 1 more.
///
///      Amounts are supported up to type(int128).max per token per call, the range of Core's debt. A take or a set
///      batch whose net amount of either token is larger reverts with AmountOverflow and can be split. The one
///      thing that cannot be split is the payout of a fully filled order, so a maker must not rest a size whose
///      proceeds at the level's price exceed type(int128).max: once filled, such an order could not be settled.
///
///      Reads go through IExposedStorage with LimitOrdersStorageLayout.
///
///      Logs are emitted without topics and told apart by length. Their parameter words carry only the defined
///      fields, whatever the reserved bits of the calldata were.
///        - A take logs 104 bytes: token0 (20), token1 (20), TakeParameters (32), PoolBalanceUpdate (32). A take
///          that fills nothing logs nothing.
///        - A set batch logs 92 + 96 * n bytes: owner (20), token0 (20), token1 (20), then for each operation its
///          salt (32), SetParameters (32) and SetResult (32), then the PoolBalanceUpdate of the batch (32).
///      The size takers can fill at each level follows from the logs by addition: an operation takes the `removed`
///      of its SetResult from the order's previous level and, if `placed`, adds its size at its level; a take
///      uses up what the taker received over the levels of its window that hold size, in price order. The sum of
///      the logged updates is what the book holds of each token.
interface ILimitOrders is IForwardee, IExposedStorage {
    /// @notice Thrown when the tokens of the book are not sorted or not clean addresses
    error TokensNotSorted();

    /// @notice Thrown when the forwarded payload is neither a take nor a well-formed set batch
    error InvalidPayloadLength();

    /// @notice Thrown when a size would not fit in 112 bits
    error SizeOverflow();

    /// @notice Thrown when placing an order at a level that has used up its cohort numbers
    error CohortOverflow();

    /// @notice Thrown when an amount owed to or by the locker would not fit in a signed 128 bit integer
    error AmountOverflow();
}
