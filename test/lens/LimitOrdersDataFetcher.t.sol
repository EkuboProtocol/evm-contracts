// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {BaseLimitOrdersTest} from "../LimitOrders.t.sol";
import {LimitOrdersDataFetcher, LevelDepth} from "../../src/lens/LimitOrdersDataFetcher.sol";
import {ILimitOrders} from "../../src/interfaces/ILimitOrders.sol";
import {MIN_LEVEL, MAX_LEVEL} from "../../src/math/levels.sol";
import {PoolBalanceUpdate} from "../../src/types/poolBalanceUpdate.sol";
import {createTakeParameters, TakeParameters} from "../../src/types/takeParameters.sol";

contract LimitOrdersDataFetcherTest is BaseLimitOrdersTest {
    LimitOrdersDataFetcher fetcher;

    function setUp() public override {
        BaseLimitOrdersTest.setUp();
        fetcher = new LimitOrdersDataFetcher(core, limitOrders);
    }

    function test_getBestLevels_emptyBook() public view {
        (bool hasAsk, int24 bestAsk, bool hasBid, int24 bestBid) = fetcher.getBestLevels(t0, t1);
        assertFalse(hasAsk);
        assertFalse(hasBid);
        assertEq(bestAsk, 0);
        assertEq(bestBid, 0);
    }

    function test_getBestLevels() public {
        ask(alice, 0, 700, 1e18);
        ask(alice, bytes32(uint256(1)), 12, 1e18);
        ask(alice, bytes32(uint256(2)), 13, 1e18);
        bid(alice, 0, -900, 1e18);
        bid(alice, bytes32(uint256(1)), -3, 1e18);

        (bool hasAsk, int24 bestAsk, bool hasBid, int24 bestBid) = fetcher.getBestLevels(t0, t1);
        assertTrue(hasAsk);
        assertTrue(hasBid);
        assertEq(bestAsk, 12);
        assertEq(bestBid, -3);

        // the best level moves when it is exhausted
        take(-1e18, false, 12, 12);
        (, bestAsk,,) = fetcher.getBestLevels(t0, t1);
        assertEq(bestAsk, 13);
    }

    function test_getBestLevels_atTheEndsOfTheRange() public {
        ask(alice, 0, MAX_LEVEL, 1);
        bid(alice, 0, MIN_LEVEL, 1);
        (bool hasAsk, int24 bestAsk, bool hasBid, int24 bestBid) = fetcher.getBestLevels(t0, t1);
        assertTrue(hasAsk);
        assertTrue(hasBid);
        assertEq(bestAsk, MAX_LEVEL);
        assertEq(bestBid, MIN_LEVEL);

        ask(alice, bytes32(uint256(1)), MIN_LEVEL, 1);
        bid(alice, bytes32(uint256(1)), MAX_LEVEL, 1);
        (, bestAsk,, bestBid) = fetcher.getBestLevels(t0, t1);
        assertEq(bestAsk, MIN_LEVEL);
        assertEq(bestBid, MAX_LEVEL);
    }

    function test_getBestLevels_isAUsableStartHint(int24 askLevel, int24 bidLevel) public {
        askLevel = int24(bound(askLevel, -5000, 5000));
        bidLevel = int24(bound(bidLevel, -5000, 5000));
        ask(alice, 0, askLevel, 3e18);
        bid(alice, 0, bidLevel, 3e18);

        (, int24 bestAsk,, int24 bestBid) = fetcher.getBestLevels(t0, t1);
        assertEq(bestAsk, askLevel);
        assertEq(bestBid, bidLevel);

        // a take that starts at the hint fills it
        assertUpdate(take(-1e18, false, bestAsk, bestAsk), -1e18, int256(costOf(false, askLevel, 1e18)));
        assertUpdate(take(-1e18, true, bestBid, bestBid), int256(costOf(true, bidLevel, 1e18)), -1e18);
    }

    function test_getDepth() public {
        ask(alice, 0, 700, 7e18);
        ask(alice, bytes32(uint256(1)), 12, 3e18);
        ask(bob, 0, 12, 2e18);
        bid(alice, 0, -900, 9e18);
        bid(alice, bytes32(uint256(1)), -3, 4e18);
        bid(alice, bytes32(uint256(2)), -4, 5e18);

        // part of level 12 is filled and carol queues behind it
        take(-1e18, false, 12, 12);
        ask(carol, 0, 12, 6e18);

        (LevelDepth[] memory asks, LevelDepth[] memory bids) = fetcher.getDepth(t0, t1, 10);
        assertEq(asks.length, 2);
        assertEq(asks[0].level, 12);
        assertEq(asks[0].remaining, 4e18);
        assertEq(asks[0].queued, 6e18);
        assertEq(asks[1].level, 700);
        assertEq(asks[1].remaining, 7e18);
        assertEq(asks[1].queued, 0);

        assertEq(bids.length, 3);
        assertEq(bids[0].level, -3);
        assertEq(bids[0].remaining, 4e18);
        assertEq(bids[1].level, -4);
        assertEq(bids[1].remaining, 5e18);
        assertEq(bids[2].level, -900);
        assertEq(bids[2].remaining, 9e18);

        // the cap applies per side
        (asks, bids) = fetcher.getDepth(t0, t1, 1);
        assertEq(asks.length, 1);
        assertEq(asks[0].level, 12);
        assertEq(bids.length, 1);
        assertEq(bids[0].level, -3);

        (asks, bids) = fetcher.getDepth(t0, t1, 0);
        assertEq(asks.length, 0);
        assertEq(bids.length, 0);
    }

    function test_getDepthInRange_windowIsInclusiveAndDirectional() public {
        for (int24 level = -3; level <= 3; level++) {
            ask(alice, bytes32(uint256(int256(level) + 10)), level, 1e18);
            bid(alice, bytes32(uint256(int256(level) + 10)), level, 1e18);
        }

        LevelDepth[] memory levels = fetcher.getDepthInRange(t0, t1, false, -1, 2, 10);
        assertEq(levels.length, 4);
        assertEq(levels[0].level, -1);
        assertEq(levels[3].level, 2);

        levels = fetcher.getDepthInRange(t0, t1, true, 2, -1, 10);
        assertEq(levels.length, 4);
        assertEq(levels[0].level, 2);
        assertEq(levels[3].level, -1);

        // a window whose start is past its limit is empty, as for a take
        assertEq(fetcher.getDepthInRange(t0, t1, false, 2, -1, 10).length, 0);
        assertEq(fetcher.getDepthInRange(t0, t1, true, -1, 2, 10).length, 0);
    }

    function test_getDepthInRange_windowBeyondTheLevelRange() public {
        ask(alice, bytes32(uint256(1)), MIN_LEVEL, 1e18);
        ask(alice, bytes32(uint256(2)), MAX_LEVEL, 1e18);
        bid(alice, bytes32(uint256(1)), MIN_LEVEL, 1e18);
        bid(alice, bytes32(uint256(2)), MAX_LEVEL, 1e18);

        // the part of a window outside the level range holds nothing
        LevelDepth[] memory levels = fetcher.getDepthInRange(t0, t1, false, type(int24).min, type(int24).max, 5);
        assertEq(levels.length, 2);
        assertEq(levels[0].level, MIN_LEVEL);
        assertEq(levels[1].level, MAX_LEVEL);

        levels = fetcher.getDepthInRange(t0, t1, true, type(int24).max, type(int24).min, 5);
        assertEq(levels.length, 2);
        assertEq(levels[0].level, MAX_LEVEL);
        assertEq(levels[1].level, MIN_LEVEL);

        levels = fetcher.getDepthInRange(t0, t1, true, 0, type(int24).min, 5);
        assertEq(levels.length, 1);
        assertEq(levels[0].level, MIN_LEVEL);

        levels = fetcher.getDepthInRange(t0, t1, false, 0, type(int24).max, 5);
        assertEq(levels.length, 1);
        assertEq(levels[0].level, MAX_LEVEL);

        // a window that starts past the range in its direction is empty
        assertEq(fetcher.getDepthInRange(t0, t1, false, MAX_LEVEL + 1, type(int24).max, 5).length, 0);
        assertEq(fetcher.getDepthInRange(t0, t1, true, MIN_LEVEL - 1, type(int24).min, 5).length, 0);
        assertEq(fetcher.getDepthInRange(t0, t1, false, type(int24).min, MIN_LEVEL - 1, 5).length, 0);
        assertEq(fetcher.getDepthInRange(t0, t1, true, type(int24).max, MAX_LEVEL + 1, 5).length, 0);
    }

    function test_getDepthInRange_matchesEveryLiveLevel(uint256 seed) public {
        // random levels across many bitmap words
        int24[] memory placed = new int24[](12);
        for (uint256 i = 0; i < placed.length; i++) {
            seed = uint256(keccak256(abi.encode(seed)));
            placed[i] = int24(int256(seed % 80001)) - 40000;
            ask(alice, bytes32(i), placed[i], uint112(1 + i));
        }

        LevelDepth[] memory levels = fetcher.getDepthInRange(t0, t1, false, MIN_LEVEL, MAX_LEVEL, 100);
        uint256 distinct;
        for (uint256 i = 0; i < placed.length; i++) {
            bool seenBefore;
            for (uint256 j = 0; j < i; j++) {
                if (placed[j] == placed[i]) seenBefore = true;
            }
            if (!seenBefore) distinct++;

            bool found;
            for (uint256 j = 0; j < levels.length; j++) {
                if (levels[j].level == placed[i]) found = true;
            }
            assertTrue(found, "placed level missing");
        }
        assertEq(levels.length, distinct);
        for (uint256 i = 1; i < levels.length; i++) {
            assertLt(levels[i - 1].level, levels[i].level, "not sorted");
        }
    }

    function test_getOrderInfo() public {
        ask(alice, bytes32(uint256(7)), 0, 10e18);
        take(-4e18, false, 0, 0);
        (int24 level, uint112 unfilled, uint256 proceeds) =
            fetcher.getOrderInfo(address(alice), bytes32(uint256(7)), t0, t1, false);
        assertEq(level, 0);
        assertEq(unfilled, 6e18);
        assertEq(proceeds, 4e18);
    }

    function test_quote_matchesTheTakeAndChangesNothing(int128 amount, bool isToken1, bool consumeAll) public {
        vm.assume(amount != 0 && amount != type(int128).min);
        amount = int128(bound(amount, -100e18, 100e18));
        vm.assume(amount != 0);

        ask(alice, 0, 5, 10e18);
        ask(alice, bytes32(uint256(1)), 6, 10e18);
        bid(alice, 0, -5, 10e18);
        bid(alice, bytes32(uint256(1)), -6, 10e18);

        bool increasing = (amount < 0) != isToken1;
        TakeParameters params = createTakeParameters(
            amount, isToken1, increasing ? int24(0) : int24(0), increasing ? int24(10) : int24(-10), consumeAll
        );

        (uint128 saved0Before, uint128 saved1Before) = savedBalances();
        vm.record();
        PoolBalanceUpdate quoted = fetcher.quote(t0, t1, params);
        (, bytes32[] memory writes) = vm.accesses(address(limitOrders));
        (uint128 saved0, uint128 saved1) = savedBalances();
        assertEq(saved0, saved0Before);
        assertEq(saved1, saved1Before);
        assertEq(head(false, 5).remaining(), 10e18);
        assertEq(head(true, -5).remaining(), 10e18);
        // the writes were reverted
        writes;

        PoolBalanceUpdate actual = taker.take(t0, t1, params);
        assertEq(PoolBalanceUpdate.unwrap(quoted), PoolBalanceUpdate.unwrap(actual));
    }

    function test_quote_bubblesTheRevertOfTheTake() public {
        vm.expectRevert(ILimitOrders.TokensNotSorted.selector);
        fetcher.quote(t1, t0, createTakeParameters(1, false, 0, 0, false));
    }
}
