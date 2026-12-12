// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {FullTest} from "./FullTest.sol";
import {LimitOrdersActor, LimitOrdersHandler} from "./LimitOrdersHandler.sol";
import {LimitOrders} from "../src/LimitOrders.sol";
import {LimitOrdersLib} from "../src/libraries/LimitOrdersLib.sol";
import {PoolBalanceUpdate} from "../src/types/poolBalanceUpdate.sol";
import {createSetParameters} from "../src/types/setParameters.sol";
import {createTakeParameters} from "../src/types/takeParameters.sol";

abstract contract BaseLimitOrdersHandlerTest is FullTest {
    LimitOrders limitOrders;
    LimitOrdersHandler handler;

    function setUp() public virtual override {
        FullTest.setUp();
        limitOrders = new LimitOrders(core);

        LimitOrdersActor[] memory actors = new LimitOrdersActor[](3);
        for (uint256 i = 0; i < actors.length; i++) {
            actors[i] = new LimitOrdersActor(core, limitOrders);
            token0.transfer(address(actors[i]), 1 << 250);
            token1.transfer(address(actors[i]), 1 << 250);
        }

        handler = new LimitOrdersHandler(core, limitOrders, address(token0), address(token1), actors);
    }
}

/// @notice Random maker and taker actions, each compared to the per-order reference model as it happens
contract LimitOrdersInvariantTest is BaseLimitOrdersHandlerTest {
    function setUp() public override {
        BaseLimitOrdersHandlerTest.setUp();

        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = LimitOrdersHandler.set.selector;
        selectors[1] = LimitOrdersHandler.setBatch.selector;
        selectors[2] = LimitOrdersHandler.reduce.selector;
        selectors[3] = LimitOrdersHandler.take.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @dev Levels, orders, bitmaps and saved balances equal the model, which covers everything it owes
    function invariant_contractMatchesTheReferenceModel() public view {
        handler.checkAll();
    }

    /// @dev Every maker can leave whatever happened before, and no level keeps any size
    function invariant_everyoneCanExit() public {
        handler.exitAll();
    }
}

/// @notice The same random walk driven by a fuzzed seed, so that it runs with the fuzz budget too
contract LimitOrdersDifferentialTest is BaseLimitOrdersHandlerTest {
    function testFuzz_differential(uint256 seed, uint8 steps) public {
        uint256 n = bound(steps, 10, 60);
        for (uint256 i = 0; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed)));
            uint256 action = seed % 100;
            uint256 a = uint256(keccak256(abi.encode(seed, 1)));
            uint256 b = uint256(keccak256(abi.encode(seed, 2)));
            uint256 c = uint256(keccak256(abi.encode(seed, 3)));
            if (action < 35) {
                handler.set(a, b, c & 1 == 1, c >> 8, a >> 64);
            } else if (action < 45) {
                handler.setBatch(a, b);
            } else if (action < 60) {
                handler.reduce(a, b, c & 1 == 1, c >> 8);
            } else {
                handler.take(a, b, c & 1 == 1, c & 2 == 2, c >> 8, a >> 64, c & 4 == 4);
            }
        }

        handler.exitAll();
    }

    /// @dev Only sizes and takes of 1 to 5, at a few adjacent levels, where rounding dominates
    function testFuzz_differential_dust(uint256 seed, uint8 steps) public {
        LimitOrdersActor[3] memory actors = [handler.actors(0), handler.actors(1), handler.actors(2)];
        address t0 = address(token0);
        address t1 = address(token1);

        uint256 n = bound(steps, 10, 80);
        for (uint256 i = 0; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed)));
            LimitOrdersActor actor = actors[(seed >> 8) % 3];
            bool isToken1 = (seed >> 16) & 1 == 1;
            int24 level = int24(int256((seed >> 24) % 3)) - 1;
            uint256 amount = 1 + (seed >> 32) % 5;

            if (seed % 100 < 55) {
                handler.dustSet(actor, bytes32((seed >> 40) % 2), isToken1, level, (seed >> 48) % 6);
            } else {
                handler.dustTake(
                    actor,
                    (seed >> 40) & 1 == 1 ? int128(int256(amount)) : -int128(int256(amount)),
                    isToken1,
                    (seed >> 41) & 1 == 1
                );
            }
        }

        handler.exitAll();
    }

    /// @dev From any state, cancelling an order in slices refunds and pays no more than cancelling it at once
    function testFuzz_cancellingInSlicesNeverBeatsCancellingAtOnce(uint256 seed, uint8 steps, uint256 sliceSeed)
        public
    {
        uint256 n = bound(steps, 5, 30);
        for (uint256 i = 0; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed)));
            uint256 a = uint256(keccak256(abi.encode(seed, 1)));
            uint256 b = uint256(keccak256(abi.encode(seed, 2)));
            uint256 c = uint256(keccak256(abi.encode(seed, 3)));
            if (seed % 100 < 50) handler.set(a, b, c & 1 == 1, c >> 8, a >> 64);
            else handler.take(a, b, c & 1 == 1, c & 2 == 2, c >> 8, a >> 64, false);
        }

        uint256 keys = handler.model().orderKeyCount();
        for (uint256 i = 0; i < keys; i++) {
            (address owner, bytes32 salt, bool isToken1) = handler.model().orderKeys(i);
            (int24 level, uint256 unfilled, uint256 proceeds) = handler.model().orderInfo(owner, salt, isToken1);
            if (unfilled == 0 || proceeds > uint256(uint128(type(int128).max))) continue;

            LimitOrdersActor actor = LimitOrdersActor(payable(owner));
            address t0 = address(token0);
            address t1 = address(token1);

            uint256 snapshot = vm.snapshotState();
            PoolBalanceUpdate atOnce = actor.set(t0, t1, salt, createSetParameters(isToken1, level, 0));
            vm.revertToState(snapshot);

            snapshot = vm.snapshotState();
            int256 sliced0;
            int256 sliced1;
            uint256 resting = unfilled;
            while (resting != 0) {
                sliceSeed = uint256(keccak256(abi.encode(sliceSeed)));
                // the last slice cancels the order
                resting = sliceSeed % 4 == 0 ? 0 : sliceSeed % resting;
                PoolBalanceUpdate slice =
                    actor.set(t0, t1, salt, createSetParameters(isToken1, level, uint112(resting)));
                sliced0 += slice.delta0();
                sliced1 += slice.delta1();
                // the remainder never rests more than asked, and at most 1 less
                (, uint112 actual,) = LimitOrdersLib.orderInfo(limitOrders, owner, salt, t0, t1, isToken1);
                assertLe(actual, resting, "rests more than requested");
                assertGe(actual + 1, resting, "rests more than 1 below the request");
                resting = actual;
            }
            vm.revertToState(snapshot);

            // deltas are negative for what the maker receives
            assertGe(sliced0, atOnce.delta0(), "slicing paid out more token0");
            assertGe(sliced1, atOnce.delta1(), "slicing paid out more token1");
        }
    }
}
