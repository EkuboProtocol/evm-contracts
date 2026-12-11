// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {levelToPriceX128} from "../src/math/levels.sol";

/// @notice A naive reference model of one book of the LimitOrders contract
/// @dev Keeps one record per order and plain, unpacked level records. There is no bitmap: a take walks every level
///      that was ever used. The arithmetic uses Solady's full precision helpers rather than the contract's.
///      This is the Python model of the design spec extended to many levels, two sides, the `set` operation and
///      takes over a window, with the rules the contract adds to it: a maker joins the head cohort only if no
///      cohort is queued, no cohort is queued behind the last cohort number, and a head with the last cohort
///      number keeps it when cancellations empty it.
contract LimitOrdersModel {
    uint256 constant Q128 = 1 << 128;
    uint256 constant MAX_COHORT = 0x7fffffff;

    struct Order {
        uint256 cohort;
        int24 level;
        uint256 size;
    }

    struct Level {
        uint256 cohort;
        uint256 total;
        uint256 remaining;
        uint256 queued;
    }

    struct OrderKey {
        address owner;
        bytes32 salt;
        bool isToken1;
    }

    mapping(bool isToken1 => mapping(int24 level => Level)) public levels;
    mapping(bytes32 key => Order) public orders;

    OrderKey[] public orderKeys;
    mapping(bytes32 key => bool) knownOrder;

    int24[] public knownLevels;
    mapping(int24 level => bool) knownLevel;

    /// @dev What the book holds of each token: escrowed sell token plus proceeds not yet paid out
    uint256 public balance0;
    uint256 public balance1;

    /// @dev Set when an amount would not fit where the contract and Core store it, in which case they revert
    bool public overflowed;

    function orderKeyCount() external view returns (uint256) {
        return orderKeys.length;
    }

    function knownLevelCount() external view returns (uint256) {
        return knownLevels.length;
    }

    function toKey(address owner, bytes32 salt, bool isToken1) public pure returns (bytes32) {
        return keccak256(abi.encode(owner, salt, isToken1));
    }

    /// @dev The price of the sell token of a side in its buy token
    function sidePriceX128(bool isToken1, int24 level) public pure returns (uint256) {
        return levelToPriceX128(isToken1 ? -level : level);
    }

    /// @notice What the order would be refunded and paid if it were cancelled now
    function orderInfo(address owner, bytes32 salt, bool isToken1)
        public
        view
        returns (int24 level, uint256 unfilled, uint256 proceeds)
    {
        Order memory o = orders[toKey(owner, salt, isToken1)];
        level = o.level;
        if (o.size != 0) {
            Level memory l = levels[isToken1][o.level];
            uint256 filled;
            (unfilled, filled) = _split(o, l, o.size);
            proceeds = FixedPointMathLib.fullMulDiv(filled, sidePriceX128(isToken1, o.level), Q128);
        }
    }

    /// @dev How much of a slice of an order is unfilled and how much is filled, both rounded down
    function _split(Order memory o, Level memory l, uint256 slice)
        private
        pure
        returns (uint256 unfilled, uint256 filled)
    {
        if (o.cohort < l.cohort) {
            filled = slice;
        } else if (o.cohort == l.cohort) {
            unfilled = slice * l.remaining / l.total;
            filled = slice - FixedPointMathLib.divUp(slice * l.remaining, l.total);
        } else {
            unfilled = slice;
        }
    }

    function _trackOrder(address owner, bytes32 salt, bool isToken1) private returns (bytes32 key) {
        key = toKey(owner, salt, isToken1);
        if (!knownOrder[key]) {
            knownOrder[key] = true;
            orderKeys.push(OrderKey(owner, salt, isToken1));
        }
    }

    function _trackLevel(int24 level) private {
        if (!knownLevel[level]) {
            knownLevel[level] = true;
            knownLevels.push(level);
            // keep the list sorted in increasing order
            for (uint256 i = knownLevels.length - 1; i > 0 && knownLevels[i - 1] > knownLevels[i]; i--) {
                (knownLevels[i - 1], knownLevels[i]) = (knownLevels[i], knownLevels[i - 1]);
            }
        }
    }

    /// @dev Removes a slice of an order from its cohort
    function _exit(Order storage o, Level storage l, uint256 slice) private returns (uint256 refund, uint256 filled) {
        (refund, filled) = _split(o, l, slice);

        if (o.cohort == l.cohort) {
            l.total -= slice;
            l.remaining -= refund;
            if (l.total == 0) {
                // whatever dust remained has no owner
                l.remaining = 0;
                if (l.queued != 0 || l.cohort != MAX_COHORT) l.cohort += 1;
                l.total = l.queued;
                l.remaining = l.queued;
                l.queued = 0;
            }
        } else if (o.cohort > l.cohort) {
            l.queued -= slice;
        }

        o.size -= slice;
        if (o.size == 0) delete o.cohort;
    }

    /// @notice Applies one maker operation
    /// @return sellDelta The change in the escrowed sell token
    /// @return proceeds The buy token paid to the owner
    function set(address owner, bytes32 salt, bool isToken1, int24 level, uint256 size)
        public
        returns (int256 sellDelta, uint256 proceeds)
    {
        Order storage o = orders[_trackOrder(owner, salt, isToken1)];

        bool done;
        if (o.size != 0) {
            Level storage l = levels[isToken1][o.level];
            (uint256 unfilled,) = _split(o, l, o.size);
            uint256 slice = o.size;

            if (size != 0 && level == o.level && size <= unfilled) {
                // reduce in place: keep the smallest size whose unfilled share is at least the requested size
                uint256 keep = size;
                if (o.cohort == l.cohort && l.remaining != l.total) {
                    keep = FixedPointMathLib.divUp(size * l.total, l.remaining);
                }
                slice = o.size - keep;
                done = true;
            }

            if (slice != 0) {
                (uint256 refund, uint256 filled) = _exit(o, l, slice);
                sellDelta = -int256(refund);
                proceeds = FixedPointMathLib.fullMulDiv(filled, sidePriceX128(isToken1, o.level), Q128);
            }
        }

        if (!done && size != 0) {
            _trackLevel(level);
            Level storage l = levels[isToken1][level];
            if (l.remaining == l.total && l.queued == 0) {
                l.total += size;
                l.remaining += size;
                o.cohort = l.cohort;
                if (l.total > type(uint112).max) overflowed = true;
            } else {
                l.queued += size;
                o.cohort = l.cohort + 1;
                if (l.queued > type(uint112).max || l.cohort == MAX_COHORT) overflowed = true;
            }
            o.level = level;
            o.size = size;
            sellDelta += int256(size);
        }

        if (o.size == 0) delete o.level;
    }

    /// @notice Applies a signed change to the book's balances, as Core applies it to the saved balances
    function settle(int256 delta0, int256 delta1) public {
        if (delta0 != int128(delta0) || delta1 != int128(delta1)) overflowed = true;

        int256 next0 = int256(balance0) + delta0;
        int256 next1 = int256(balance1) + delta1;
        // the model must never pay out more than the book holds
        require(next0 >= 0 && next1 >= 0, "model insolvent");
        balance0 = uint256(next0);
        balance1 = uint256(next1);
        if (balance0 > type(uint128).max || balance1 > type(uint128).max) overflowed = true;
    }

    /// @notice Applies a take over the window and returns the taker's balance update
    function take(int128 amount, bool isToken1, int24 startLevel, int24 limitLevel)
        public
        returns (int256 delta0, int256 delta1)
    {
        bool isExactOut = amount < 0;
        bool increasing = isExactOut != isToken1;
        // asks sell token0
        bool side = !increasing;

        uint256 specified = isExactOut ? uint256(-int256(amount)) : uint256(int256(amount));
        uint256 specifiedRemaining = specified;
        uint256 calculated;

        uint256 n = knownLevels.length;
        for (uint256 i = 0; i < n && specifiedRemaining != 0; i++) {
            int24 level = knownLevels[increasing ? i : n - 1 - i];
            if (increasing ? (level < startLevel || level > limitLevel) : (level > startLevel || level < limitLevel)) {
                continue;
            }

            Level storage l = levels[side][level];
            if (l.remaining == 0) continue;

            uint256 priceX128 = sidePriceX128(side, level);
            uint256 cap =
                isExactOut ? specifiedRemaining : FixedPointMathLib.fullMulDiv(specifiedRemaining, Q128, priceX128);

            uint256 filled;
            while (filled < cap && l.remaining != 0) {
                uint256 x = FixedPointMathLib.min(cap - filled, l.remaining);
                l.remaining -= x;
                filled += x;
                if (l.remaining == 0) {
                    l.cohort += 1;
                    l.total = l.queued;
                    l.remaining = l.queued;
                    l.queued = 0;
                }
            }
            if (l.cohort > MAX_COHORT) overflowed = true;

            uint256 cost = FixedPointMathLib.fullMulDivUp(filled, priceX128, Q128);

            if (isExactOut) {
                specifiedRemaining -= filled;
                calculated += cost;
            } else {
                specifiedRemaining -= cost;
                calculated += filled;
                // an exact input that cannot pay for one more unit at this price is consumed in full
                if (FixedPointMathLib.fullMulDiv(specifiedRemaining, Q128, priceX128) == 0) specifiedRemaining = 0;
            }
        }

        if (calculated > uint256(uint128(type(int128).max))) overflowed = true;

        int256 specifiedDelta = int256(specified - specifiedRemaining);
        int256 calculatedDelta = int256(calculated);
        if (isExactOut) specifiedDelta = -specifiedDelta;
        else calculatedDelta = -calculatedDelta;

        (delta0, delta1) = isToken1 ? (calculatedDelta, specifiedDelta) : (specifiedDelta, calculatedDelta);
    }

    /// @notice Checks the model's own invariants: totals match the orders and everything owed is covered
    function check() external view {
        uint256 owed0;
        uint256 owed1;

        for (uint256 i = 0; i < orderKeys.length; i++) {
            OrderKey memory k = orderKeys[i];
            (, uint256 unfilled, uint256 proceeds) = orderInfo(k.owner, k.salt, k.isToken1);
            if (k.isToken1) {
                owed1 += unfilled;
                owed0 += proceeds;
            } else {
                owed0 += unfilled;
                owed1 += proceeds;
            }
        }

        require(balance0 >= owed0, "model: token0 owed exceeds balance");
        require(balance1 >= owed1, "model: token1 owed exceeds balance");

        for (uint256 s = 0; s < 2; s++) {
            bool isToken1 = s == 1;
            for (uint256 i = 0; i < knownLevels.length; i++) {
                Level memory l = levels[isToken1][knownLevels[i]];
                uint256 headSum;
                uint256 queuedSum;
                for (uint256 j = 0; j < orderKeys.length; j++) {
                    OrderKey memory k = orderKeys[j];
                    if (k.isToken1 != isToken1) continue;
                    Order memory o = orders[toKey(k.owner, k.salt, k.isToken1)];
                    if (o.size == 0 || o.level != knownLevels[i]) continue;
                    if (o.cohort == l.cohort) headSum += o.size;
                    else if (o.cohort > l.cohort) queuedSum += o.size;
                }
                require(headSum == l.total, "model: head total");
                require(queuedSum == l.queued, "model: queued total");
                require(l.remaining <= l.total, "model: remaining above total");
                require(l.total == 0 || l.remaining != 0, "model: exhausted head not promoted");
            }
        }
    }
}
