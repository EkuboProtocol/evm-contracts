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
///      Take, exactly 96 bytes: (token0, token1, TakeParameters). Fills every level from startLevel through
///      limitLevel, in increasing order for asks and decreasing order for bids, until the amount is filled.
///
///      Set batch, 64 + 64 * n bytes for n >= 1: (token0, token1, (salt, SetParameters) * n). After each operation
///      the order of the locker identified by (salt, token0, token1, side) rests `size` unfilled at `level`:
///        - the same level and a size not above the unfilled size: the difference exits and the rest keeps its
///          place. In a partly filled cohort the rest can exceed the requested size by 1 due to rounding
///        - anything else: the order is settled in full and the requested size is placed at the back of the level
///      Refunds, proceeds and deposits of the whole batch are netted.
///
///      Amounts are supported up to type(int128).max per token per call, the range of Core's debt. A take or a set
///      batch whose net amount of either token is larger reverts with AmountOverflow and can be split. The one
///      thing that cannot be split is the payout of a fully filled order, so a maker must not rest a size whose
///      proceeds at the level's price exceed type(int128).max: once filled, such an order could not be settled.
///
///      Reads go through IExposedStorage with LimitOrdersStorageLayout.
///
///      Logs are emitted without topics. A take logs 104 bytes: token0 (20), token1 (20), TakeParameters (32),
///      PoolBalanceUpdate (32). A set batch logs 60 + 64 * n bytes: owner (20), token0 (20), token1 (20), then
///      the n operations as received. Replaying both in order rebuilds every book.
interface ILimitOrders is IForwardee, IExposedStorage {
    /// @notice Thrown when the tokens of the book are not sorted or not clean addresses
    error TokensNotSorted();

    /// @notice Thrown when the forwarded payload is neither a take nor a well-formed set batch
    error InvalidPayloadLength();

    /// @notice Thrown when a size would not fit in 112 bits
    error SizeOverflow();

    /// @notice Thrown when a level's cohort number cannot be increased further
    error CohortOverflow();

    /// @notice Thrown when an amount owed to or by the locker would not fit in a signed 128 bit integer
    error AmountOverflow();
}
