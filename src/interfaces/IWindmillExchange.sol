// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { Order, OrderIntent, CancelOrderIntent } from "../types/OrderTypes.sol";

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
    event OrderIntentConsumed(
        address indexed maker, uint256 indexed nonce, address indexed relayer, uint256 orderId
    );
    event OrderIntentCancelled(
        address indexed maker, uint256 indexed nonce, address indexed relayer
    );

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

    /// @notice Creates an order from an EIP-712 signed maker intent.
    /// @dev The relayer submits the transaction, while `tokenIn` is pulled from `intent.maker`
    ///      using an existing ERC-20 allowance. The nonce must match `orderIntentNonces(maker)`
    ///      and `block.timestamp` must not exceed `intent.deadline`.
    /// @param intent Signed off-chain order intent.
    /// @param signature 65-byte ECDSA signature over the EIP-712 `OrderIntent`.
    /// @return orderId The newly created order ID.
    function createOrderWithSignature(OrderIntent calldata intent, bytes calldata signature)
        external
        returns (uint256 orderId);

    /// @notice Consumes a maker's next intent nonce so no relayer can submit a pending intent
    ///         with that nonce. The maker's ERC-20 allowance is unchanged.
    /// @dev The signature must be over the EIP-712 `CancelOrderIntent` typed data; this is a
    ///      distinct primary type from `OrderIntent` so the two signatures are not interchangeable.
    ///      Unlike `createOrderWithSignature`, this works even after `intent.deadline` so an expired
    ///      current nonce can be cleared to unblock later intents.
    /// @param intent Signed cancellation intent whose nonce must match `orderIntentNonces(maker)`.
    /// @param signature 65-byte ECDSA signature over the EIP-712 `CancelOrderIntent`.
    function cancelOrderIntent(CancelOrderIntent calldata intent, bytes calldata signature) external;

    /// @notice Returns the next order intent nonce for a maker.
    /// @param maker Address that signs order intents.
    /// @return nonce Next unused nonce.
    function orderIntentNonces(address maker) external view returns (uint256 nonce);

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
