// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Test} from "forge-std/Test.sol";
import {TakeParameters, createTakeParameters} from "../../src/types/takeParameters.sol";

contract TakeParametersTest is Test {
    /// @dev Bits 127..49 are reserved and ignored, so only the defined fields round trip
    bytes32 constant FIELDS_MASK = 0xffffffffffffffffffffffffffffffff00000000000000000001ffffffffffff;

    function test_conversionToAndFrom(TakeParameters params) public pure {
        assertEq(
            TakeParameters.unwrap(
                createTakeParameters({
                    _amount: params.amount(),
                    _isToken1: params.isToken1(),
                    _startLevel: params.startLevel(),
                    _limitLevel: params.limitLevel()
                })
            ),
            TakeParameters.unwrap(params) & FIELDS_MASK
        );
    }

    function test_conversionFromAndTo(int128 amount, bool isToken1, int24 startLevel, int24 limitLevel) public pure {
        TakeParameters params = createTakeParameters({
            _amount: amount, _isToken1: isToken1, _startLevel: startLevel, _limitLevel: limitLevel
        });
        assertEq(params.amount(), amount);
        assertEq(params.isToken1(), isToken1);
        assertEq(params.startLevel(), startLevel);
        assertEq(params.limitLevel(), limitLevel);
        assertEq(params.isExactOut(), amount < 0);
        assertEq(params.isPriceIncreasing(), (amount < 0) != isToken1);

        (int128 a, bool t, int24 start, int24 limit) = params.parse();
        assertEq(a, amount);
        assertEq(t, isToken1);
        assertEq(start, startLevel);
        assertEq(limit, limitLevel);
    }

    function test_conversionFromAndToDirtyBits(
        bytes32 amountDirty,
        bytes32 isToken1Dirty,
        bytes32 startLevelDirty,
        bytes32 limitLevelDirty
    ) public pure {
        int128 amount;
        bool isToken1;
        int24 startLevel;
        int24 limitLevel;

        assembly ("memory-safe") {
            amount := amountDirty
            isToken1 := isToken1Dirty
            startLevel := startLevelDirty
            limitLevel := limitLevelDirty
        }

        TakeParameters params = createTakeParameters({
            _amount: amount, _isToken1: isToken1, _startLevel: startLevel, _limitLevel: limitLevel
        });
        assertEq(params.amount(), int128(uint128(uint256(amountDirty))), "amount");
        assertEq(params.isToken1(), isToken1Dirty != bytes32(0), "isToken1");
        assertEq(params.startLevel(), int24(uint24(uint256(startLevelDirty))), "startLevel");
        assertEq(params.limitLevel(), int24(uint24(uint256(limitLevelDirty))), "limitLevel");
        // no field leaks into the reserved bits
        assertEq(TakeParameters.unwrap(params) & ~FIELDS_MASK, bytes32(0), "reserved");
    }

    function test_reservedBitsAreIgnored(TakeParameters params, uint256 dirt) public pure {
        TakeParameters dirty = TakeParameters.wrap(TakeParameters.unwrap(params) | (bytes32(dirt) & ~FIELDS_MASK));
        assertEq(dirty.amount(), params.amount());
        assertEq(dirty.isToken1(), params.isToken1());
        assertEq(dirty.startLevel(), params.startLevel());
        assertEq(dirty.limitLevel(), params.limitLevel());
        assertEq(dirty.isExactOut(), params.isExactOut());
        assertEq(dirty.isPriceIncreasing(), params.isPriceIncreasing());
    }

    function test_layout() public pure {
        TakeParameters params = createTakeParameters({_amount: -2, _isToken1: true, _startLevel: -3, _limitLevel: 5});
        assertEq(
            TakeParameters.unwrap(params),
            bytes32(uint256(0xfffffffffffffffffffffffffffffffe00000000000000000001fffffd000005))
        );
    }
}
