// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity >=0.8.30;

import {IBaseNonfungibleToken} from "./IBaseNonfungibleToken.sol";
import {SetParameters} from "../types/setParameters.sol";

/// @title Limit Orders Manager Interface
/// @notice Interface for managing limit orders as NFTs
/// @dev One NFT can hold one order on each side of every book. The order of an NFT on a side of a book is the
///      LimitOrders order owned by the manager with the NFT's id as the salt.
///      Tokens owed are taken from the caller, with the native token paid from the manager's balance, i.e. from
///      msg.value. Refunds and proceeds are sent to the recipient.
///
///      As in the other NFT managers, native token sent in excess of what a call pays stays in the manager, where
///      anyone can claim it with refundNativeToken: batch the refund in the same multicall. Burning an NFT does not
///      cancel its orders, and only the original minter can mint the same id again, so cancel the orders first.
interface ILimitOrdersManager is IBaseNonfungibleToken {
    /// @notice Thrown when the ids and parameters of a batch differ in length or are empty
    error InvalidBatch();

    /// @notice Makes the order of an NFT rest the given size at the given level
    /// @dev Places, moves, resizes or, with a zero size, cancels the order. An order reduced at the level it rests
    ///      at keeps its place; any other change collects its proceeds and places it at the back of the level.
    /// @param id The NFT token id that owns the order
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param params The side, level and size to rest
    /// @param recipient The address that receives refunds and proceeds
    /// @return delta0 The amount of token0 taken from the caller (positive) or sent to the recipient (negative)
    /// @return delta1 The amount of token1 taken from the caller (positive) or sent to the recipient (negative)
    function set(uint256 id, address token0, address token1, SetParameters params, address recipient)
        external
        payable
        returns (int128 delta0, int128 delta1);

    /// @notice Makes the order of an NFT rest the given size at the given level, with the caller as recipient
    /// @param id The NFT token id that owns the order
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param params The side, level and size to rest
    /// @return delta0 The amount of token0 taken from the caller (positive) or sent to the caller (negative)
    /// @return delta1 The amount of token1 taken from the caller (positive) or sent to the caller (negative)
    function set(uint256 id, address token0, address token1, SetParameters params)
        external
        payable
        returns (int128 delta0, int128 delta1);

    /// @notice Mints a new NFT and places an order with it
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param params The side, level and size to rest
    /// @return id The newly minted NFT token id
    function mintAndSet(address token0, address token1, SetParameters params) external payable returns (uint256 id);

    /// @notice Applies several operations to orders of one book in order, settling only the net amounts
    /// @param ids The NFT token id that owns the order of each operation
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param params The side, level and size to rest for each operation
    /// @param recipient The address that receives refunds and proceeds
    /// @return delta0 The net amount of token0 taken from the caller (positive) or sent to the recipient (negative)
    /// @return delta1 The net amount of token1 taken from the caller (positive) or sent to the recipient (negative)
    function setMany(
        uint256[] calldata ids,
        address token0,
        address token1,
        SetParameters[] calldata params,
        address recipient
    ) external payable returns (int128 delta0, int128 delta1);

    /// @notice Collects the proceeds of an order and keeps its unfilled size resting
    /// @dev The unfilled size is placed at the back of its level: an order cannot collect and keep its place
    /// @param id The NFT token id that owns the order
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book, true for bids
    /// @param recipient The address that receives the proceeds
    /// @return proceeds The amount of the buy token sent to the recipient
    function collect(uint256 id, address token0, address token1, bool isToken1, address recipient)
        external
        payable
        returns (uint128 proceeds);

    /// @notice Cancels an order, collecting its proceeds and its unfilled size
    /// @param id The NFT token id that owns the order
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book, true for bids
    /// @param recipient The address that receives the refund and the proceeds
    /// @return refund The amount of the sell token sent to the recipient
    /// @return proceeds The amount of the buy token sent to the recipient
    function cancel(uint256 id, address token0, address token1, bool isToken1, address recipient)
        external
        payable
        returns (uint128 refund, uint128 proceeds);

    /// @notice Returns what the order of an NFT would pay out if it were cancelled now
    /// @param id The NFT token id that owns the order
    /// @param token0 The token of the pair with the lower address
    /// @param token1 The token of the pair with the higher address
    /// @param isToken1 The side of the book, true for bids
    /// @return level The level the order rests at
    /// @return unfilled The amount of the sell token that would be refunded
    /// @return proceeds The amount of the buy token that would be paid
    function getOrderInfo(uint256 id, address token0, address token1, bool isToken1)
        external
        view
        returns (int24 level, uint112 unfilled, uint256 proceeds);
}
