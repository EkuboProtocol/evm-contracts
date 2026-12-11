// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Test} from "forge-std/Test.sol";
import {SetResult, createSetResult} from "../../src/types/setResult.sol";

contract SetResultTest is Test {
    /// @dev Bits 255..249 are reserved, so only the defined fields round trip
    bytes32 constant FIELDS_MASK = 0x01ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff;

    function test_conversionToAndFrom(SetResult result) public pure {
        assertEq(
            SetResult.unwrap(
                createSetResult({
                    _placed: result.placed(),
                    _previousLevel: result.previousLevel(),
                    _removed: result.removed(),
                    _filled: result.filled()
                })
            ),
            SetResult.unwrap(result) & FIELDS_MASK
        );
    }

    function test_conversionFromAndTo(bool placed, int24 previousLevel, uint112 removed, uint112 filled) public pure {
        SetResult result =
            createSetResult({_placed: placed, _previousLevel: previousLevel, _removed: removed, _filled: filled});
        assertEq(result.placed(), placed);
        assertEq(result.previousLevel(), previousLevel);
        assertEq(result.removed(), removed);
        assertEq(result.filled(), filled);

        (bool p, int24 l, uint112 r, uint112 f) = result.parse();
        assertEq(p, placed);
        assertEq(l, previousLevel);
        assertEq(r, removed);
        assertEq(f, filled);
    }

    function test_conversionFromAndToDirtyBits(
        bytes32 placedDirty,
        bytes32 previousLevelDirty,
        bytes32 removedDirty,
        bytes32 filledDirty
    ) public pure {
        bool placed;
        int24 previousLevel;
        uint112 removed;
        uint112 filled;

        assembly ("memory-safe") {
            placed := placedDirty
            previousLevel := previousLevelDirty
            removed := removedDirty
            filled := filledDirty
        }

        SetResult result =
            createSetResult({_placed: placed, _previousLevel: previousLevel, _removed: removed, _filled: filled});
        assertEq(result.placed(), placedDirty != bytes32(0), "placed");
        assertEq(result.previousLevel(), int24(uint24(uint256(previousLevelDirty))), "previousLevel");
        assertEq(result.removed(), uint112(uint256(removedDirty)), "removed");
        assertEq(result.filled(), uint112(uint256(filledDirty)), "filled");
        // no field leaks into the reserved bits
        assertEq(SetResult.unwrap(result) & ~FIELDS_MASK, bytes32(0), "reserved");
    }

    function test_layout() public pure {
        SetResult result = createSetResult({_placed: true, _previousLevel: -3, _removed: 5, _filled: 7});
        assertEq(
            SetResult.unwrap(result),
            bytes32(uint256(0x01fffffd00000000000000000000000000050000000000000000000000000007))
        );
    }
}
