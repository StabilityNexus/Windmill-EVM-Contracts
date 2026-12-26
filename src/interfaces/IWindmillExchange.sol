// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { Order } from "../types/OrderTypes.sol";

interface IWindmillExchange {
    event ProtocolFeeUpdated(address indexed treasury, uint256 protocolFeeBps);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
    event Paused(address indexed by);
    event Unpaused(address indexed by);

    event OrderCreated(
        uint256 indexed orderId,
        address indexed maker,
        address indexed tokenIn,
        address tokenOut,
        uint256 amountIn,
        bool isBuy
    );
    event OrderCancelled(uint256 indexed orderId, address indexed maker, uint256 refund);
    event OrderMatched(
        uint256 indexed buyOrderId,
        uint256 indexed sellOrderId,
        address indexed keeper,
        uint256 settlementPrice,
        uint256 executedQuantity
    );
    event OrderFilled(uint256 indexed orderId);
    event OrderPartiallyFilled(uint256 indexed orderId, uint256 remainingIn);

    function createOrder(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 startPrice,
        int256 slope,
        uint256 minPrice,
        uint256 maxPrice,
        uint256 expiry,
        bool isBuy
    ) external payable returns (uint256 orderId);

    function cancelOrder(uint256 orderId) external;

    function matchOrders(uint256 buyOrderId, uint256 sellOrderId, uint256 deadline) external;

    function matchOrdersBatch(uint256 orderId, uint256[] calldata counterOrderIds, uint256 deadline)
        external;

    /// @notice Pauses order creation and matching on the exchange.
    /// @dev Only the contract owner can call this function. Order cancellation remains available while paused.
    function pause() external;

    /// @notice Unpauses the exchange, resuming order creation and matching.
    /// @dev Only the contract owner can call this function.
    function unpause() external;

    function setProtocolFee(address _treasury, uint256 _protocolFeeBps) external;

    function transferOwnership(address newOwner) external;

    function currentPrice(uint256 orderId, uint256 timestamp) external view returns (uint256 price);

    /// @notice Previews settlement of a buy order against a sell order at the current block timestamp.
    /// @dev Uses the same validation and settlement math as `matchOrders`. Reverts with the same
    ///      errors for missing, inactive, expired, mismatched, self-matched, non-crossing, or dust
    ///      fills. Does not modify contract state. Remains callable while the exchange is paused.
    ///      The quote is evaluated at `block.timestamp`, so sloping orders can produce a different
    ///      result in a later block. A successful quote does not guarantee that `matchOrders` will
    ///      succeed, because settlement still performs token or ETH transfers.
    /// @param buyOrderId Identifier of the buy order.
    /// @param sellOrderId Identifier of the sell order.
    /// @return settlementPrice Midpoint settlement price, scaled by RAY.
    /// @return executedQuantity Amount of `sell.tokenIn` that would be filled, in raw token units.
    /// @return paymentAmount Gross amount of `buy.tokenIn` the buyer would pay, in raw token units,
    ///         before the keeper fee and protocol fee are deducted.
    function quoteMatch(uint256 buyOrderId, uint256 sellOrderId)
        external
        view
        returns (uint256 settlementPrice, uint256 executedQuantity, uint256 paymentAmount);

    function getOrder(uint256 orderId) external view returns (Order memory);

    /// @notice Returns the open order ids of a pair found in the slots `[cursor, cursor + limit)`.
    /// @dev Every order keeps the slot it was created in. Cancelled and filled orders are skipped but
    ///      their slot stays, so `cursor` counts slots, not open orders. A page can be short or empty
    ///      while later pages still hold open orders. To read the whole pair, advance `cursor` by the
    ///      requested `limit` (not by the returned length) until
    ///      `cursor >= getPairSlotCount(tokenA, tokenB)`.
    /// @param tokenA One token of the pair, in either order.
    /// @param tokenB The other token of the pair.
    /// @param cursor First slot to read, starting at 0.
    /// @param limit Number of slots to read. Values above 500 are read as 500, so do not advance
    ///        `cursor` by more than 500.
    /// @return Ids of the open orders in the page, oldest first.
    function getOrdersByPair(address tokenA, address tokenB, uint256 cursor, uint256 limit)
        external
        view
        returns (uint256[] memory);

    /// @notice Returns the number of slots in a pair, the upper bound for `cursor` in `getOrdersByPair`.
    /// @dev Counts every order ever created in the pair, including cancelled and filled ones, so it
    ///      never decreases. It is not the number of open orders.
    /// @param tokenA One token of the pair, in either order.
    /// @param tokenB The other token of the pair.
    /// @return Number of slots in the pair.
    function getPairSlotCount(address tokenA, address tokenB) external view returns (uint256);

    /// @notice Returns the number of orders ever created, across all pairs.
    /// @dev Includes cancelled and filled orders, so it never decreases.
    function totalOrders() external view returns (uint256);
}
