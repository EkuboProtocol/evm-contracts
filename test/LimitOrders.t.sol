// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Vm} from "forge-std/Test.sol";
import {FullTest} from "./FullTest.sol";
import {TestToken} from "./TestToken.sol";
import {LimitOrdersActor} from "./LimitOrdersHandler.sol";
import {LimitOrders} from "../src/LimitOrders.sol";
import {ICore} from "../src/interfaces/ICore.sol";
import {ILimitOrders} from "../src/interfaces/ILimitOrders.sol";
import {UsesCore} from "../src/base/UsesCore.sol";
import {CoreLib} from "../src/libraries/CoreLib.sol";
import {LimitOrdersLib} from "../src/libraries/LimitOrdersLib.sol";
import {LimitOrdersStorageLayout} from "../src/libraries/LimitOrdersStorageLayout.sol";
import {NATIVE_TOKEN_ADDRESS} from "../src/math/constants.sol";
import {MIN_LEVEL, MAX_LEVEL, InvalidLevel, levelToPriceX128} from "../src/math/levels.sol";
import {PoolBalanceUpdate, createPoolBalanceUpdate} from "../src/types/poolBalanceUpdate.sol";
import {TakeParameters, createTakeParameters} from "../src/types/takeParameters.sol";
import {SetParameters, createSetParameters} from "../src/types/setParameters.sol";
import {createSetResult} from "../src/types/setResult.sol";
import {LevelHead, createLevelHead, MAX_COHORT} from "../src/types/levelHead.sol";
import {LimitOrderState} from "../src/types/limitOrderState.sol";
import {Locker} from "../src/types/locker.sol";
import {StorageSlot} from "../src/types/storageSlot.sol";
import {Bitmap} from "../src/types/bitmap.sol";
import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";

abstract contract BaseLimitOrdersTest is FullTest {
    using CoreLib for *;
    using LimitOrdersLib for *;

    uint256 constant Q128 = 1 << 128;

    LimitOrders limitOrders;
    LimitOrdersActor alice;
    LimitOrdersActor bob;
    LimitOrdersActor carol;
    LimitOrdersActor taker;

    address t0;
    address t1;

    function setUp() public virtual override {
        FullTest.setUp();
        limitOrders = new LimitOrders(core);
        t0 = address(token0);
        t1 = address(token1);
        alice = _actor();
        bob = _actor();
        carol = _actor();
        taker = _actor();
    }

    function _actor() internal returns (LimitOrdersActor actor) {
        actor = new LimitOrdersActor(core, limitOrders);
        token0.transfer(address(actor), 1 << 200);
        token1.transfer(address(actor), 1 << 200);
        vm.deal(address(actor), 1 << 100);
    }

    function coolAllContracts() internal virtual override {
        FullTest.coolAllContracts();
        vm.cool(address(limitOrders));
        vm.cool(address(alice));
        vm.cool(address(bob));
        vm.cool(address(carol));
        vm.cool(address(taker));
    }

    /// @dev The price of the sell token of a side in its buy token
    function price(bool isToken1, int24 level) internal pure returns (uint256) {
        return levelToPriceX128(isToken1 ? -level : level);
    }

    function costOf(bool isToken1, int24 level, uint256 amount) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDivUp(amount, price(isToken1, level), Q128);
    }

    function proceedsOf(bool isToken1, int24 level, uint256 amount) internal pure returns (uint256) {
        return FixedPointMathLib.fullMulDiv(amount, price(isToken1, level), Q128);
    }

    function ask(LimitOrdersActor maker, bytes32 salt, int24 level, uint112 size)
        internal
        returns (PoolBalanceUpdate update)
    {
        update = maker.set(t0, t1, salt, createSetParameters(false, level, size));
    }

    function bid(LimitOrdersActor maker, bytes32 salt, int24 level, uint112 size)
        internal
        returns (PoolBalanceUpdate update)
    {
        update = maker.set(t0, t1, salt, createSetParameters(true, level, size));
    }

    function take(int128 amount, bool isToken1, int24 startLevel, int24 limitLevel)
        internal
        returns (PoolBalanceUpdate update)
    {
        update = taker.take(t0, t1, createTakeParameters(amount, isToken1, startLevel, limitLevel, false));
    }

    /// @dev An exact input take that consumes its whole input
    function takeAll(int128 amount, bool isToken1, int24 startLevel, int24 limitLevel)
        internal
        returns (PoolBalanceUpdate update)
    {
        update = taker.take(t0, t1, createTakeParameters(amount, isToken1, startLevel, limitLevel, true));
    }

    function head(bool isToken1, int24 level) internal view returns (LevelHead h) {
        (h,) = limitOrders.levelState(t0, t1, isToken1, level);
    }

    function queued(bool isToken1, int24 level) internal view returns (uint112 q) {
        (, q) = limitOrders.levelState(t0, t1, isToken1, level);
    }

    function unfilled(LimitOrdersActor maker, bytes32 salt, bool isToken1) internal view returns (uint112 u) {
        (, u,) = limitOrders.orderInfo(address(maker), salt, t0, t1, isToken1);
    }

    function proceeds(LimitOrdersActor maker, bytes32 salt, bool isToken1) internal view returns (uint256 p) {
        (,, p) = limitOrders.orderInfo(address(maker), salt, t0, t1, isToken1);
    }

    function isLive(bool isToken1, int24 level) internal view returns (bool) {
        uint256 index = LimitOrdersStorageLayout.levelIndex(level);
        return limitOrders.levelBitmap(t0, t1, isToken1, index >> 8).isSet(uint8(index));
    }

    function savedBalances() internal view returns (uint128 saved0, uint128 saved1) {
        (saved0, saved1) = core.savedBalances(address(limitOrders), t0, t1, bytes32(0));
    }

    function assertUpdate(PoolBalanceUpdate update, int256 delta0, int256 delta1) internal pure {
        assertEq(update.delta0(), delta0, "delta0");
        assertEq(update.delta1(), delta1, "delta1");
    }
}

