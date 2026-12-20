// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Test} from "forge-std/Test.sol";
import {LimitOrderState, createLimitOrderState} from "../../src/types/limitOrderState.sol";
import {SetParameters, createSetParameters} from "../../src/types/setParameters.sol";

contract LimitOrderStateTest is Test {
    /// @dev Bits 255..168 are reserved and never set by the constructor
    bytes32 constant FIELDS_MASK = bytes32(uint256((1 << 168) - 1));

    function test_conversionToAndFrom(LimitOrderState state) public pure {
        assertEq(
            LimitOrderState.unwrap(
                createLimitOrderState({_cohort: state.cohort(), _level: state.level(), _size: state.size()})
            ),
            LimitOrderState.unwrap(state) & FIELDS_MASK
        );
    }

    function test_conversionFromAndTo(uint32 cohort, int24 level, uint112 size) public pure {
        LimitOrderState state = createLimitOrderState({_cohort: cohort, _level: level, _size: size});
        assertEq(state.cohort(), cohort);
        assertEq(state.level(), level);
        assertEq(state.size(), size);

        (uint32 c, int24 l, uint112 s) = state.parse();
        assertEq(c, cohort);
        assertEq(l, level);
        assertEq(s, size);
    }

    function test_conversionFromAndToDirtyBits(bytes32 cohortDirty, bytes32 levelDirty, bytes32 sizeDirty) public pure {
        uint32 cohort;
        int24 level;
        uint112 size;

        assembly ("memory-safe") {
            cohort := cohortDirty
            level := levelDirty
            size := sizeDirty
        }

        LimitOrderState state = createLimitOrderState({_cohort: cohort, _level: level, _size: size});
        assertEq(state.cohort(), uint32(uint256(cohortDirty)), "cohort");
        assertEq(state.level(), int24(uint24(uint256(levelDirty))), "level");
        assertEq(state.size(), uint112(uint256(sizeDirty)), "size");
        assertEq(LimitOrderState.unwrap(state) & ~FIELDS_MASK, bytes32(0), "reserved");
    }

    /// @dev The level and size of an order are laid out as in the parameters that place it
    function test_sharesLayoutWithSetParameters(bool isToken1, int24 level, uint112 size) public pure {
        SetParameters params = createSetParameters({_isToken1: isToken1, _level: level, _size: size});
        LimitOrderState state = createLimitOrderState({_cohort: 0, _level: level, _size: size});
        assertEq(LimitOrderState.unwrap(state), SetParameters.unwrap(params) & bytes32(uint256((1 << 136) - 1)));
    }

    function test_layout() public pure {
        LimitOrderState state = createLimitOrderState({_cohort: 9, _level: -1, _size: 4});
        assertEq(LimitOrderState.unwrap(state), bytes32(uint256((9 << 136) | (0xffffff << 112) | 4)));
    }
}
