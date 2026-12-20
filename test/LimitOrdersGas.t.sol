// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {BaseLimitOrdersTest} from "./LimitOrders.t.sol";
import {LimitOrdersLib} from "../src/libraries/LimitOrdersLib.sol";
import {createSetParameters} from "../src/types/setParameters.sol";

/// @notice Gas of the paths in the cost table of the design
/// @dev Runs in isolation mode, so every call a test makes is its own transaction: all accounts and slots start
///      cold, and each storage write is priced against the value the previous transactions left behind, as it is
///      onchain.
///
///      Every "forward" number is the gas of the Core#forward call alone, measured from inside the lock of a locker
///      that has done nothing else in the transaction. It includes the cold access of the LimitOrders account and
///      excludes refunds. The "transaction" numbers are whole transactions of a minimal locker that pays or
///      withdraws ERC20 tokens, intrinsic gas included and refunds deducted.
/// forge-config: default.isolate = true
contract LimitOrdersGasTest is BaseLimitOrdersTest {
    function _forwardGas(string memory name) private {
        vm.snapshotValue(name, taker.lastForwardGas());
    }

    function _makerForwardGas(string memory name) private {
        vm.snapshotValue(name, alice.lastForwardGas());
    }

    function test_gas_take_oneLevel_partial() public {
        ask(alice, 0, 5, 100e18);

        take(-40e18, false, 5, 5);
        vm.snapshotGasLastCall("take 1 level partly: transaction");
        _forwardGas("take 1 level partly: forward");
    }

    function test_gas_take_oneLevel_exactInput() public {
        ask(alice, 0, 5, 100e18);

        take(40e18, true, 5, 5);
        _forwardGas("take 1 level partly, exact input: forward");
    }

    function test_gas_take_oneLevel_exhausted() public {
        ask(alice, 0, 5, 100e18);
        ask(alice, bytes32(uint256(1)), 6, 100e18);

        take(-100e18, false, 5, 5);
        _forwardGas("take 1 level exhausted: forward");
    }

    function test_gas_take_oneLevel_exhaustedAndPromoted() public {
        ask(alice, 0, 5, 100e18);
        take(-1e18, false, 5, 5);
        ask(bob, 0, 5, 100e18);

        take(-120e18, false, 5, 5);
        _forwardGas("take 1 level, head exhausted and queued cohort promoted: forward");
    }

    /// @dev The cost of each further level exhausted in the same bitmap word
    function test_gas_take_manyLevels() public {
        for (uint256 i = 0; i < 12; i++) {
            ask(alice, bytes32(i), int24(int256(5 + i)), 10e18);
        }

        uint256 snapshot = vm.snapshotState();
        uint256[4] memory counts = [uint256(1), 2, 5, 10];
        uint256[4] memory gasUsed;
        for (uint256 i = 0; i < counts.length; i++) {
            // exhausts `counts[i]` levels and stops, leaving the next level untouched
            take(-int128(int256(counts[i] * 10e18)), false, 5, 30);
            gasUsed[i] = taker.lastForwardGas();
            vm.revertToState(snapshot);
            snapshot = vm.snapshotState();
        }

        vm.snapshotValue("take 2 levels exhausted: forward", gasUsed[1]);
        vm.snapshotValue("take 5 levels exhausted: forward", gasUsed[2]);
        vm.snapshotValue("take 10 levels exhausted: forward", gasUsed[3]);
        vm.snapshotValue("each further level exhausted in the same bitmap word", (gasUsed[3] - gasUsed[0]) / 9);
    }

    /// @dev A start hint that is too early costs one cold read per extra empty bitmap word
    function test_gas_take_emptyBitmapWords() public {
        ask(alice, 0, 5, 100e18);

        uint256 snapshot = vm.snapshotState();
        take(-40e18, false, 0, 5);
        uint256 sameWord = taker.lastForwardGas();
        vm.revertToState(snapshot);

        // levels -2560 through -1 are ten more words, all empty
        take(-40e18, false, -2560, 5);
        vm.snapshotValue("each empty bitmap word before the first live level", (taker.lastForwardGas() - sameWord) / 10);
    }

    function test_gas_requote_betweenExistingLevels() public {
        // other makers rest at both levels, so neither level empties or is created
        ask(bob, 0, 5, 100e18);
        ask(bob, bytes32(uint256(1)), 6, 100e18);
        ask(alice, 0, 5, 100e18);

        ask(alice, 0, 6, 100e18);
        vm.snapshotGasLastCall("re-quote between existing levels, same size: transaction");
        _makerForwardGas("re-quote between existing levels, same size: forward");
    }

    function test_gas_requote_aloneAtBothLevels() public {
        // the old level empties and the new one was used before
        ask(alice, 0, 6, 100e18);
        take(-100e18, false, 6, 6);
        ask(alice, 0, 5, 100e18);

        ask(alice, 0, 6, 100e18);
        _makerForwardGas("re-quote alone at both levels, same size: forward");
    }

    function test_gas_requote_twoQuotesInOneBatch() public {
        ask(bob, 0, 5, 100e18);
        ask(bob, bytes32(uint256(1)), 6, 100e18);
        bid(bob, 0, -5, 100e18);
        bid(bob, bytes32(uint256(1)), -6, 100e18);
        ask(alice, 0, 5, 100e18);
        bid(alice, 0, -5, 100e18);

        bytes memory operations = bytes.concat(
            LimitOrdersLib.encodeOperation(0, createSetParameters(false, 6, 100e18)),
            LimitOrdersLib.encodeOperation(0, createSetParameters(true, -6, 100e18))
        );

        alice.setBatch(t0, t1, operations);
        _makerForwardGas("re-quote a bid and an ask in one batch, same sizes: forward");
    }

    function test_gas_place() public {
        // the first order of a book also initializes the book's saved balances in Core
        ask(alice, 0, 5, 100e18);
        vm.snapshotGasLastCall("place the first order of a book: transaction");
        _makerForwardGas("place the first order of a book: forward");

        ask(alice, bytes32(uint256(1)), 5, 100e18);
        vm.snapshotGasLastCall("place a new order at a live level: transaction");
        _makerForwardGas("place a new order at a live level: forward");

        // a level that never held an order, in a bitmap word that has a live level
        ask(alice, bytes32(uint256(2)), 6, 100e18);
        _makerForwardGas("place a new order at a never-used level: forward");

        // a level that never held an order, in a bitmap word that has no live level
        ask(alice, bytes32(uint256(3)), 600, 100e18);
        _makerForwardGas("place a new order at a never-used level in an empty bitmap word: forward");

        // empty a level and place again: the head word kept its cohort number
        take(-200e18, false, 5, 5);
        ask(alice, 0, 5, 0);
        ask(alice, 0, 5, 100e18);
        _makerForwardGas("place a new order at a used but empty level: forward");
    }

    function test_gas_cancel() public {
        ask(bob, 0, 5, 100e18);
        ask(alice, 0, 5, 100e18);

        ask(alice, 0, 5, 0);
        vm.snapshotGasLastCall("cancel an unfilled order: transaction");
        _makerForwardGas("cancel an unfilled order: forward");
    }

    function test_gas_cancel_partlyFilled() public {
        ask(bob, 0, 5, 100e18);
        ask(alice, 0, 5, 100e18);
        take(-50e18, false, 5, 5);

        ask(alice, 0, 5, 0);
        _makerForwardGas("cancel a partly filled order: forward");
    }

    function test_gas_collect_fullyFilled() public {
        ask(alice, 0, 5, 100e18);
        take(-100e18, false, 5, 5);

        ask(alice, 0, 5, 0);
        _makerForwardGas("collect a fully filled order: forward");
    }

    function test_gas_reduceInPlace() public {
        ask(bob, 0, 5, 100e18);
        ask(alice, 0, 5, 100e18);

        ask(alice, 0, 5, 60e18);
        _makerForwardGas("reduce an order in place: forward");
    }
}
