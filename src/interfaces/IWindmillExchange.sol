// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { Order, OrderIntent } from "../types/OrderTypes.sol";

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

    function getOrdersByPair(address tokenA, address tokenB, uint256 cursor, uint256 limit)
        external
        view
        returns (uint256[] memory);

    function totalOrders() external view returns (uint256);
}
