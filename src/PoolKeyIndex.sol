// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {UsesCore} from "./base/UsesCore.sol";
import {CoreLib} from "./libraries/CoreLib.sol";
import {ICore} from "./interfaces/ICore.sol";
import {PoolId} from "./types/poolId.sol";
import {PoolKey} from "./types/poolKey.sol";

/// @title Pool Key Index
/// @notice Optional registry for discovering initialized pool keys by pool id, token, pair, or extension
contract PoolKeyIndex is UsesCore {
    using CoreLib for *;

    /// @notice Registered pool key for a pool id
    mapping(PoolId poolId => PoolKey poolKey) public poolKeyById;

    /// @notice All registered pool ids
    PoolId[] public poolIds;

    /// @notice Registered pool ids that include a token
    mapping(address token => PoolId[] poolIds) public tokenPoolIds;

    /// @notice Registered pool ids that use an extension
    mapping(address extension => PoolId[] poolIds) public extensionPoolIds;

    /// @dev Stored in canonical token order; pair getters accept either order.
    mapping(address token0 => mapping(address token1 => PoolId[] poolIds)) private _pairPoolIds;

    constructor(ICore core) UsesCore(core) {}

    /// @notice Registers an initialized pool key for discovery
    /// @param poolKey The initialized pool key to register
    /// @return inserted True if the pool key was newly inserted, false if it was already registered
    function register(PoolKey memory poolKey) public returns (bool inserted) {
        PoolId poolId = poolKey.toPoolId();

        // Only initialized pools are ever stored and Core never clears a pool's state, so a key that is already
        // registered needs no second read of Core.
        inserted = !isRegistered(poolId);
        if (inserted) {
            if (!CORE.poolState(poolId).isInitialized()) revert ICore.PoolNotInitialized();

            poolKeyById[poolId] = poolKey;
            poolIds.push(poolId);
            tokenPoolIds[poolKey.token0].push(poolId);
            tokenPoolIds[poolKey.token1].push(poolId);
            extensionPoolIds[poolKey.config.extension()].push(poolId);
            _pairPoolIds[poolKey.token0][poolKey.token1].push(poolId);
        }
    }

    /// @notice Registers multiple initialized pool keys for discovery
    /// @param poolKeys The initialized pool keys to register
    function registerMultiple(PoolKey[] calldata poolKeys) external {
        PoolKey memory poolKey;
        for (uint256 i = 0; i < poolKeys.length; i++) {
            poolKey = poolKeys[i];
            register(poolKey);
        }
    }

    /// @notice Returns whether a pool id has been registered in this index
    function isRegistered(PoolId poolId) public view returns (bool) {
        return poolKeyById[poolId].token1 != address(0);
    }

    /// @notice Returns the number of registered pool ids
    function poolIdCount() external view returns (uint256) {
        return poolIds.length;
    }

    /// @notice Returns all registered pool ids
    function getPoolIds() external view returns (PoolId[] memory) {
        return poolIds;
    }

    /// @notice Returns all registered pool keys
    function getPoolKeys() external view returns (PoolKey[] memory poolKeys) {
        poolKeys = _poolKeys(poolIds);
    }

    /// @notice Returns the number of registered pool ids that include a token
    function tokenPoolIdCount(address token) external view returns (uint256) {
        return tokenPoolIds[token].length;
    }

    /// @notice Returns registered pool ids that include a token
    function getPoolIdsByToken(address token) external view returns (PoolId[] memory) {
        return tokenPoolIds[token];
    }

    /// @notice Returns registered pool keys that include a token
    function getPoolKeysByToken(address token) external view returns (PoolKey[] memory poolKeys) {
        poolKeys = _poolKeys(tokenPoolIds[token]);
    }

    /// @notice Returns the number of registered pool ids that use an extension
    function extensionPoolIdCount(address extension) external view returns (uint256) {
        return extensionPoolIds[extension].length;
    }

    /// @notice Returns registered pool ids that use an extension
    function getPoolIdsByExtension(address extension) external view returns (PoolId[] memory) {
        return extensionPoolIds[extension];
    }

    /// @notice Returns registered pool keys that use an extension
    function getPoolKeysByExtension(address extension) external view returns (PoolKey[] memory poolKeys) {
        poolKeys = _poolKeys(extensionPoolIds[extension]);
    }

    /// @notice Number of registered pools for an exact pair, in either token order.
    function pairPoolIdCount(address tokenA, address tokenB) external view returns (uint256) {
        return _pairPools(tokenA, tokenB).length;
    }

    /// @notice A registered pair pool ID by index, for bounded RPC pagination.
    function pairPoolIds(address tokenA, address tokenB, uint256 index) external view returns (PoolId) {
        return _pairPools(tokenA, tokenB)[index];
    }

    function getPoolIdsByPair(address tokenA, address tokenB) external view returns (PoolId[] memory) {
        return _pairPools(tokenA, tokenB);
    }

    function getPoolKeysByPair(address tokenA, address tokenB) external view returns (PoolKey[] memory) {
        return _poolKeys(_pairPools(tokenA, tokenB));
    }

    function _pairPools(address tokenA, address tokenB) private view returns (PoolId[] storage) {
        if (tokenA > tokenB) (tokenA, tokenB) = (tokenB, tokenA);
        return _pairPoolIds[tokenA][tokenB];
    }

    function _poolKeys(PoolId[] storage ids) internal view returns (PoolKey[] memory poolKeys) {
        poolKeys = new PoolKey[](ids.length);
        for (uint256 i = 0; i < ids.length; i++) {
            poolKeys[i] = poolKeyById[ids[i]];
        }
    }
}
