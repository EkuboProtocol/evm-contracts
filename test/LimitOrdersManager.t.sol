// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {BaseLimitOrdersTest} from "./LimitOrders.t.sol";
import {LimitOrdersManager} from "../src/LimitOrdersManager.sol";
import {ILimitOrdersManager} from "../src/interfaces/ILimitOrdersManager.sol";
import {BaseNonfungibleToken} from "../src/base/BaseNonfungibleToken.sol";
import {LimitOrdersLib} from "../src/libraries/LimitOrdersLib.sol";
import {NATIVE_TOKEN_ADDRESS} from "../src/math/constants.sol";
import {SetParameters, createSetParameters} from "../src/types/setParameters.sol";
import {createTakeParameters} from "../src/types/takeParameters.sol";
import {LimitOrderState} from "../src/types/limitOrderState.sol";

contract LimitOrdersManagerTest is BaseLimitOrdersTest {
    using LimitOrdersLib for *;

    LimitOrdersManager manager;
    address recipient = makeAddr("recipient");

    function setUp() public override {
        BaseLimitOrdersTest.setUp();
        manager = new LimitOrdersManager(core, limitOrders, owner);
        token0.approve(address(manager), type(uint256).max);
        token1.approve(address(manager), type(uint256).max);
    }

    function coolAllContracts() internal override {
        BaseLimitOrdersTest.coolAllContracts();
        vm.cool(address(manager));
    }

    function test_mintAndSet_placesAnOrderOwnedByTheManager() public {
        uint256 balanceBefore = token0.balanceOf(address(this));
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(false, 5, 100e18));

        assertEq(manager.ownerOf(id), address(this));
        assertEq(token0.balanceOf(address(this)), balanceBefore - 100e18);

        LimitOrderState state = limitOrders.orderState(address(manager), bytes32(id), t0, t1, false);
        assertEq(state.level(), 5);
        assertEq(state.size(), 100e18);

        (int24 level, uint112 unfilled, uint256 proceeds) = manager.getOrderInfo(id, t0, t1, false);
        assertEq(level, 5);
        assertEq(unfilled, 100e18);
        assertEq(proceeds, 0);
    }

    function test_set_movesResizesAndCancels() public {
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(false, 5, 100e18));
        take(-40e18, false, 5, 5);

        // move to another level with a larger size: 60 refunded, 100 * price proceeds paid, 150 deposited
        uint256 earned = proceedsOf(false, 5, 40e18);
        uint256 balance0Before = token0.balanceOf(address(this));
        (int128 delta0, int128 delta1) = manager.set(id, t0, t1, createSetParameters(false, 8, 150e18), recipient);
        assertEq(delta0, 90e18);
        assertEq(delta1, -int256(earned));
        assertEq(token0.balanceOf(address(this)), balance0Before - 90e18);
        assertEq(token1.balanceOf(recipient), earned);

        // reduce in place: the refund goes to the recipient
        (delta0, delta1) = manager.set(id, t0, t1, createSetParameters(false, 8, 50e18), recipient);
        assertEq(delta0, -100e18);
        assertEq(delta1, 0);
        assertEq(token0.balanceOf(recipient), 100e18);

        // the overload without a recipient pays the caller
        balance0Before = token0.balanceOf(address(this));
        (delta0, delta1) = manager.set(id, t0, t1, createSetParameters(false, 8, 0));
        assertEq(delta0, -50e18);
        assertEq(token0.balanceOf(address(this)), balance0Before + 50e18);
    }

    function test_cancel() public {
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(true, -5, 100e18));
        take(-40e18, true, -5, -5);

        (uint128 refund, uint128 proceeds) = manager.cancel(id, t0, t1, true, recipient);
        assertEq(refund, 60e18);
        assertEq(proceeds, proceedsOf(true, -5, 40e18));
        assertEq(token1.balanceOf(recipient), 60e18);
        assertEq(token0.balanceOf(recipient), proceeds);

        (, uint112 unfilled,) = manager.getOrderInfo(id, t0, t1, true);
        assertEq(unfilled, 0);
    }

    function test_collect_paysProceedsAndKeepsTheRestResting() public {
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(false, 0, 100e18));
        take(-40e18, false, 0, 0);

        uint256 balance0Before = token0.balanceOf(address(this));
        uint128 proceeds = manager.collect(id, t0, t1, false, recipient);
        assertEq(proceeds, 40e18);
        assertEq(token1.balanceOf(recipient), 40e18);
        // the unfilled size never left the book
        assertEq(token0.balanceOf(address(this)), balance0Before);

        (int24 level, uint112 unfilled, uint256 remainingProceeds) = manager.getOrderInfo(id, t0, t1, false);
        assertEq(level, 0);
        assertEq(unfilled, 60e18);
        assertEq(remainingProceeds, 0);
    }

    function test_collect_ofAFullyFilledOrderClearsIt() public {
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(false, 0, 100e18));
        take(-100e18, false, 0, 0);

        assertEq(manager.collect(id, t0, t1, false, recipient), 100e18);
        assertEq(
            LimitOrderState.unwrap(limitOrders.orderState(address(manager), bytes32(id), t0, t1, false)), bytes32(0)
        );
    }

    function test_collect_ofABidPaysToken0AndKeepsItsLevel() public {
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(true, -5, 100e18));
        take(-40e18, true, -5, -5);

        uint256 earned = proceedsOf(true, -5, 40e18);
        uint256 balance1Before = token1.balanceOf(address(this));
        assertEq(manager.collect(id, t0, t1, true, recipient), earned);
        assertEq(token0.balanceOf(recipient), earned);
        assertEq(token1.balanceOf(recipient), 0);
        assertEq(token1.balanceOf(address(this)), balance1Before);

        // the unfilled size rests again at the level it was placed at
        (int24 level, uint112 unfilled, uint256 remainingProceeds) = manager.getOrderInfo(id, t0, t1, true);
        assertEq(level, -5);
        assertEq(unfilled, 60e18);
        assertEq(remainingProceeds, 0);
    }

    function test_collect_withNothingToCollectKeepsThePlace() public {
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(false, 0, 100e18));
        bytes32 before = LimitOrderState.unwrap(limitOrders.orderState(address(manager), bytes32(id), t0, t1, false));

        vm.record();
        assertEq(manager.collect(id, t0, t1, false, recipient), 0);
        (, bytes32[] memory writes) = vm.accesses(address(limitOrders));
        assertEq(writes.length, 0);
        assertEq(LimitOrderState.unwrap(limitOrders.orderState(address(manager), bytes32(id), t0, t1, false)), before);
    }

    function test_oneNftHoldsAnOrderPerSideAndBook() public {
        uint256 id = manager.mint();
        manager.set(id, t0, t1, createSetParameters(false, 5, 1e18));
        manager.set(id, t0, t1, createSetParameters(true, -5, 2e18));

        (, uint112 askSize,) = manager.getOrderInfo(id, t0, t1, false);
        (, uint112 bidSize,) = manager.getOrderInfo(id, t0, t1, true);
        assertEq(askSize, 1e18);
        assertEq(bidSize, 2e18);
    }

    function test_setMany_netsAcrossOrders() public {
        uint256 a = manager.mint(bytes32(uint256(1)));
        uint256 b = manager.mint(bytes32(uint256(2)));

        uint256[] memory ids = new uint256[](2);
        ids[0] = a;
        ids[1] = b;
        SetParameters[] memory params = new SetParameters[](2);
        params[0] = createSetParameters(false, 5, 10e18);
        params[1] = createSetParameters(true, -5, 20e18);

        (int128 delta0, int128 delta1) = manager.setMany(ids, t0, t1, params, recipient);
        assertEq(delta0, 10e18);
        assertEq(delta1, 20e18);

        // moving one and cancelling the other settles only the net
        params[0] = createSetParameters(false, 6, 10e18);
        params[1] = createSetParameters(true, -5, 0);
        (delta0, delta1) = manager.setMany(ids, t0, t1, params, recipient);
        assertEq(delta0, 0);
        assertEq(delta1, -20e18);
        assertEq(token1.balanceOf(recipient), 20e18);
    }

    function test_setMany_revertsOnMismatchedOrEmptyArrays() public {
        uint256[] memory ids = new uint256[](1);
        ids[0] = manager.mint();

        vm.expectRevert(ILimitOrdersManager.InvalidBatch.selector);
        manager.setMany(ids, t0, t1, new SetParameters[](2), recipient);

        vm.expectRevert(ILimitOrdersManager.InvalidBatch.selector);
        manager.setMany(new uint256[](0), t0, t1, new SetParameters[](0), recipient);
    }

    function test_setMany_checksEveryId() public {
        uint256 own = manager.mintAndSet(t0, t1, createSetParameters(false, 5, 1e18));
        uint256 other = manager.mintAndSet(t0, t1, createSetParameters(false, 5, 2e18));
        manager.transferFrom(address(this), recipient, other);

        // owning the first order of a batch does not authorize the others
        uint256[] memory ids = new uint256[](2);
        ids[0] = own;
        ids[1] = other;
        SetParameters[] memory params = new SetParameters[](2);
        params[0] = createSetParameters(false, 5, 0);
        params[1] = createSetParameters(false, 5, 0);
        vm.expectRevert(
            abi.encodeWithSelector(BaseNonfungibleToken.NotUnauthorizedForToken.selector, address(this), other)
        );
        manager.setMany(ids, t0, t1, params, address(this));

        (, uint112 unfilled,) = manager.getOrderInfo(other, t0, t1, false);
        assertEq(unfilled, 2e18);
    }

    function test_onlyTheOwnerOrApprovedCanActOnAnOrder(address stranger) public {
        // the zero address passes as the approved address of a token nobody is approved for, but never sends a call,
        // and a withdrawal to Core, which holds the tokens, does not change its balance
        vm.assume(stranger != address(this) && stranger != address(0) && stranger != address(core));
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(false, 5, 100e18));
        SetParameters cancelParams = createSetParameters(false, 5, 0);

        vm.startPrank(stranger);
        vm.expectRevert(abi.encodeWithSelector(BaseNonfungibleToken.NotUnauthorizedForToken.selector, stranger, id));
        manager.set(id, t0, t1, cancelParams, stranger);

        vm.expectRevert(abi.encodeWithSelector(BaseNonfungibleToken.NotUnauthorizedForToken.selector, stranger, id));
        manager.set(id, t0, t1, cancelParams);

        vm.expectRevert(abi.encodeWithSelector(BaseNonfungibleToken.NotUnauthorizedForToken.selector, stranger, id));
        manager.cancel(id, t0, t1, false, stranger);

        vm.expectRevert(abi.encodeWithSelector(BaseNonfungibleToken.NotUnauthorizedForToken.selector, stranger, id));
        manager.collect(id, t0, t1, false, stranger);

        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        SetParameters[] memory params = new SetParameters[](1);
        params[0] = cancelParams;
        vm.expectRevert(abi.encodeWithSelector(BaseNonfungibleToken.NotUnauthorizedForToken.selector, stranger, id));
        manager.setMany(ids, t0, t1, params, stranger);
        vm.stopPrank();

        // an approved operator can
        manager.approve(stranger, id);
        // the fuzzer also tries addresses that already hold tokens
        uint256 balanceBefore = token0.balanceOf(stranger);
        vm.prank(stranger);
        (uint128 refund,) = manager.cancel(id, t0, t1, false, stranger);
        assertEq(refund, 100e18);
        assertEq(token0.balanceOf(stranger) - balanceBefore, 100e18);
    }

    function test_transferringTheNftTransfersTheOrder() public {
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(false, 5, 100e18));
        manager.transferFrom(address(this), recipient, id);

        vm.expectRevert(
            abi.encodeWithSelector(BaseNonfungibleToken.NotUnauthorizedForToken.selector, address(this), id)
        );
        manager.cancel(id, t0, t1, false, address(this));

        vm.prank(recipient);
        (uint128 refund,) = manager.cancel(id, t0, t1, false, recipient);
        assertEq(refund, 100e18);
    }

    function test_nativeTokenOrders() public {
        // the native token is paid from msg.value and refunded like any token
        uint256 id = manager.mint();
        manager.set{value: 2 ether}(id, NATIVE_TOKEN_ADDRESS, t1, createSetParameters(false, 0, 2 ether));
        assertEq(address(manager).balance, 0);

        taker.take(NATIVE_TOKEN_ADDRESS, t1, createTakeParameters(-0.5 ether, false, 0, 0, false));

        (uint128 refund, uint128 proceeds) = manager.cancel(id, NATIVE_TOKEN_ADDRESS, t1, false, recipient);
        assertEq(refund, 1.5 ether);
        assertEq(proceeds, 0.5 ether);
        assertEq(recipient.balance, 1.5 ether);
        assertEq(token1.balanceOf(recipient), 0.5 ether);
    }

    function test_nativeTokenOrders_excessValueCanBeRefundedInTheSameMulticall() public {
        uint256 id = manager.mint();
        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeWithSignature(
            "set(uint256,address,address,bytes32,address)",
            id,
            NATIVE_TOKEN_ADDRESS,
            t1,
            createSetParameters(false, 0, 1 ether),
            address(this)
        );
        calls[1] = abi.encodeWithSelector(manager.refundNativeToken.selector);

        uint256 balanceBefore = address(this).balance;
        manager.multicall{value: 3 ether}(calls);
        assertEq(address(this).balance, balanceBefore - 1 ether);
        assertEq(address(manager).balance, 0);
    }

    /// @dev Runs in isolation mode so that every call is its own transaction, priced as it is onchain
    /// forge-config: default.isolate = true
    function test_gas_manager() public {
        uint256 id = manager.mintAndSet(t0, t1, createSetParameters(false, 5, 100e18));
        vm.snapshotGasLastCall("mintAndSet (first order of a book)");

        manager.mintAndSet(t0, t1, createSetParameters(false, 5, 100e18));
        vm.snapshotGasLastCall("mintAndSet (second order at a level)");

        manager.set(id, t0, t1, createSetParameters(false, 6, 100e18));
        vm.snapshotGasLastCall("set (move to a new level, same size)");

        take(-40e18, false, 5, 6);

        manager.collect(id, t0, t1, false, address(this));
        vm.snapshotGasLastCall("collect (partly filled order)");

        manager.cancel(id, t0, t1, false, address(this));
        vm.snapshotGasLastCall("cancel");
    }
}
