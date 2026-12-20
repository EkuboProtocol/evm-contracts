// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Test} from "forge-std/Test.sol";
import {SetParameters, createSetParameters} from "../../src/types/setParameters.sol";

contract SetParametersTest is Test {
    /// @dev Bits 255..137 are reserved and ignored, so only the defined fields round trip
    bytes32 constant FIELDS_MASK = bytes32(uint256((1 << 137) - 1));

    function test_conversionToAndFrom(SetParameters params) public pure {
        assertEq(
            SetParameters.unwrap(
                createSetParameters({_isToken1: params.isToken1(), _level: params.level(), _size: params.size()})
            ),
            SetParameters.unwrap(params) & FIELDS_MASK
        );
    }

    function test_conversionFromAndTo(bool isToken1, int24 level, uint112 size) public pure {
        SetParameters params = createSetParameters({_isToken1: isToken1, _level: level, _size: size});
        assertEq(params.isToken1(), isToken1);
        assertEq(params.level(), level);
        assertEq(params.size(), size);

        (bool t, int24 l, uint112 s) = params.parse();
        assertEq(t, isToken1);
        assertEq(l, level);
        assertEq(s, size);
    }

    function test_conversionFromAndToDirtyBits(bytes32 isToken1Dirty, bytes32 levelDirty, bytes32 sizeDirty)
        public
        pure
    {
        bool isToken1;
        int24 level;
        uint112 size;

        assembly ("memory-safe") {
            isToken1 := isToken1Dirty
            level := levelDirty
            size := sizeDirty
        }

        SetParameters params = createSetParameters({_isToken1: isToken1, _level: level, _size: size});
        assertEq(params.isToken1(), isToken1Dirty != bytes32(0), "isToken1");
        assertEq(params.level(), int24(uint24(uint256(levelDirty))), "level");
        assertEq(params.size(), uint112(uint256(sizeDirty)), "size");
        assertEq(SetParameters.unwrap(params) & ~FIELDS_MASK, bytes32(0), "reserved");
    }

    function test_reservedBitsAreIgnored(SetParameters params, uint256 dirt) public pure {
        SetParameters dirty = SetParameters.wrap(SetParameters.unwrap(params) | (bytes32(dirt) & ~FIELDS_MASK));
        assertEq(dirty.isToken1(), params.isToken1());
        assertEq(dirty.level(), params.level());
        assertEq(dirty.size(), params.size());
    }

    function test_layout() public pure {
        SetParameters params = createSetParameters({_isToken1: true, _level: -2, _size: 7});
        assertEq(SetParameters.unwrap(params), bytes32(uint256((1 << 136) | (0xfffffe << 112) | 7)));
    }
}
