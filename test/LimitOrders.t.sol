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
        update = taker.take(t0, t1, createTakeParameters(amount, isToken1, startLevel, limitLevel));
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

    function test_exactInput_consumesWholeInput() public {
        ask(alice, 0, 250, 100e18);

        // 41 token1 buys floor(41 / price) token0 and the whole input is consumed
        uint256 bought = FixedPointMathLib.fullMulDiv(41e18, Q128, price(false, 250));
        assertUpdate(take(41e18, true, 250, 250), -int256(bought), 41e18);
        assertLe(costOf(false, 250, bought), 41e18);
        // the input not needed for the fill is less than the price of one more unit
        assertLt(41e18 - costOf(false, 250, bought), 2);
    }

    function test_exactInput_dustIsKeptWhenOneUnitCostsMoreThanTheInput() public {
        // at level 880000 one unit of token0 costs about 1.6e38 token1
        ask(alice, 0, 880000, 10);
        uint256 unit = costOf(false, 880000, 1);

        // an input below the price of one unit buys nothing and is consumed
        assertUpdate(take(int128(int256(unit - 1)), true, 880000, 880000), 0, int256(unit - 1));
        assertEq(head(false, 880000).remaining(), 10);

        // an input just above it buys one unit and is consumed in full
        assertUpdate(take(int128(int256(unit + 5)), true, 880000, 880000), -1, int256(unit + 5));
        assertEq(head(false, 880000).remaining(), 9);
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

    function test_makerCannotJoinTheHeadWhileACohortIsQueued() public {
        // 1 wei is filled, bob queues, and then alice's partial cancel absorbs the 1 wei fill, which leaves the
        // head with remaining == total again
        ask(alice, 0, 0, 100e18);
        take(-1, false, 0, 0);
        ask(bob, 0, 0, 100e18);
        ask(alice, 0, 0, 40e18);

        assertEq(head(false, 0).total(), head(false, 0).remaining());
        assertTrue(head(false, 0).hasQueued());

        // carol must not jump ahead of bob
        ask(carol, 0, 0, 100e18);
        assertEq(limitOrders.orderState(address(carol), 0, t0, t1, false).cohort(), 1);
        assertEq(queued(false, 0), 200e18);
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
        // the cohort keeps the dust, so the remainder can exceed the request by 1
        assertEq(head(false, 0).total(), 12);
        assertEq(head(false, 0).remaining(), 9);
        assertEq(unfilled(alice, 0, false), 3);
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

        PoolBalanceUpdate update = taker.take(NATIVE_TOKEN_ADDRESS, t1, createTakeParameters(-1 ether, false, 0, 0));
        assertUpdate(update, -1 ether, 1 ether);

        update = alice.set(NATIVE_TOKEN_ADDRESS, t1, 0, createSetParameters(false, 0, 0));
        assertUpdate(update, -1 ether, -1 ether);
        assertEq(address(alice).balance, balanceBefore - 1 ether);
    }

    // ---------------------------------------------------------------- logs

    function test_logs() public {
        SetParameters params = createSetParameters(false, 3, 100e18);
        vm.recordLogs();
        alice.set(t0, t1, bytes32(uint256(42)), params);
        bytes memory data = _onlyBookLog();
        assertEq(data, abi.encodePacked(address(alice), t0, t1, bytes32(uint256(42)), params));
        assertEq(data.length, 124);

        TakeParameters takeParams = createTakeParameters(-40e18, false, 0, 5);
        vm.recordLogs();
        PoolBalanceUpdate update = taker.take(t0, t1, takeParams);
        data = _onlyBookLog();
        assertEq(data, abi.encodePacked(t0, t1, takeParams, update));
        assertEq(data.length, 104);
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
        bytes32 params = TakeParameters.unwrap(createTakeParameters(1, false, 0, 0));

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

    function test_revert_cohortOverflow_takeExhaustingTheLastCohort() public {
        ask(alice, 0, 0, 10e18);
        _setCohort(false, 0, MAX_COHORT);

        // the last cohort can be filled but not exhausted
        take(-9e18, false, 0, 0);
        vm.expectRevert(ILimitOrders.CohortOverflow.selector);
        take(-1e18, false, 0, 0);

        // and its makers can still cancel
        assertUpdate(ask(alice, 0, 0, 0), -1e18, -9e18);
        assertEq(head(false, 0).cohort(), MAX_COHORT);
    }

    function test_revert_cohortOverflow_takeExhaustingTwoCohorts() public {
        ask(alice, 0, 0, 10e18);
        _setCohort(false, 0, MAX_COHORT - 1);
        take(-1e18, false, 0, 0);
        ask(bob, 0, 0, 10e18);
        assertEq(limitOrders.orderState(address(bob), 0, t0, t1, false).cohort(), MAX_COHORT);

        // exhausting both cohorts would need a cohort number past the maximum
        vm.expectRevert(ILimitOrders.CohortOverflow.selector);
        take(-19e18, false, 0, 0);

        // exhausting only the first promotes the last cohort
        take(-10e18, false, 0, 0);
        assertEq(head(false, 0).cohort(), MAX_COHORT);
        assertEq(head(false, 0).remaining(), 9e18);
    }

    function test_revert_cohortOverflow_queueingBehindTheLastCohort() public {
        ask(alice, 0, 0, 10e18);
        _setCohort(false, 0, MAX_COHORT);
        take(-1e18, false, 0, 0);

        // a cohort queued behind the last one could never be promoted
        vm.expectRevert(ILimitOrders.CohortOverflow.selector);
        ask(bob, 0, 0, 10e18);

        // alice can leave, and the level keeps the last number because nothing refers to it any more
        assertUpdate(ask(alice, 0, 0, 0), -9e18, -1e18);
        assertEq(LevelHead.unwrap(head(false, 0)), LevelHead.unwrap(createLevelHead(uint32(MAX_COHORT), false, 0, 0)));
        assertFalse(isLive(false, 0));

        // so the level stays usable: makers join the last cohort and leave it
        ask(bob, 0, 0, 10e18);
        assertEq(limitOrders.orderState(address(bob), 0, t0, t1, false).cohort(), MAX_COHORT);
        take(-4e18, false, 0, 0);
        assertUpdate(ask(bob, 0, 0, 0), -6e18, -4e18);
        assertEq(head(false, 0).cohort(), MAX_COHORT);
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
        vm.store(address(limitOrders), StorageSlot.unwrap(orderSlot), order | bytes32(cohort << 136));
    }

    function test_revert_amountOverflow_take() public {
        // at the highest level one unit of token0 costs more than an int128 holds
        ask(alice, 0, MAX_LEVEL, 10);
        assertGt(costOf(false, MAX_LEVEL, 1), uint256(uint128(type(int128).max)));

        vm.expectRevert(ILimitOrders.AmountOverflow.selector);
        take(-1, false, MAX_LEVEL, MAX_LEVEL);

        // an exact input cannot afford a unit there, so it buys nothing rather than reverting
        assertUpdate(take(type(int128).max, true, MAX_LEVEL, MAX_LEVEL), 0, type(int128).max);

        // the maker can always cancel
        assertUpdate(ask(alice, 0, MAX_LEVEL, 0), -10, 0);
    }

    function test_take_largestExactOutput() public {
        ask(alice, 0, MIN_LEVEL, type(uint112).max);
        // the whole level costs one unit at the lowest price
        assertUpdate(take(type(int128).min, false, MIN_LEVEL, MIN_LEVEL), -int256(uint256(type(uint112).max)), 1);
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
        // none of which is refunded and 498 of which counts as filled
        assertUpdate(ask(alice, 0, 0, 1), 0, -498);
        assertEq(unfilled(alice, 0, false), 1);
        PoolBalanceUpdate rest = ask(alice, 0, 0, 0);

        // receipts are negative deltas, so the slices together receive no more than the single cancellation
        assertGe(int256(rest.delta0()), int256(atOnce.delta0()));
        assertGe(int256(rest.delta1()) - 498, int256(atOnce.delta1()));
        assertUpdate(atOnce, -1, -998);
        assertUpdate(rest, -1, -499);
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
    function test_exactInputConservation(uint112 size, uint128 input, int24 level, bool isToken1) public {
        level = int24(bound(level, MIN_LEVEL, MAX_LEVEL));
        size = uint112(bound(size, 1, type(uint112).max));
        input = uint128(bound(input, 1, uint128(type(int128).max)));
        uint256 priceX128 = price(isToken1, level);

        alice.set(t0, t1, 0, createSetParameters(isToken1, level, size));

        // an exact input of the buy token of the side
        PoolBalanceUpdate taken = take(int128(input), !isToken1, level, level);
        uint256 paid = uint256(int256(isToken1 ? taken.delta0() : taken.delta1()));
        uint256 bought = uint256(-int256(isToken1 ? taken.delta1() : taken.delta0()));

        uint256 affordable = FixedPointMathLib.fullMulDiv(input, Q128, priceX128);
        assertEq(bought, FixedPointMathLib.min(affordable, size), "buys all it can afford");
        assertLe(paid, input, "never pays more than the input");
        assertGe(paid, costOf(isToken1, level, bought), "never pays less than the fill costs");
        // the input is consumed in full unless the level ran out with enough left to buy more
        if (affordable <= size || input - costOf(isToken1, level, bought) < costOf(isToken1, level, 1)) {
            assertEq(paid, input, "consumes the whole input");
        } else {
            assertEq(paid, costOf(isToken1, level, bought), "pays only for the fill when the window runs out");
        }

        PoolBalanceUpdate exit = alice.set(t0, t1, 0, createSetParameters(isToken1, level, 0));
        assertLe(uint256(-int256(isToken1 ? exit.delta0() : exit.delta1())), paid);
        assertEq(uint256(-int256(isToken1 ? exit.delta1() : exit.delta0())), size - bought);
    }
}
