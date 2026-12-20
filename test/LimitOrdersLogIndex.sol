// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {PoolBalanceUpdate} from "../src/types/poolBalanceUpdate.sol";
import {TakeParameters} from "../src/types/takeParameters.sol";
import {SetParameters} from "../src/types/setParameters.sol";
import {SetResult} from "../src/types/setResult.sol";

/// @notice Rebuilds one book from the logs of the LimitOrders contract alone, the way an indexer does
/// @dev It keeps only the size takers can fill at each level and the book's balances, and it knows nothing of
///      cohorts, orders, rounding or prices. A set operation is two additions. A take is a walk over the live
///      levels of its window in price order that uses up the amount the takers received. Every subtraction is
///      checked, so a log that takes more than the index holds fails the test that feeds it.
contract LimitOrdersLogIndex {
    mapping(bool isToken1 => mapping(int24 level => uint256)) public depth;

    int24[] public levels;
    mapping(int24 level => bool) known;

    /// @dev The sum of every logged update: what the book holds of each token
    int256 public balance0;
    int256 public balance1;

    function applyLog(address token0, address token1, bytes memory data) external {
        // a take logs 104 bytes, a batch of n operations 92 + 96 * n
        if (data.length == 104) {
            _applyTake(token0, token1, data);
        } else {
            require(data.length >= 188 && (data.length - 92) % 96 == 0, "index: log length");
            _applySetBatch(token0, token1, data);
        }
    }

    function _word(bytes memory data, uint256 offset) private pure returns (bytes32 word) {
        assembly ("memory-safe") {
            word := mload(add(add(data, 32), offset))
        }
    }

    function _address(bytes memory data, uint256 offset) private pure returns (address a) {
        a = address(uint160(uint256(_word(data, offset)) >> 96));
    }

    function _applyUpdate(PoolBalanceUpdate update) private {
        balance0 += update.delta0();
        balance1 += update.delta1();
    }

    function _applySetBatch(address token0, address token1, bytes memory data) private {
        require(_address(data, 20) == token0 && _address(data, 40) == token1, "index: tokens");

        for (uint256 offset = 60; offset < data.length - 32; offset += 96) {
            SetParameters params = SetParameters.wrap(_word(data, offset + 32));
            SetResult result = SetResult.wrap(_word(data, offset + 64));
            // the logged words carry nothing but their fields
            require(uint256(SetParameters.unwrap(params)) >> 137 == 0, "index: dirty parameters");
            require(uint256(SetResult.unwrap(result)) >> 249 == 0, "index: dirty result");

            bool isToken1 = params.isToken1();
            depth[isToken1][result.previousLevel()] -= result.removed();
            if (result.placed()) {
                depth[isToken1][params.level()] += params.size();
                if (!known[params.level()]) {
                    known[params.level()] = true;
                    levels.push(params.level());
                }
            }
        }

        _applyUpdate(PoolBalanceUpdate.wrap(_word(data, data.length - 32)));
    }

    function _applyTake(address token0, address token1, bytes memory data) private {
        require(_address(data, 0) == token0 && _address(data, 20) == token1, "index: tokens");

        TakeParameters params = TakeParameters.wrap(_word(data, 40));
        PoolBalanceUpdate update = PoolBalanceUpdate.wrap(_word(data, 72));
        require((uint256(TakeParameters.unwrap(params)) << 128) >> 178 == 0, "index: dirty parameters");

        bool increasing = params.isPriceIncreasing();
        // asks sell token0 and are taken in increasing order
        bool isToken1 = !increasing;
        // what the takers received of the makers' sell token
        uint256 left = uint256(-int256(isToken1 ? update.delta1() : update.delta0()));

        int24 next = params.startLevel();
        while (left != 0) {
            // the next level of the window in price order that the index holds size at
            bool found;
            int24 best;
            for (uint256 i = 0; i < levels.length; i++) {
                int24 level = levels[i];
                if (depth[isToken1][level] == 0) continue;
                if (increasing
                        ? (level < next || level > params.limitLevel())
                        : (level > next || level < params.limitLevel())) {
                    continue;
                }
                if (!found || (increasing ? level < best : level > best)) (found, best) = (true, level);
            }
            require(found, "index: take filled more than the window holds");

            uint256 fill = depth[isToken1][best] < left ? depth[isToken1][best] : left;
            depth[isToken1][best] -= fill;
            left -= fill;
            // a level is left with size only by the fill that ends the take
            require(left == 0 || depth[isToken1][best] == 0, "index: take skipped size");
            next = best;
        }

        _applyUpdate(update);
    }
}
