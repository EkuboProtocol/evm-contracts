// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Test} from "forge-std/Test.sol";
import {LevelHead, createLevelHead, MAX_COHORT} from "../../src/types/levelHead.sol";

contract LevelHeadTest is Test {
    function test_conversionToAndFrom(LevelHead head) public pure {
        assertEq(
            LevelHead.unwrap(
                createLevelHead({
                    _cohort: head.cohort(),
                    _hasQueued: head.hasQueued(),
                    _total: head.total(),
                    _remaining: head.remaining()
                })
            ),
            LevelHead.unwrap(head)
        );
    }

    function test_conversionFromAndTo(uint32 cohort, bool hasQueued, uint112 total, uint112 remaining) public pure {
        cohort = uint32(bound(cohort, 0, MAX_COHORT));
        LevelHead head = createLevelHead({_cohort: cohort, _hasQueued: hasQueued, _total: total, _remaining: remaining});
        assertEq(head.cohort(), cohort);
        assertEq(head.hasQueued(), hasQueued);
        assertEq(head.total(), total);
        assertEq(head.remaining(), remaining);

        (uint32 c, bool q, uint112 t, uint112 r) = head.parse();
        assertEq(c, cohort);
        assertEq(q, hasQueued);
        assertEq(t, total);
        assertEq(r, remaining);
    }

    function test_conversionFromAndToDirtyBits(
        bytes32 cohortDirty,
        bytes32 hasQueuedDirty,
        bytes32 totalDirty,
        bytes32 remainingDirty
    ) public pure {
        uint32 cohort;
        bool hasQueued;
        uint112 total;
        uint112 remaining;

        assembly ("memory-safe") {
            cohort := cohortDirty
            hasQueued := hasQueuedDirty
            total := totalDirty
            remaining := remainingDirty
        }

        LevelHead head = createLevelHead({_cohort: cohort, _hasQueued: hasQueued, _total: total, _remaining: remaining});
        // the cohort keeps its low 31 bits
        assertEq(head.cohort(), uint32(uint256(cohortDirty) & MAX_COHORT), "cohort");
        assertEq(head.hasQueued(), hasQueuedDirty != bytes32(0), "hasQueued");
        assertEq(head.total(), uint112(uint256(totalDirty)), "total");
        assertEq(head.remaining(), uint112(uint256(remainingDirty)), "remaining");
    }

    function test_layout() public pure {
        LevelHead head = createLevelHead({_cohort: 3, _hasQueued: true, _total: 5, _remaining: 2});
        assertEq(LevelHead.unwrap(head), bytes32(uint256((3 << 225) | (1 << 224) | (5 << 112) | 2)));
        assertEq(MAX_COHORT, type(uint32).max >> 1);
    }
}