contract LimitOrdersTest is BaseLimitOrdersTest {
    using CoreLib for *;
    using LimitOrdersLib for *;

    // ---------------------------------------------------------------- making and taking

    function test_ask_place_take_cancel() public {
        int24 level = 250;
        assertUpdate(ask(alice, 0, level, 100e18), 100e18, 0);

        assertEq(head(false, level).total(), 100e18);
        assertEq(head(false, level).remaining(), 100e18);
        assertTrue(isLive(false, level));
        (uint128 saved0, uint128 saved1) = savedBalances();
        assertEq(saved0, 100e18);
        assertEq(saved1, 0);

        // exact output of 40 token0
        uint256 cost = costOf(false, level, 40e18);
        assertUpdate(take(-40e18, false, level, level), -40e18, int256(cost));
        // the level trades at 1.000001^(100 * 250), about 2.5% above 1
        assertApproxEqRel(cost, 41.0126e18, 1e14);

        assertEq(head(false, level).remaining(), 60e18);
        assertEq(unfilled(alice, 0, false), 60e18);
        assertEq(proceeds(alice, 0, false), proceedsOf(false, level, 40e18));

        assertUpdate(ask(alice, 0, level, 0), -60e18, -int256(proceedsOf(false, level, 40e18)));
        assertFalse(isLive(false, level));
        assertEq(LimitOrderState.unwrap(limitOrders.orderState(address(alice), 0, t0, t1, false)), bytes32(0));

        // only rounding dust is left behind
        (saved0, saved1) = savedBalances();
        assertEq(saved0, 0);
        assertEq(saved1, cost - proceedsOf(false, level, 40e18));
        assertLe(saved1, 1);
    }

    function test_bid_place_take_cancel() public {
        int24 level = -250;
        assertUpdate(bid(alice, 0, level, 100e18), 0, 100e18);
        assertTrue(isLive(true, level));
        assertFalse(isLive(false, level));

        // exact output of 40 token1: the taker sells token0 into the bid
        uint256 cost = costOf(true, level, 40e18);
        assertUpdate(take(-40e18, true, level, level), int256(cost), -40e18);
        // a bid at level -250 buys token0 at about 0.9753 token1, so 40 token1 cost about 41.01 token0
        assertApproxEqRel(cost, 41.0126e18, 1e14);

        assertUpdate(bid(alice, 0, level, 0), -int256(proceedsOf(true, level, 40e18)), -60e18);
        assertFalse(isLive(true, level));
    }

    function test_exactInput_paysOnlyForWhatItFills() public {
        // one unit of token0 costs just over 3 token1 at level 11000
        ask(alice, 0, 11000, 100);
        assertEq(costOf(false, 11000, 3), 10);

        // 11 token1 buy 3 token0 for 10, and the 1 that cannot buy another unit is not spent
        assertUpdate(take(11, true, 11000, 11000), -3, 10);
        (, uint128 saved1) = savedBalances();
        assertEq(saved1, 10);
    }

    function test_exactInput_consumeAll_consumesWholeInput() public {
        ask(alice, 0, 11000, 100);

        // with consumeAll the book keeps what cannot buy one more unit, so the whole input is consumed
        assertUpdate(takeAll(11, true, 11000, 11000), -3, 11);
        (, uint128 saved1) = savedBalances();
        assertEq(saved1, 11);

        // also when the fill exhausts the last level of the window: the 97 left cost 292
        ask(bob, 0, 11001, 3);
        assertEq(costOf(false, 11000, 97), 292);
        assertUpdate(takeAll(294, true, 11000, 11000), -97, 294);
        assertFalse(isLive(false, 11000));
    }

    function test_exactInput_consumeAll_isPartialOnlyWhenTheWindowRunsOut() public {
        ask(alice, 0, 250, 10e18);
        ask(bob, 0, 260, 10e18);

        // the window ends with enough left to buy more: only the fill is paid for
        uint256 cost = costOf(false, 250, 10e18);
        assertUpdate(takeAll(41e18, true, 250, 259), -10e18, int256(cost));
    }

    function test_exactInput_thatCannotPayForOneUnitSpendsNothing() public {
        // at level 880000 one unit of token0 costs about 1.6e38 token1
        ask(alice, 0, 880000, 10);
        uint256 unit = costOf(false, 880000, 1);

        // an input below the price of one unit buys nothing and is not spent
        assertUpdate(take(int128(int256(unit - 1)), true, 880000, 880000), 0, 0);
        assertEq(head(false, 880000).remaining(), 10);
        (uint128 saved0, uint128 saved1) = savedBalances();
        assertEq(saved0, 10);
        assertEq(saved1, 0);

        // an input just above it buys one unit and pays exactly its price
        uint256 snapshot = vm.snapshotState();
        assertUpdate(take(int128(int256(unit + 5)), true, 880000, 880000), -1, int256(unit));
        assertEq(head(false, 880000).remaining(), 9);
        vm.revertToState(snapshot);

        // with consumeAll the book keeps the rest in both cases
        assertUpdate(takeAll(int128(int256(unit + 5)), true, 880000, 880000), -1, int256(unit + 5));
        vm.revertToState(snapshot);
        assertUpdate(takeAll(int128(int256(unit - 1)), true, 880000, 880000), 0, int256(unit - 1));
        assertEq(head(false, 880000).remaining(), 10);
    }

    function test_exactInput_isNotSpentOnAFarLevelItCannotAfford() public {
        // one wei rests far above the market, where a unit of token0 costs about 1e26 token1
        ask(alice, 0, 0, 500e18);
        ask(carol, 0, 600000, 1);
        assertGt(costOf(false, 600000, 1), 500e18);

        // a wide window fills the level it can afford and keeps the rest of the input
        assertUpdate(take(1000e18, true, 0, MAX_LEVEL), -500e18, 500e18);
        assertEq(head(false, 600000).remaining(), 1);

        // and with nothing affordable in the window it spends nothing, in either direction of the scan
        assertUpdate(take(1000e18, true, MIN_LEVEL, MAX_LEVEL), 0, 0);
        bid(carol, 0, -600000, 1);
        assertUpdate(take(1000e18, false, MAX_LEVEL, MIN_LEVEL), 0, 0);

        // the makers are owed everything the book holds
        (uint128 saved0, uint128 saved1) = savedBalances();
        assertEq(saved0, 1);
        assertEq(saved1, 500e18 + 1);

        // consumeAll gives the rest of the input to the book at a level inside the window, however far: it is
        // for takers that bound the window and check their output
        assertUpdate(takeAll(1000e18, true, 0, 5), 0, 0);
        ask(alice, 0, 0, 500e18);
        uint256 snapshot = vm.snapshotState();
        assertUpdate(takeAll(1000e18, true, 0, 5), -500e18, 500e18);
        vm.revertToState(snapshot);
        assertUpdate(takeAll(1000e18, true, 0, MAX_LEVEL), -500e18, 1000e18);
    }

    function test_exactInput_endsAtTheFirstLevelItCannotAfford() public {
        // one unit of token0 costs up to 4 token1 at level 11000 and up to 5 at level 13900
        ask(alice, 0, 11000, 2);
        ask(bob, 0, 13900, 5);
        assertEq(costOf(false, 11000, 1), 4);
        assertEq(costOf(false, 13900, 1), 5);
        assertEq(costOf(false, 11000, 2), 7);

        uint256 snapshot = vm.snapshotState();

        // 2 units cost 7 and the 3 left cannot pay for a unit at the level just filled
        assertUpdate(take(10, true, 11000, 13900), -2, 7);
        vm.revertToState(snapshot);
        assertUpdate(takeAll(10, true, 11000, 13900), -2, 10);
        vm.revertToState(snapshot);

        // 4 left can pay for one there but not at the next live level
        assertUpdate(take(11, true, 11000, 13900), -2, 7);
        vm.revertToState(snapshot);
        assertUpdate(takeAll(11, true, 11000, 13900), -2, 11);
        vm.revertToState(snapshot);

        // 5 left buy one unit at the next live level, in either mode
        assertUpdate(take(12, true, 11000, 13900), -3, 12);
        vm.revertToState(snapshot);
        assertUpdate(takeAll(12, true, 11000, 13900), -3, 12);
        assertEq(head(false, 13900).remaining(), 4);
    }

    function test_exactInput_partialWhenWindowExhausted() public {
        ask(alice, 0, 0, 10e18);
        // level 0 trades at exactly 1
        assertUpdate(take(25e18, true, 0, 5), -10e18, 10e18);
        assertFalse(isLive(false, 0));
    }

    function test_exactOutput_partialWhenWindowExhausted() public {
        bid(alice, 0, 0, 10e18);
        assertUpdate(take(-25e18, true, 0, -5), 10e18, -10e18);
        assertFalse(isLive(true, 0));
    }

    function test_take_sweepsLevelsInPriceOrder() public {
        ask(alice, 0, 3, 10e18);
        ask(alice, bytes32(uint256(1)), 1, 10e18);
        ask(bob, 0, 2, 10e18);

        // 25 token0 come from levels 1, 2 and then half of 3
        uint256 cost = costOf(false, 1, 10e18) + costOf(false, 2, 10e18) + costOf(false, 3, 5e18);
        assertUpdate(take(-25e18, false, -10, 10), -25e18, int256(cost));

        assertFalse(isLive(false, 1));
        assertFalse(isLive(false, 2));
        assertTrue(isLive(false, 3));
        assertEq(head(false, 3).remaining(), 5e18);
    }

    function test_take_bidsSweepDownwards() public {
        bid(alice, 0, -3, 10e18);
        bid(alice, bytes32(uint256(1)), -1, 10e18);
        bid(bob, 0, -2, 10e18);

        uint256 cost = costOf(true, -1, 10e18) + costOf(true, -2, 10e18) + costOf(true, -3, 5e18);
        assertUpdate(take(-25e18, true, 10, -10), int256(cost), -25e18);

        assertFalse(isLive(true, -1));
        assertFalse(isLive(true, -2));
        assertEq(head(true, -3).remaining(), 5e18);
    }

    function test_take_crossesBitmapWords() public {
        // levels -1 and 0 are in different bitmap words, as are 255 and 256
        ask(alice, 0, -1, 1e18);
        ask(alice, bytes32(uint256(1)), 0, 1e18);
        ask(alice, bytes32(uint256(2)), 255, 1e18);
        ask(alice, bytes32(uint256(3)), 256, 1e18);
        ask(alice, bytes32(uint256(4)), 1000, 1e18);

        uint256 cost = costOf(false, -1, 1e18) + costOf(false, 0, 1e18) + costOf(false, 255, 1e18)
            + costOf(false, 256, 1e18) + costOf(false, 1000, 1e18);
        assertUpdate(take(-10e18, false, -1, 1000), -5e18, int256(cost));
    }

    function test_take_windowBoundsAreInclusive() public {
        ask(alice, 0, 1, 1e18);
        ask(alice, bytes32(uint256(1)), 2, 1e18);
        ask(alice, bytes32(uint256(2)), 3, 1e18);

        // only level 2 is inside the window
        assertUpdate(take(-10e18, false, 2, 2), -1e18, int256(costOf(false, 2, 1e18)));
        assertTrue(isLive(false, 1));
        assertFalse(isLive(false, 2));
        assertTrue(isLive(false, 3));
    }

    function test_take_startPastLimitFillsNothing() public {
        ask(alice, 0, 1, 1e18);
        bid(alice, 0, -1, 1e18);

        vm.expectCall(address(core), abi.encodeWithSelector(ICore.updateSavedBalances.selector), 0);
        vm.recordLogs();
        assertUpdate(take(-1e18, false, 2, 0), 0, 0);
        assertUpdate(take(-1e18, true, -2, 0), 0, 0);
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_take_zeroAmountFillsNothing() public {
        ask(alice, 0, 1, 1e18);
        assertUpdate(take(0, false, 0, 5), 0, 0);
        assertUpdate(take(0, true, 0, 5), 0, 0);
        assertEq(head(false, 1).remaining(), 1e18);
    }

    function test_take_emptyBook() public {
        assertUpdate(take(-1e18, false, MIN_LEVEL, MAX_LEVEL), 0, 0);
        assertUpdate(take(1e18, false, MAX_LEVEL, MIN_LEVEL), 0, 0);
    }

    function test_crossedBookIsAllowed() public {
        // a bid above an ask: nobody is forced to take the better price first
        ask(alice, 0, -5, 1e18);
        bid(bob, 0, 5, 1e18);
        assertTrue(isLive(false, -5));
        assertTrue(isLive(true, 5));

        assertUpdate(take(-1e18, false, -5, -5), -1e18, int256(costOf(false, -5, 1e18)));
        assertUpdate(take(-1e18, true, 5, 5), int256(costOf(true, 5, 1e18)), -1e18);
    }

    // ---------------------------------------------------------------- cohorts

    function test_makersShareAnUntouchedCohortProRata() public {
        ask(alice, 0, 0, 30e18);
        ask(bob, 0, 0, 10e18);
        assertEq(head(false, 0).total(), 40e18);
        assertEq(queued(false, 0), 0);

        take(-20e18, false, 0, 0);

        assertEq(unfilled(alice, 0, false), 15e18);
        assertEq(unfilled(bob, 0, false), 5e18);
        assertEq(proceeds(alice, 0, false), 15e18);
        assertEq(proceeds(bob, 0, false), 5e18);
    }

    function test_makerArrivingAfterAFillIsQueued() public {
        ask(alice, 0, 0, 100e18);
        take(-10e18, false, 0, 0);

        // the head is partly filled, so bob and carol pool behind it
        ask(bob, 0, 0, 50e18);
        ask(carol, 0, 0, 50e18);
        assertEq(head(false, 0).total(), 100e18);
        assertEq(head(false, 0).remaining(), 90e18);
        assertTrue(head(false, 0).hasQueued());
        assertEq(queued(false, 0), 100e18);
        assertEq(limitOrders.orderState(address(bob), 0, t0, t1, false).cohort(), 1);

        // alice is filled first, in full, before bob and carol get anything
        take(-90e18, false, 0, 0);
        assertEq(unfilled(alice, 0, false), 0);
        assertEq(proceeds(alice, 0, false), 100e18);
        assertEq(unfilled(bob, 0, false), 50e18);
        assertEq(unfilled(carol, 0, false), 50e18);

        // the queued cohort was promoted and is untouched, so it accepts another maker
        assertEq(head(false, 0).cohort(), 1);
        assertEq(head(false, 0).total(), 100e18);
        assertFalse(head(false, 0).hasQueued());
        assertEq(queued(false, 0), 0);

        take(-40e18, false, 0, 0);
        assertEq(unfilled(bob, 0, false), 30e18);
        assertEq(unfilled(carol, 0, false), 30e18);

        assertUpdate(ask(alice, 0, 0, 0), 0, -100e18);
        assertUpdate(ask(bob, 0, 0, 0), -30e18, -20e18);
        assertUpdate(ask(carol, 0, 0, 0), -30e18, -20e18);
        assertFalse(isLive(false, 0));
    }

    function test_takeFillsThroughTheHeadIntoTheQueuedCohort() public {
        ask(alice, 0, 0, 10e18);
        take(-1e18, false, 0, 0);
        ask(bob, 0, 0, 10e18);

        // one take exhausts alice's cohort and fills part of bob's
        assertUpdate(take(-12e18, false, 0, 0), -12e18, 12e18);
        assertEq(head(false, 0).cohort(), 1);
        assertEq(head(false, 0).total(), 10e18);
        assertEq(head(false, 0).remaining(), 7e18);
        assertTrue(isLive(false, 0));
        assertEq(proceeds(alice, 0, false), 10e18);
        assertEq(unfilled(bob, 0, false), 7e18);

        // and one take exhausts both cohorts
        ask(carol, 0, 0, 5e18);
        assertUpdate(take(-50e18, false, 0, 0), -12e18, 12e18);
        assertEq(head(false, 0).cohort(), 3);
        assertEq(head(false, 0).total(), 0);
        assertFalse(isLive(false, 0));
        assertEq(proceeds(bob, 0, false), 10e18);
        assertEq(proceeds(carol, 0, false), 5e18);
    }

    function test_anyoneCanCloseAHeadCohortWithOneWei() public {
        ask(alice, 0, 0, 100e18);
        take(-1, false, 0, 0);
        ask(bob, 0, 0, 100e18);

        // alice now has strict priority over bob
        assertEq(queued(false, 0), 100e18);
        take(-50e18, false, 0, 0);
        assertEq(unfilled(bob, 0, false), 100e18);
        assertEq(proceeds(bob, 0, false), 0);
    }

    function test_aPartialCancelDoesNotReopenAFilledHead() public {
        // 1 wei is filled and bob queues. Alice's partial cancel must not absorb the 1 wei fill
        ask(alice, 0, 0, 100e18);
        take(-1, false, 0, 0);
        ask(bob, 0, 0, 100e18);
        ask(alice, 0, 0, 40e18);

        assertEq(head(false, 0).total(), head(false, 0).remaining() + 1);
        assertTrue(head(false, 0).hasQueued());
        assertEq(unfilled(alice, 0, false), 40e18);
        assertEq(proceeds(alice, 0, false), 1);

        // carol must not jump ahead of bob
        ask(carol, 0, 0, 100e18);
        assertEq(limitOrders.orderState(address(carol), 0, t0, t1, false).cohort(), 1);
        assertEq(queued(false, 0), 200e18);
    }

    function test_aMemberCancelDoesNotReopenAFilledHead() public {
        // carol's wei is in the head with alice when a taker closes it with 1 wei
        ask(carol, 0, 0, 1);
        ask(alice, 0, 0, 100e18);
        take(-1, false, 0, 0);

        // carol's share of the fill and of the remainder both round to nothing, and the fill stays recorded
        assertUpdate(ask(carol, 0, 0, 0), 0, 0);
        assertEq(head(false, 0).total(), 100e18);
        assertEq(head(false, 0).remaining(), 100e18 - 1);
        assertEq(proceeds(alice, 0, false), 1);

        // so carol's next order queues behind alice instead of sharing her fills
        ask(carol, 0, 0, 900e18);
        assertEq(limitOrders.orderState(address(carol), 0, t0, t1, false).cohort(), 1);
        take(-50e18, false, 0, 0);
        assertEq(proceeds(alice, 0, false), 50e18 + 1);
        assertEq(proceeds(carol, 0, false), 0);
        assertEq(unfilled(carol, 0, false), 900e18);
    }

    function test_dustCancelsNeverUnfillAnotherOrder() public {
        ask(carol, 0, 0, 1000);
        ask(alice, 0, 0, 100e18);
        take(-300, false, 0, 0);

        uint256 aliceProceeds = proceeds(alice, 0, false);
        uint256 aliceUnfilled = unfilled(alice, 0, false);

        // carol takes her order out one unit of unfilled size at a time
        for (uint256 i = 0; i < 400; i++) {
            uint112 carolUnfilled = unfilled(carol, 0, false);
            if (carolUnfilled == 0) break;
            ask(carol, 0, 0, carolUnfilled - 1);

            assertGe(proceeds(alice, 0, false), aliceProceeds, "the filled size of alice never shrinks");
            assertLe(unfilled(alice, 0, false), aliceUnfilled, "the unfilled size of alice never grows");
            aliceProceeds = proceeds(alice, 0, false);
            aliceUnfilled = unfilled(alice, 0, false);
            assertLt(head(false, 0).remaining(), head(false, 0).total(), "the head stays closed");
        }
        ask(carol, 0, 0, 0);

        assertGe(proceeds(alice, 0, false), 299);
        assertLt(head(false, 0).remaining(), head(false, 0).total());

        // everything owed is covered once everyone leaves
        ask(alice, 0, 0, 0);
        (uint128 saved0, uint128 saved1) = savedBalances();
        assertLe(saved0, 1000);
        assertLe(saved1, 300);
    }

    /// @dev Rounding costs an order at most one unit of its size in total, however many other makers exit
    function test_otherMakersExitsCostAnOrderAtMostOneUnit() public {
        // alice rests 5 orders of size 7 and carol 6 of size 1 in one cohort, and takers fill half of it
        for (uint256 i = 0; i < 5; i++) {
            ask(alice, bytes32(i), 0, 7);
        }
        for (uint256 i = 0; i < 6; i++) {
            ask(carol, bytes32(i), 0, 1);
        }
        take(-20, false, 0, 0);
        assertEq(LevelHead.unwrap(head(false, 0)), LevelHead.unwrap(createLevelHead(0, false, 41, 21)));

        // each exit of carol is paid nothing, and can move a unit of alice's orders from unfilled to nothing
        for (uint256 j = 0; j < 6; j++) {
            assertUpdate(ask(carol, bytes32(j), 0, 0), 0, 0);
            for (uint256 i = 0; i < 5; i++) {
                // at level 0 the price is 1, so the proceeds are the filled size
                assertGe(unfilled(alice, bytes32(i), false) + proceeds(alice, bytes32(i), false), 6, "all but one");
                assertGe(proceeds(alice, bytes32(i), false), 3, "the filled size never shrinks");
            }
        }

        // every order of alice gets back all but one unit, as refund and proceeds together
        for (uint256 i = 0; i < 5; i++) {
            PoolBalanceUpdate update = ask(alice, bytes32(i), 0, 0);
            assertGe(-int256(update.delta0()) - int256(update.delta1()), 6, "all but one unit");
        }
    }

    function test_cancelThatLeavesNothingUnfilledExhaustsTheCohort() public {
        ask(alice, 0, 0, 60);
        ask(bob, 0, 0, 40);
        take(-99, false, 0, 0);
        ask(carol, 0, 0, 500);
        // one unit remains of 100, which rounds to nothing for either maker
        assertEq(unfilled(alice, 0, false), 0);
        assertEq(unfilled(bob, 0, false), 0);
        assertEq(proceeds(alice, 0, false), 59);
        assertEq(proceeds(bob, 0, false), 39);

        // bob's exit takes the last unit out of the cohort, which makes alice fully filled and promotes carol
        assertUpdate(ask(bob, 0, 0, 0), 0, -39);
        assertEq(LevelHead.unwrap(head(false, 0)), LevelHead.unwrap(createLevelHead(1, false, 500, 500)));
        assertEq(queued(false, 0), 0);
        assertTrue(isLive(false, 0));
        assertEq(proceeds(alice, 0, false), 60);
        assertUpdate(ask(alice, 0, 0, 0), 0, -60);

        // the takers paid for 99 and the makers were paid 99
        (uint128 saved0, uint128 saved1) = savedBalances();
        assertEq(saved0, 501);
        assertEq(saved1, 0);
    }

    function test_cancelThatLeavesNothingUnfilledClearsALevelWithoutAQueue() public {
        ask(alice, 0, 0, 60);
        ask(bob, 0, 0, 40);
        take(-99, false, 0, 0);

        assertUpdate(ask(bob, 0, 0, 0), 0, -39);
        assertEq(LevelHead.unwrap(head(false, 0)), LevelHead.unwrap(createLevelHead(1, false, 0, 0)));
        assertFalse(isLive(false, 0));
        // nothing is left to take
        assertUpdate(take(-1, false, 0, 0), 0, 0);
        assertUpdate(ask(alice, 0, 0, 0), 0, -60);
    }

    function test_queuedCohortIsPromotedWhenTheHeadIsFullyCancelled() public {
        ask(alice, 0, 0, 100e18);
        take(-10e18, false, 0, 0);
        ask(bob, 0, 0, 50e18);

        assertUpdate(ask(alice, 0, 0, 0), -90e18, -10e18);

        assertEq(head(false, 0).cohort(), 1);
        assertEq(head(false, 0).total(), 50e18);
        assertEq(head(false, 0).remaining(), 50e18);
        assertFalse(head(false, 0).hasQueued());
        assertEq(queued(false, 0), 0);
        assertTrue(isLive(false, 0));
        assertEq(unfilled(bob, 0, false), 50e18);
    }

    function test_cancellingTheWholeQueuedCohortClearsTheFlag() public {
        ask(alice, 0, 0, 100e18);
        take(-10e18, false, 0, 0);
        ask(bob, 0, 0, 50e18);
        assertTrue(head(false, 0).hasQueued());

        assertUpdate(ask(bob, 0, 0, 0), -50e18, 0);
        assertFalse(head(false, 0).hasQueued());
        assertEq(queued(false, 0), 0);
        assertEq(head(false, 0).remaining(), 90e18);
    }

    function test_levelEmptiedByCancellationGetsANewCohortNumber() public {
        ask(alice, 0, 0, 100e18);
        ask(alice, 0, 0, 0);
        // the number advanced, so the head word of a level that was used once is never zero again
        assertEq(LevelHead.unwrap(head(false, 0)), LevelHead.unwrap(createLevelHead(1, false, 0, 0)));
        assertFalse(isLive(false, 0));

        // the next maker starts the new cohort
        ask(bob, 0, 0, 100e18);
        assertEq(limitOrders.orderState(address(bob), 0, t0, t1, false).cohort(), 1);
        assertTrue(isLive(false, 0));

        // a take that exhausts a cohort advances the number as well
        take(-100e18, false, 0, 0);
        assertEq(head(false, 0).cohort(), 2);
        assertEq(proceeds(bob, 0, false), 100e18);
    }

    // ---------------------------------------------------------------- set semantics

    function test_set_reduceInPlaceKeepsPriority() public {
        ask(alice, 0, 0, 100e18);
        take(-10e18, false, 0, 0);
        ask(bob, 0, 0, 50e18);

        // alice has 90 unfilled. Reducing to 45 exits half of her order and keeps her in the head cohort
        assertUpdate(ask(alice, 0, 0, 45e18), -45e18, -5e18);
        assertEq(limitOrders.orderState(address(alice), 0, t0, t1, false).cohort(), 0);
        assertEq(unfilled(alice, 0, false), 45e18);
        assertEq(proceeds(alice, 0, false), 5e18);
        assertEq(head(false, 0).cohort(), 0);

        // the next take still fills alice before bob
        take(-45e18, false, 0, 0);
        assertEq(unfilled(bob, 0, false), 50e18);
    }

    function test_set_sameSizeIsANoOp() public {
        ask(alice, 0, 0, 100e18);
        take(-10e18, false, 0, 0);

        vm.record();
        assertUpdate(ask(alice, 0, 0, 90e18), 0, 0);
        (, bytes32[] memory writes) = vm.accesses(address(limitOrders));
        assertEq(writes.length, 0);
        assertEq(unfilled(alice, 0, false), 90e18);
    }

    function test_set_increaseSettlesAndRequeues() public {
        ask(alice, 0, 0, 100e18);
        take(-10e18, false, 0, 0);
        ask(bob, 0, 0, 50e18);

        // alice asks for more than her 90 unfilled, so she is settled in full: 90 back, 10 of proceeds
        assertUpdate(ask(alice, 0, 0, 95e18), 5e18, -10e18);
        // her exit emptied the head cohort, which promoted bob's untouched cohort
        assertEq(head(false, 0).cohort(), 1);
        assertFalse(head(false, 0).hasQueued());
        // nothing of bob's cohort is filled and nobody is queued behind it, so alice joins it like any newcomer
        assertEq(limitOrders.orderState(address(alice), 0, t0, t1, false).cohort(), 1);
        assertEq(head(false, 0).total(), 145e18);
        assertEq(head(false, 0).remaining(), 145e18);
        assertEq(unfilled(alice, 0, false), 95e18);
        assertEq(unfilled(bob, 0, false), 50e18);
    }

    function test_set_increaseBehindAPartlyFilledHeadQueues() public {
        ask(alice, 0, 0, 100e18);
        ask(bob, 0, 0, 100e18);
        take(-20e18, false, 0, 0);

        // alice is settled out of the head cohort, which bob still shares, and is placed behind it
        assertUpdate(ask(alice, 0, 0, 95e18), 5e18, -10e18);
        assertEq(head(false, 0).cohort(), 0);
        assertTrue(head(false, 0).hasQueued());
        assertEq(head(false, 0).total(), 100e18);
        assertEq(head(false, 0).remaining(), 90e18);
        assertEq(queued(false, 0), 95e18);
        assertEq(limitOrders.orderState(address(alice), 0, t0, t1, false).cohort(), 1);
    }

    function test_set_increaseOfAnUntouchedOrderStaysInTheHead() public {
        ask(alice, 0, 0, 100e18);
        ask(bob, 0, 0, 100e18);
        assertUpdate(ask(alice, 0, 0, 150e18), 50e18, 0);
        assertEq(head(false, 0).total(), 250e18);
        assertEq(limitOrders.orderState(address(alice), 0, t0, t1, false).cohort(), 0);
    }

    function test_set_moveToAnotherLevel() public {
        ask(alice, 0, 0, 100e18);
        take(-10e18, false, 0, 0);

        assertUpdate(ask(alice, 0, 7, 100e18), 10e18, -10e18);
        assertFalse(isLive(false, 0));
        assertTrue(isLive(false, 7));
        assertEq(limitOrders.orderState(address(alice), 0, t0, t1, false).level(), 7);
        assertEq(head(false, 7).total(), 100e18);
    }

    function test_set_moveOfTheSameSizeMakesNoCoreCall() public {
        ask(alice, 0, 0, 100e18);

        vm.expectCall(address(core), abi.encodeWithSelector(ICore.updateSavedBalances.selector), 0);
        assertUpdate(ask(alice, 0, 7, 100e18), 0, 0);

        (uint128 saved0,) = savedBalances();
        assertEq(saved0, 100e18);
    }

    function test_set_collectByCancellingAndPlacingAgainInOneBatch() public {
        ask(alice, 0, 0, 100e18);
        take(-10e18, false, 0, 0);

        bytes memory operations = bytes.concat(
            LimitOrdersLib.encodeOperation(0, createSetParameters(false, 0, 0)),
            LimitOrdersLib.encodeOperation(0, createSetParameters(false, 0, 90e18))
        );
        // the refund nets against the deposit, so only the proceeds move
        assertUpdate(alice.setBatch(t0, t1, operations), 0, -10e18);
        assertEq(unfilled(alice, 0, false), 90e18);
        assertEq(proceeds(alice, 0, false), 0);
    }

    function test_set_batchNetsBothSides() public {
        bytes memory operations = bytes.concat(
            LimitOrdersLib.encodeOperation(0, createSetParameters(false, 5, 10e18)),
            LimitOrdersLib.encodeOperation(bytes32(uint256(1)), createSetParameters(false, 6, 20e18)),
            LimitOrdersLib.encodeOperation(0, createSetParameters(true, -5, 7e18))
        );
        assertUpdate(alice.setBatch(t0, t1, operations), 30e18, 7e18);

        operations = bytes.concat(
            LimitOrdersLib.encodeOperation(0, createSetParameters(false, 5, 0)),
            LimitOrdersLib.encodeOperation(bytes32(uint256(1)), createSetParameters(false, 9, 25e18)),
            LimitOrdersLib.encodeOperation(0, createSetParameters(true, -5, 6e18))
        );
        assertUpdate(alice.setBatch(t0, t1, operations), -5e18, -1e18);
    }

    function test_set_ordersOfDifferentOwnersSaltsAndSidesAreSeparate() public {
        ask(alice, 0, 0, 1e18);
        ask(alice, bytes32(uint256(1)), 0, 2e18);
        ask(bob, 0, 0, 4e18);
        bid(alice, 0, 0, 8e18);

        assertEq(unfilled(alice, 0, false), 1e18);
        assertEq(unfilled(alice, bytes32(uint256(1)), false), 2e18);
        assertEq(unfilled(bob, 0, false), 4e18);
        assertEq(unfilled(alice, 0, true), 8e18);
        assertEq(head(false, 0).total(), 7e18);
        assertEq(head(true, 0).total(), 8e18);
    }

    function test_set_cancelOfAMissingOrderIsANoOp() public {
        vm.record();
        assertUpdate(ask(alice, 0, 5, 0), 0, 0);
        (, bytes32[] memory writes) = vm.accesses(address(limitOrders));
        assertEq(writes.length, 0);
    }

    function test_set_reducePartlyFilledOrderRoundsInFavorOfTheBook() public {
        ask(alice, 0, 0, 10);
        ask(bob, 0, 0, 7);
        take(-5, false, 0, 0);
        // the cohort holds 17 of which 12 remain: alice has floor(10 * 12 / 17) = 7 unfilled
        assertEq(unfilled(alice, 0, false), 7);

        // resting 3 needs a size of ceil(3 * 17 / 12) = 5, so 5 of her size exits: floor(5 * 12 / 17) = 3
        // refunded, and 5 - ceil(5 * 12 / 17) = 1 counted as filled
        assertUpdate(ask(alice, 0, 0, 3), -3, -1);
        assertEq(limitOrders.orderState(address(alice), 0, t0, t1, false).size(), 5);
        // the cohort gives up ceil(5 * 12 / 17) = 4, so the dust belongs to nobody and the filled 5 stay filled
        assertEq(head(false, 0).total(), 12);
        assertEq(head(false, 0).remaining(), 8);
        assertEq(unfilled(alice, 0, false), 3);
        assertEq(unfilled(bob, 0, false), 4);
    }

    function test_set_reducePartlyFilledOrderCanRestOneLessThanAsked() public {
        ask(alice, 0, 0, 3);
        ask(bob, 0, 0, 1);
        take(-2, false, 0, 0);
        // the cohort holds 4 of which 2 remain: alice has floor(3 * 2 / 4) = 1 unfilled
        assertEq(unfilled(alice, 0, false), 1);

        // resting 1 needs a size of ceil(1 * 4 / 2) = 2, so 1 of her size exits and the cohort gives up
        // ceil(1 * 2 / 4) = 1, which leaves her floor(2 * 1 / 3) = 0
        assertUpdate(ask(alice, 0, 0, 1), 0, 0);
        assertEq(limitOrders.orderState(address(alice), 0, t0, t1, false).size(), 2);
        assertEq(head(false, 0).total(), 3);
        assertEq(head(false, 0).remaining(), 1);
        assertEq(unfilled(alice, 0, false), 0);
        assertEq(proceeds(alice, 0, false), 1);
    }

    // ---------------------------------------------------------------- books

    function test_booksOfDifferentPairsAreSeparate() public {
        TestToken other = new TestToken(address(this));
        other.transfer(address(alice), 1 << 200);
        // the second book pairs token0 with a new token; alice sells token0 in both
        (address a, address b) = address(other) < t0 ? (address(other), t0) : (t0, address(other));
        bool sellsB = b == t0;

        ask(alice, 0, 0, 5e18);
        alice.set(a, b, 0, createSetParameters(sellsB, 0, 3e18));

        assertEq(head(false, 0).total(), 5e18);
        (LevelHead otherHead,) = limitOrders.levelState(a, b, sellsB, 0);
        assertEq(otherHead.total(), 3e18);

        (uint128 savedA, uint128 savedB) = core.savedBalances(address(limitOrders), a, b, bytes32(0));
        assertEq(sellsB ? savedB : savedA, 3e18);
        assertEq(sellsB ? savedA : savedB, 0);
        (uint128 saved0,) = savedBalances();
        assertEq(saved0, 5e18);

        // a take in one book leaves the other alone
        take(-5e18, false, 0, 0);
        assertFalse(isLive(false, 0));
        (otherHead,) = limitOrders.levelState(a, b, sellsB, 0);
        assertEq(otherHead.remaining(), 3e18);
    }

    function test_nativeTokenBook() public {
        uint256 balanceBefore = address(alice).balance;
        alice.set(NATIVE_TOKEN_ADDRESS, t1, 0, createSetParameters(false, 0, 2 ether));
        assertEq(address(alice).balance, balanceBefore - 2 ether);

        PoolBalanceUpdate update =
            taker.take(NATIVE_TOKEN_ADDRESS, t1, createTakeParameters(-1 ether, false, 0, 0, false));
        assertUpdate(update, -1 ether, 1 ether);

        update = alice.set(NATIVE_TOKEN_ADDRESS, t1, 0, createSetParameters(false, 0, 0));
        assertUpdate(update, -1 ether, -1 ether);
        assertEq(address(alice).balance, balanceBefore - 1 ether);
    }

    // ---------------------------------------------------------------- logs

    function test_logs() public {
        SetParameters params = createSetParameters(false, 3, 100e18);
        vm.recordLogs();
        PoolBalanceUpdate placed = alice.set(t0, t1, bytes32(uint256(42)), params);
        bytes memory data = _onlyBookLog();
        assertEq(
            data,
            abi.encodePacked(
                address(alice), t0, t1, bytes32(uint256(42)), params, createSetResult(true, 0, 0, 0), placed
            )
        );
        assertEq(data.length, 188);

        TakeParameters takeParams = createTakeParameters(-40e18, false, 0, 5, false);
        vm.recordLogs();
        PoolBalanceUpdate update = taker.take(t0, t1, takeParams);
        data = _onlyBookLog();
        assertEq(data, abi.encodePacked(t0, t1, takeParams, update));
        assertEq(data.length, 104);
    }

    function test_logs_setResultOfEveryKindOfOperation() public {
        bytes32 salt = bytes32(uint256(7));
        ask(alice, salt, 3, 100e18);
        ask(carol, 0, 3, 100e18);
        take(-50e18, false, 3, 3);
        ask(bob, salt, 3, 30e18);

        // a reduction in place of a partly filled order: the head gives up the unfilled share of what exits
        vm.recordLogs();
        PoolBalanceUpdate update = ask(alice, salt, 3, 60e18);
        assertEq(
            _onlyBookLog(),
            abi.encodePacked(
                address(alice),
                t0,
                t1,
                salt,
                createSetParameters(false, 3, 60e18),
                createSetResult(false, 3, 15e18, 5e18),
                update
            )
        );

        // a move: everything left of the order exits its level and the size is placed at the new one
        vm.recordLogs();
        update = ask(alice, salt, 4, 10e18);
        assertEq(
            _onlyBookLog(),
            abi.encodePacked(
                address(alice),
                t0,
                t1,
                salt,
                createSetParameters(false, 4, 10e18),
                createSetResult(true, 3, 60e18, 20e18),
                update
            )
        );

        // a queued order that is cancelled
        vm.recordLogs();
        update = ask(bob, salt, 3, 0);
        assertEq(
            _onlyBookLog(),
            abi.encodePacked(
                address(bob),
                t0,
                t1,
                salt,
                createSetParameters(false, 3, 0),
                createSetResult(false, 3, 30e18, 0),
                update
            )
        );

        // a fully filled order that is collected and placed again in one batch, and a missing order
        take(-10e18, false, 4, 4);
        bytes memory operations = bytes.concat(
            LimitOrdersLib.encodeOperation(salt, createSetParameters(false, 4, 0)),
            LimitOrdersLib.encodeOperation(salt, createSetParameters(false, 4, 10e18)),
            LimitOrdersLib.encodeOperation(bytes32(uint256(99)), createSetParameters(true, -2, 0))
        );
        vm.recordLogs();
        update = alice.setBatch(t0, t1, operations);
        assertEq(
            _onlyBookLog(),
            abi.encodePacked(
                abi.encodePacked(address(alice), t0, t1),
                abi.encodePacked(salt, createSetParameters(false, 4, 0), createSetResult(false, 4, 0, 10e18)),
                abi.encodePacked(salt, createSetParameters(false, 4, 10e18), createSetResult(true, 0, 0, 0)),
                abi.encodePacked(
                    bytes32(uint256(99)), createSetParameters(true, -2, 0), createSetResult(false, 0, 0, 0)
                ),
                update
            )
        );
    }

    function test_logs_carryOnlyTheDefinedFieldsOfTheParameters(uint256 dirt) public {
        SetParameters setParams = createSetParameters(false, 3, 100e18);
        TakeParameters takeParams = createTakeParameters(-40e18, false, 0, 5, false);
        bytes32 dirtySet = SetParameters.unwrap(setParams) | bytes32(dirt << 137);
        bytes32 dirtyTake = TakeParameters.unwrap(takeParams) | bytes32((dirt << 178) >> 128);

        vm.recordLogs();
        bytes memory result = alice.forwardRawAndSettle(t0, t1, abi.encode(t0, t1, bytes32(0), dirtySet));
        assertEq(
            _onlyBookLog(),
            abi.encodePacked(address(alice), t0, t1, bytes32(0), setParams, createSetResult(true, 0, 0, 0), result)
        );

        vm.recordLogs();
        result = taker.forwardRawAndSettle(t0, t1, abi.encode(t0, t1, dirtyTake));
        assertEq(_onlyBookLog(), abi.encodePacked(t0, t1, takeParams, result));
        assertEq(head(false, 3).remaining(), 60e18);
    }

    function test_logs_aTakeThatFillsNothingLogsNothing() public {
        ask(alice, 0, 3, 100e18);
        vm.recordLogs();
        assertUpdate(take(-40e18, false, 4, 9), 0, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(logs[i].emitter != address(limitOrders));
        }
    }

    /// @dev The data of the single anonymous log the book emitted since `vm.recordLogs`
    function _onlyBookLog() private returns (bytes memory data) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 count;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(limitOrders)) continue;
            assertEq(logs[i].topics.length, 0);
            data = logs[i].data;
            count++;
        }
        assertEq(count, 1);
    }

    // ---------------------------------------------------------------- validation

    function test_revert_onlyCore(address caller) public {
        vm.assume(caller != address(core));
        vm.prank(caller);
        vm.expectRevert(UsesCore.CoreOnly.selector);
        limitOrders.forwarded_2374103877(Locker.wrap(bytes32(uint256(uint160(caller)))));
    }

    function test_revert_tokensNotSorted() public {
        bytes32 params = TakeParameters.unwrap(createTakeParameters(1, false, 0, 0, false));

        vm.expectRevert(ILimitOrders.TokensNotSorted.selector);
        taker.forwardRaw(abi.encode(t1, t0, params));

        vm.expectRevert(ILimitOrders.TokensNotSorted.selector);
        taker.forwardRaw(abi.encode(t0, t0, params));

        // dirty upper bits of either token
        vm.expectRevert(ILimitOrders.TokensNotSorted.selector);
        taker.forwardRaw(abi.encode(uint256(uint160(t0)), uint256(uint160(t1)) | (1 << 160), params));

        vm.expectRevert(ILimitOrders.TokensNotSorted.selector);
        taker.forwardRaw(abi.encode(uint256(uint160(t0)) | (1 << 255), uint256(uint160(t1)), params));

        // a payload too short to hold both tokens
        vm.expectRevert(ILimitOrders.TokensNotSorted.selector);
        taker.forwardRaw(abi.encode(t0));

        vm.expectRevert(ILimitOrders.TokensNotSorted.selector);
        taker.forwardRaw("");
    }

    function test_revert_invalidPayloadLength(uint256 length) public {
        // every length other than a take (96) and a whole number of operations after the tokens
        length = bound(length, 64, 1024);
        vm.assume(length != 96 && (length < 128 || length % 64 != 0));

        bytes memory payload = new bytes(length);
        address _t0 = t0;
        address _t1 = t1;
        assembly ("memory-safe") {
            mstore(add(payload, 32), _t0)
            mstore(add(payload, 64), _t1)
        }

        vm.expectRevert(ILimitOrders.InvalidPayloadLength.selector);
        taker.forwardRaw(payload);
    }

    function test_revert_invalidPayloadLength_libraryRejectsOperationsOfAnyOtherLength(uint256 length) public {
        length = bound(length, 0, 1024);
        vm.assume(length == 0 || length % 64 != 0);

        vm.expectRevert(ILimitOrders.InvalidPayloadLength.selector);
        alice.setBatch(t0, t1, new bytes(length));
    }

    function test_revert_invalidPayloadLength_setBatchOf32BytesIsNotATake() public {
        ask(alice, 0, 0, 10e18);

        // 32 bytes of operations after the two tokens have the length of a take
        bytes memory operations = abi.encodePacked(createTakeParameters(-1e18, false, 0, 0, false));
        vm.expectRevert(ILimitOrders.InvalidPayloadLength.selector);
        bob.setBatch(t0, t1, operations);
        assertEq(head(false, 0).remaining(), 10e18);
    }

    function test_revert_set_invalidLevel() public {
        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, MAX_LEVEL + 1));
        ask(alice, 0, MAX_LEVEL + 1, 1);

        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, MIN_LEVEL - 1));
        bid(alice, 0, MIN_LEVEL - 1, 1);

        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, type(int24).min));
        ask(alice, 0, type(int24).min, 1);

        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, type(int24).max));
        ask(alice, 0, type(int24).max, 1);

        // the extreme valid levels are accepted
        ask(alice, 0, MAX_LEVEL, 1);
        ask(alice, bytes32(uint256(1)), MIN_LEVEL, 1);
        bid(alice, 0, MAX_LEVEL, 1);
        bid(alice, bytes32(uint256(1)), MIN_LEVEL, 1);
    }

    function test_revert_take_invalidLevel() public {
        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, MAX_LEVEL + 1));
        take(1, true, 0, MAX_LEVEL + 1);

        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, MIN_LEVEL - 1));
        take(1, true, MIN_LEVEL - 1, 0);

        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, MIN_LEVEL - 1));
        take(1, false, 0, MIN_LEVEL - 1);

        vm.expectRevert(abi.encodeWithSelector(InvalidLevel.selector, MAX_LEVEL + 1));
        take(1, false, MAX_LEVEL + 1, 0);
    }

    function test_revert_sizeOverflow() public {
        ask(alice, 0, 0, type(uint112).max);

        vm.expectRevert(ILimitOrders.SizeOverflow.selector);
        ask(bob, 0, 0, 1);

        // the queued cohort has the same limit
        take(-1, false, 0, 0);
        ask(bob, 0, 0, type(uint112).max);
        vm.expectRevert(ILimitOrders.SizeOverflow.selector);
        ask(carol, 0, 0, 1);
    }

    function test_cohortOverflow_levelRetiresWhenATakeUsesTheLastNumber() public {
        ask(alice, 0, 0, 10e18);
        ask(carol, 0, 1, 10e18);
        _setCohort(false, 0, MAX_COHORT - 1);

        // exhausting the last cohort that can have members never reverts, also in a sweep past the level
        take(-9e18, false, 0, 0);
        assertUpdate(take(-2e18, false, 0, 1), -2e18, int256(1e18 + costOf(false, 1, 1e18)));
        assertEq(LevelHead.unwrap(head(false, 0)), LevelHead.unwrap(createLevelHead(uint32(MAX_COHORT), false, 0, 0)));
        assertFalse(isLive(false, 0));

        // alice is paid in full
        assertUpdate(ask(alice, 0, 0, 0), 0, -10e18);

        // the level takes no more orders, on that side only
        vm.expectRevert(ILimitOrders.CohortOverflow.selector);
        ask(bob, 0, 0, 1);
        bid(bob, 0, 0, 1e18);

        // and takes pass over it
        assertUpdate(take(-1e18, false, -5, 5), -1e18, int256(costOf(false, 1, 1e18)));
    }

    function test_cohortOverflow_levelRetiresWhenATakeExhaustsTwoCohorts() public {
        ask(alice, 0, 0, 10e18);
        _setCohort(false, 0, MAX_COHORT - 2);
        take(-1e18, false, 0, 0);
        ask(bob, 0, 0, 10e18);
        assertEq(limitOrders.orderState(address(bob), 0, t0, t1, false).cohort(), MAX_COHORT - 1);

        // exhausting both cohorts lands on the last number
        assertUpdate(take(-20e18, false, 0, 0), -19e18, 19e18);
        assertEq(LevelHead.unwrap(head(false, 0)), LevelHead.unwrap(createLevelHead(uint32(MAX_COHORT), false, 0, 0)));
        assertEq(queued(false, 0), 0);
        assertFalse(isLive(false, 0));

        assertUpdate(ask(alice, 0, 0, 0), 0, -10e18);
        assertUpdate(ask(bob, 0, 0, 0), 0, -10e18);
        vm.expectRevert(ILimitOrders.CohortOverflow.selector);
        ask(bob, 0, 0, 1);
    }

    function test_revert_cohortOverflow_queueingBehindTheLastCohortWithMembers() public {
        ask(alice, 0, 0, 10e18);
        _setCohort(false, 0, MAX_COHORT - 1);
        take(-1e18, false, 0, 0);

        // a cohort queued here would get the last number, and every promotion relies on a number after it
        vm.expectRevert(ILimitOrders.CohortOverflow.selector);
        ask(bob, 0, 0, 10e18);

        // one number earlier it can still queue
        _setCohort(false, 0, MAX_COHORT - 2);
        ask(bob, 0, 0, 10e18);
        assertEq(limitOrders.orderState(address(bob), 0, t0, t1, false).cohort(), MAX_COHORT - 1);
    }

    function test_cohortOverflow_levelRetiresWhenACancelUsesTheLastNumber() public {
        ask(alice, 0, 0, 10e18);
        _setCohort(false, 0, MAX_COHORT - 1);
        take(-1e18, false, 0, 0);

        // the last maker can always leave
        assertUpdate(ask(alice, 0, 0, 0), -9e18, -1e18);
        assertEq(LevelHead.unwrap(head(false, 0)), LevelHead.unwrap(createLevelHead(uint32(MAX_COHORT), false, 0, 0)));
        assertFalse(isLive(false, 0));

        vm.expectRevert(ILimitOrders.CohortOverflow.selector);
        ask(alice, 0, 0, 10e18);

        // a batch that would place at the retired level reverts as a whole, and other levels are unaffected
        ask(alice, 0, 1, 10e18);
        assertUpdate(take(-1e18, false, 0, 1), -1e18, int256(costOf(false, 1, 1e18)));
    }

    function _setCohort(bool isToken1, int24 level, uint256 cohort) private {
        // rewrites the level's cohort number and that of alice's order with salt 0, which must be its only member
        StorageSlot slot =
            LimitOrdersStorageLayout.levelHeadSlot(LimitOrdersStorageLayout.bookId(t0, t1), isToken1, level);
        LevelHead h = head(isToken1, level);
        vm.store(
            address(limitOrders),
            StorageSlot.unwrap(slot),
            LevelHead.unwrap(createLevelHead(uint32(cohort), h.hasQueued(), h.total(), h.remaining()))
        );
        StorageSlot orderSlot =
            LimitOrdersStorageLayout.orderSlot(address(alice), 0, LimitOrdersStorageLayout.bookId(t0, t1), isToken1);
        bytes32 order = vm.load(address(limitOrders), StorageSlot.unwrap(orderSlot));
        vm.store(
            address(limitOrders),
            StorageSlot.unwrap(orderSlot),
            (order & bytes32(uint256(type(uint136).max))) | bytes32(cohort << 136)
        );
    }

    function test_revert_amountOverflow_take() public {
        // at the highest level one unit of token0 costs more than an int128 holds
        ask(alice, 0, MAX_LEVEL, 10);
        assertGt(costOf(false, MAX_LEVEL, 1), uint256(uint128(type(int128).max)));

        vm.expectRevert(ILimitOrders.AmountOverflow.selector);
        take(-1, false, MAX_LEVEL, MAX_LEVEL);

        // an exact input cannot afford a unit there, so it buys and spends nothing rather than reverting
        assertUpdate(take(type(int128).max, true, MAX_LEVEL, MAX_LEVEL), 0, 0);

        // the maker can always cancel
        assertUpdate(ask(alice, 0, MAX_LEVEL, 0), -10, 0);
    }

    function test_take_largestExactOutput() public {
        ask(alice, 0, MIN_LEVEL, type(uint112).max);
        // the whole level costs one unit at the lowest price
        assertUpdate(take(type(int128).min, false, MIN_LEVEL, MIN_LEVEL), -int256(uint256(type(uint112).max)), 1);
    }

    function test_take_costOfExactlyInt128MaxIsSupported() public {
        // a level whose price is about 2**100, so that the largest affordable fill costs just under type(int128).max
        int24 high = 693147;
        uint256 maxAmount = uint256(uint128(type(int128).max));
        uint112 highSize = uint112(FixedPointMathLib.fullMulDiv(maxAmount, Q128, price(false, high)));
        uint256 highCost = costOf(false, high, highSize);
        assertLe(highCost, maxAmount);

        // one unit at level 0 costs exactly one, so the rest of the int128 range is filled there
        assertEq(price(false, 0), Q128);
        uint112 lowSize = uint112(maxAmount - highCost);
        assertGt(lowSize, 0);

        ask(alice, 0, 0, lowSize);
        ask(bob, 0, high, highSize);

        assertUpdate(
            take(-int128(uint128(lowSize) + highSize), false, 0, high),
            -(int256(uint256(lowSize)) + int256(uint256(highSize))),
            type(int128).max
        );
        assertFalse(isLive(false, 0));
        assertFalse(isLive(false, high));
    }

    function test_revert_amountOverflow_set_proceedsCanBeNettedAgainstADeposit() public {
        int24 high = 693147;
        uint256 maxAmount = uint256(uint128(type(int128).max));
        // the most a single take can buy at this level, and an order two units larger
        uint112 perTake = uint112(FixedPointMathLib.fullMulDiv(maxAmount, Q128, price(false, high)));
        uint112 size = perTake + 2;

        ask(alice, 0, high, size);
        // two takes fill the order, each paying no more than an int128 holds
        take(-int128(uint128(perTake)), false, high, high);
        take(-2, false, high, high);
        assertFalse(isLive(false, high));

        uint256 owed = proceeds(alice, 0, false);
        assertEq(owed, proceedsOf(false, high, size));
        assertGt(owed, maxAmount);

        // the payout alone does not fit in the update, so the batch reverts instead of truncating it
        vm.expectRevert(ILimitOrders.AmountOverflow.selector);
        ask(alice, 0, high, 0);
        assertEq(proceeds(alice, 0, false), owed);

        // the range applies to the net of the batch: a bid deposit of the excess brings it back within range
        uint112 deposit = uint112(owed - maxAmount);
        uint256 balanceBefore = token1.balanceOf(address(alice));
        assertUpdate(
            alice.setBatch(
                t0,
                t1,
                bytes.concat(
                    LimitOrdersLib.encodeOperation(0, createSetParameters(false, high, 0)),
                    LimitOrdersLib.encodeOperation(bytes32(uint256(1)), createSetParameters(true, 0, deposit))
                )
            ),
            0,
            -int256(maxAmount)
        );
        assertEq(LimitOrderState.unwrap(limitOrders.orderState(address(alice), 0, t0, t1, false)), bytes32(0));

        // and the deposit comes back in full, so the maker receives exactly what the order was owed
        assertUpdate(bid(alice, bytes32(uint256(1)), 0, 0), 0, -int256(uint256(deposit)));
        assertEq(token1.balanceOf(address(alice)) - balanceBefore, owed);
    }

    // ---------------------------------------------------------------- irreversibility

    function test_fillIsNotReversedByAnOppositeTrade() public {
        ask(alice, 0, 0, 100e18);
        take(-40e18, false, 0, 0);
        assertEq(unfilled(alice, 0, false), 60e18);

        // trading the other way consumes bids and never gives size back to the ask
        bid(bob, 0, 0, 100e18);
        take(-100e18, true, 0, 0);
        assertEq(unfilled(alice, 0, false), 60e18);
        assertEq(proceeds(alice, 0, false), 40e18);
        assertEq(head(false, 0).remaining(), 60e18);
    }

    function test_cancellingInSlicesNeverBeatsCancellingAtOnce() public {
        ask(alice, 0, 0, 1000);
        ask(bob, 0, 0, 1);
        take(-999, false, 0, 0);
        // 1001 total, 2 remaining: alice is entitled to floor(1000 * 2 / 1001) = 1
        assertEq(unfilled(alice, 0, false), 1);

        uint256 snapshot = vm.snapshotState();
        PoolBalanceUpdate atOnce = ask(alice, 0, 0, 0);
        vm.revertToState(snapshot);

        // reducing to her whole entitlement keeps ceil(1 * 1001 / 2) = 501 of her size and settles the other 499,
        // none of which is refunded and 498 of which counts as filled. The cohort gives up 1 for the slice
        assertUpdate(ask(alice, 0, 0, 1), 0, -498);
        assertEq(unfilled(alice, 0, false), 0);
        PoolBalanceUpdate rest = ask(alice, 0, 0, 0);

        // receipts are negative deltas, so the slices together receive no more than the single cancellation
        assertGe(int256(rest.delta0()), int256(atOnce.delta0()));
        assertGe(int256(rest.delta1()) - 498, int256(atOnce.delta1()));
        assertUpdate(atOnce, -1, -998);
        assertUpdate(rest, 0, -500);
    }

    // ---------------------------------------------------------------- gas bound

    function test_takeReadsNothingOutsideItsWindow() public {
        // live levels on both sides of the window, in other bitmap words too
        ask(alice, 0, -700, 1e18);
        ask(alice, bytes32(uint256(1)), -1, 1e18);
        ask(alice, bytes32(uint256(2)), 3, 1e18);
        ask(alice, bytes32(uint256(3)), 4, 1e18);
        ask(alice, bytes32(uint256(4)), 10, 1e18);
        ask(alice, bytes32(uint256(5)), 600, 1e18);

        int24 startLevel = 2;
        int24 limitLevel = 9;

        vm.record();
        take(-100e18, false, startLevel, limitLevel);
        (bytes32[] memory reads,) = vm.accesses(address(limitOrders));

        bytes32 bookId = LimitOrdersStorageLayout.bookId(t0, t1);
        uint256 word = LimitOrdersStorageLayout.levelIndex(startLevel) >> 8;
        assertEq(LimitOrdersStorageLayout.levelIndex(limitLevel) >> 8, word, "window spans one word");
        bytes32 bitmapSlot = StorageSlot.unwrap(LimitOrdersStorageLayout.bitmapsSlot(bookId, false).add(word));

        assertGt(reads.length, 0);
        for (uint256 i = 0; i < reads.length; i++) {
            if (reads[i] == bitmapSlot) continue;
            bool inWindow;
            for (int24 level = startLevel; level <= limitLevel; level++) {
                StorageSlot slot = LimitOrdersStorageLayout.levelHeadSlot(bookId, false, level);
                if (reads[i] == StorageSlot.unwrap(slot) || reads[i] == StorageSlot.unwrap(slot.next())) {
                    inWindow = true;
                }
            }
            assertTrue(inWindow, "read outside the window");
        }

        // the levels outside the window were not touched
        assertEq(head(false, -700).remaining(), 1e18);
        assertEq(head(false, -1).remaining(), 1e18);
        assertEq(head(false, 10).remaining(), 1e18);
        assertEq(head(false, 600).remaining(), 1e18);
    }

    function test_takeReadsOneBitmapWordPer256LevelsOfWindow(uint256 wordsSeed) public {
        // an empty window of n words costs n bitmap reads and nothing else
        uint256 words = bound(wordsSeed, 1, 40);
        int24 startLevel = 0;
        int24 limitLevel = int24(int256(words * 256 - 1));

        vm.record();
        take(-1e18, false, startLevel, limitLevel);
        (bytes32[] memory reads, bytes32[] memory writes) = vm.accesses(address(limitOrders));
        assertEq(reads.length, words);
        assertEq(writes.length, 0);
    }

    function test_placeAndCancelAtTheExtremeLevelCostsAWindowedTakerNothing() public {
        ask(alice, 0, 5, 10e18);
        ask(alice, bytes32(uint256(1)), 6, 10e18);

        uint256 snapshot = vm.snapshotState();
        coolAllContracts();
        take(-15e18, false, 0, 20);
        uint256 gasBefore = taker.lastForwardGas();
        vm.revertToState(snapshot);

        // the grief that made a cached top-of-book expensive: touch the far ends of the book
        ask(bob, 0, MIN_LEVEL, 1);
        ask(bob, 0, MIN_LEVEL, 0);
        ask(bob, 0, MAX_LEVEL, 1);
        ask(bob, 0, MAX_LEVEL, 0);
        // and leave dust resting at both extremes
        ask(carol, 0, MIN_LEVEL + 1, 1);
        ask(carol, bytes32(uint256(1)), MAX_LEVEL - 1, 1);

        coolAllContracts();
        take(-15e18, false, 0, 20);
        assertEq(taker.lastForwardGas(), gasBefore);
    }

    function test_takerCostDoesNotDependOnTheNumberOfOrdersAtALevel() public {
        ask(alice, 0, 5, 1000);

        uint256 snapshot = vm.snapshotState();
        coolAllContracts();
        take(-1000, false, 5, 5);
        uint256 gasOneOrder = taker.lastForwardGas();
        vm.revertToState(snapshot);

        // a hundred dust orders at the same level
        ask(alice, 0, 5, 0);
        for (uint256 i = 0; i < 100; i++) {
            ask(bob, bytes32(i), 5, 10);
        }

        coolAllContracts();
        take(-1000, false, 5, 5);
        assertEq(taker.lastForwardGas(), gasOneOrder);
    }

    // ---------------------------------------------------------------- extreme levels

    /// @dev At both ends of the level range, and at the highest price a taker can pay, takers pay at least what
    ///      makers are paid and every maker can exit
    function test_priceConservationAtExtremeLevels(uint112 size, uint112 takeSize, bool isToken1, uint8 which) public {
        // the lowest price, the highest price a single unit can be bought at, and the highest price
        int24 level = which % 3 == 0 ? MIN_LEVEL : which % 3 == 1 ? int24(880000) : MAX_LEVEL;
        // bids mirror asks: their price is that of the opposite level
        if (isToken1) level = -level;
        uint256 priceX128 = price(isToken1, level);

        size = uint112(bound(size, 1, type(uint112).max));
        takeSize = uint112(bound(takeSize, 1, size));
        // keep what the taker pays within an int128
        uint256 maxTake = FixedPointMathLib.fullMulDiv(uint256(uint128(type(int128).max)), Q128, priceX128);

        alice.set(t0, t1, 0, createSetParameters(isToken1, level, size));

        if (maxTake == 0) {
            // nothing can be bought at this price, and the maker gets everything back
            vm.expectRevert(ILimitOrders.AmountOverflow.selector);
            take(-int128(uint128(takeSize)), isToken1, level, level);
            PoolBalanceUpdate refund = alice.set(t0, t1, 0, createSetParameters(isToken1, level, 0));
            assertEq(isToken1 ? refund.delta1() : refund.delta0(), -int256(uint256(size)));
            return;
        }
        if (takeSize > maxTake) takeSize = uint112(maxTake);

        PoolBalanceUpdate taken = take(-int128(uint128(takeSize)), isToken1, level, level);
        uint256 paid = uint256(int256(isToken1 ? taken.delta0() : taken.delta1()));
        assertEq(isToken1 ? taken.delta1() : taken.delta0(), -int256(uint256(takeSize)));
        assertEq(paid, costOf(isToken1, level, takeSize));

        PoolBalanceUpdate exit = alice.set(t0, t1, 0, createSetParameters(isToken1, level, 0));
        uint256 received = uint256(-int256(isToken1 ? exit.delta0() : exit.delta1()));
        uint256 refunded = uint256(-int256(isToken1 ? exit.delta1() : exit.delta0()));

        assertEq(refunded, size - takeSize, "the unfilled size is refunded exactly");
        assertLe(received, paid, "the maker is paid no more than the taker paid");
        assertLe(paid - received, 1, "at most one unit of rounding stays in the book");

        (uint128 saved0, uint128 saved1) = savedBalances();
        assertEq(isToken1 ? saved1 : saved0, 0);
        assertEq(isToken1 ? saved0 : saved1, paid - received);
    }

    /// @dev An exact input at any level never pays less than the fill costs and never more than the input
    function test_exactInputConservation(uint112 size, uint128 input, int24 level, bool isToken1, bool consumeAll)
        public
    {
        level = int24(bound(level, MIN_LEVEL, MAX_LEVEL));
        size = uint112(bound(size, 1, type(uint112).max));
        input = uint128(bound(input, 1, uint128(type(int128).max)));
        uint256 priceX128 = price(isToken1, level);

        alice.set(t0, t1, 0, createSetParameters(isToken1, level, size));

        // an exact input of the buy token of the side
        PoolBalanceUpdate taken =
            taker.take(t0, t1, createTakeParameters(int128(input), !isToken1, level, level, consumeAll));
        uint256 paid = uint256(int256(isToken1 ? taken.delta0() : taken.delta1()));
        uint256 bought = uint256(-int256(isToken1 ? taken.delta1() : taken.delta0()));

        uint256 affordable = FixedPointMathLib.fullMulDiv(input, Q128, priceX128);
        assertEq(bought, FixedPointMathLib.min(affordable, size), "buys all it can afford");
        assertLe(paid, input, "never pays more than the input");
        assertGe(paid, costOf(isToken1, level, bought), "never pays less than the fill costs");
        // the input is consumed in full only if that was asked for and what is left cannot buy one more unit
        if (consumeAll && input - costOf(isToken1, level, bought) < costOf(isToken1, level, 1)) {
            assertEq(paid, input, "consumes the whole input");
        } else {
            assertEq(paid, costOf(isToken1, level, bought), "pays only for the fill otherwise");
        }

        PoolBalanceUpdate exit = alice.set(t0, t1, 0, createSetParameters(isToken1, level, 0));
        assertLe(uint256(-int256(isToken1 ? exit.delta0() : exit.delta1())), paid);
        assertEq(uint256(-int256(isToken1 ? exit.delta1() : exit.delta0())), size - bought);
    }
}
