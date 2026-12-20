// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {BaseLocker} from "./base/BaseLocker.sol";
import {UsesCore} from "./base/UsesCore.sol";
import {BaseNonfungibleToken} from "./base/BaseNonfungibleToken.sol";
import {PayableMulticallable} from "./base/PayableMulticallable.sol";
import {ICore} from "./interfaces/ICore.sol";
import {ILimitOrders} from "./interfaces/ILimitOrders.sol";
import {ILimitOrdersManager} from "./interfaces/ILimitOrdersManager.sol";
import {LimitOrdersLib} from "./libraries/LimitOrdersLib.sol";
import {FlashAccountantLib} from "./libraries/FlashAccountantLib.sol";
import {SetParameters, createSetParameters} from "./types/setParameters.sol";
import {PoolBalanceUpdate} from "./types/poolBalanceUpdate.sol";
import {NATIVE_TOKEN_ADDRESS} from "./math/constants.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";

/// @title Ekubo Limit Orders Manager
/// @author Moody Salem <moody@ekubo.org>
/// @notice Tracks orders resting on the LimitOrders book as NFTs
/// @dev Holds the lock, pays and withdraws tokens, and owns the orders on behalf of the NFT holders
contract LimitOrdersManager is ILimitOrdersManager, UsesCore, PayableMulticallable, BaseLocker, BaseNonfungibleToken {
    using LimitOrdersLib for *;
    using FlashAccountantLib for *;

    /// @notice The LimitOrders contract the orders rest on
    ILimitOrders public immutable LIMIT_ORDERS;

    /// @notice Constructs the LimitOrdersManager contract
    /// @param core The core contract instance
    /// @param _limitOrders The LimitOrders contract
    /// @param owner The owner of the contract, who can only change the NFT metadata
    constructor(ICore core, ILimitOrders _limitOrders, address owner)
        BaseNonfungibleToken(owner)
        BaseLocker(core)
        UsesCore(core)
    {
        LIMIT_ORDERS = _limitOrders;
    }

    /// @inheritdoc ILimitOrdersManager
    function set(uint256 id, address token0, address token1, SetParameters params, address recipient)
        public
        payable
        authorizedForNft(id)
        returns (int128 delta0, int128 delta1)
    {
        (delta0, delta1) = _lockAndSet(token0, token1, LimitOrdersLib.encodeOperation(bytes32(id), params), recipient);
    }

    /// @inheritdoc ILimitOrdersManager
    function set(uint256 id, address token0, address token1, SetParameters params)
        external
        payable
        returns (int128 delta0, int128 delta1)
    {
        (delta0, delta1) = set(id, token0, token1, params, msg.sender);
    }

    /// @inheritdoc ILimitOrdersManager
    function mintAndSet(address token0, address token1, SetParameters params) external payable returns (uint256 id) {
        id = mint();
        set(id, token0, token1, params, msg.sender);
    }

    /// @inheritdoc ILimitOrdersManager
    function setMany(
        uint256[] calldata ids,
        address token0,
        address token1,
        SetParameters[] calldata params,
        address recipient
    ) external payable returns (int128 delta0, int128 delta1) {
        if (ids.length == 0 || ids.length != params.length) revert InvalidBatch();

        bytes memory operations;
        for (uint256 i = 0; i < ids.length; i++) {
            if (!_isApprovedOrOwner(msg.sender, ids[i])) revert NotUnauthorizedForToken(msg.sender, ids[i]);
            operations = bytes.concat(operations, LimitOrdersLib.encodeOperation(bytes32(ids[i]), params[i]));
        }

        (delta0, delta1) = _lockAndSet(token0, token1, operations, recipient);
    }

    /// @inheritdoc ILimitOrdersManager
    function collect(uint256 id, address token0, address token1, bool isToken1, address recipient)
        external
        payable
        authorizedForNft(id)
        returns (uint128 proceeds)
    {
        (int24 level, uint112 unfilled, uint256 expected) =
            LIMIT_ORDERS.orderInfo(address(this), bytes32(id), token0, token1, isToken1);

        // an order with nothing to collect keeps its place
        if (expected == 0) return 0;

        // Cancelling and placing the unfilled size again in one batch nets the refund against the deposit, so
        // only the proceeds move
        bytes memory operations = LimitOrdersLib.encodeOperation(bytes32(id), createSetParameters(isToken1, level, 0));
        if (unfilled != 0) {
            operations = bytes.concat(
                operations, LimitOrdersLib.encodeOperation(bytes32(id), createSetParameters(isToken1, level, unfilled))
            );
        }

        (int128 delta0, int128 delta1) = _lockAndSet(token0, token1, operations, recipient);

        proceeds = uint128(-(isToken1 ? delta0 : delta1));
    }

    /// @inheritdoc ILimitOrdersManager
    function cancel(uint256 id, address token0, address token1, bool isToken1, address recipient)
        external
        payable
        returns (uint128 refund, uint128 proceeds)
    {
        (int128 delta0, int128 delta1) = set(id, token0, token1, createSetParameters(isToken1, 0, 0), recipient);

        (refund, proceeds) = isToken1 ? (uint128(-delta1), uint128(-delta0)) : (uint128(-delta0), uint128(-delta1));
    }

    /// @inheritdoc ILimitOrdersManager
    function getOrderInfo(uint256 id, address token0, address token1, bool isToken1)
        external
        view
        returns (int24 level, uint112 unfilled, uint256 proceeds)
    {
        (level, unfilled, proceeds) = LIMIT_ORDERS.orderInfo(address(this), bytes32(id), token0, token1, isToken1);
    }

    /// @notice Applies the operations within a lock and settles the net amounts
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param operations The packed operations for LimitOrders
    /// @param recipient The address that receives refunds and proceeds
    /// @return delta0 The amount of token0 taken from the caller (positive) or sent to the recipient (negative)
    /// @return delta1 The amount of token1 taken from the caller (positive) or sent to the recipient (negative)
    function _lockAndSet(address token0, address token1, bytes memory operations, address recipient)
        private
        returns (int128 delta0, int128 delta1)
    {
        PoolBalanceUpdate update =
            abi.decode(lock(abi.encode(msg.sender, recipient, token0, token1, operations)), (PoolBalanceUpdate));
        (delta0, delta1) = (update.delta0(), update.delta1());
    }

    /// @notice Handles lock callback data for order operations
    /// @param data The payer, recipient, tokens and packed operations
    /// @return result The encoded PoolBalanceUpdate of the batch
    function handleLockData(uint256, bytes memory data) internal override returns (bytes memory result) {
        (address payer, address recipient, address token0, address token1, bytes memory operations) =
            abi.decode(data, (address, address, address, address, bytes));

        PoolBalanceUpdate update = CORE.setBatch(LIMIT_ORDERS, token0, token1, operations);

        _settle(payer, recipient, token0, update.delta0());
        _settle(payer, recipient, token1, update.delta1());

        result = abi.encode(update);
    }

    /// @notice Pays a positive delta from the payer or withdraws a negative delta to the recipient
    function _settle(address payer, address recipient, address token, int128 delta) private {
        if (delta > 0) {
            if (token == NATIVE_TOKEN_ADDRESS) {
                SafeTransferLib.safeTransferETH(address(ACCOUNTANT), uint128(delta));
            } else {
                ACCOUNTANT.payFrom(payer, token, uint128(delta));
            }
        } else if (delta < 0) {
            unchecked {
                // the magnitude of an int128 always fits in a uint128
                ACCOUNTANT.withdraw(token, recipient, uint128(uint256(-int256(delta))));
            }
        }
    }
}
