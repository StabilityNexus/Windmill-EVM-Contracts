// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

/// @notice Core order struct with tightly-packed fields.
/// @dev    `maker` (20 bytes) + `isBuy` (1 byte) + `active` (1 byte) = 22 bytes,
///         which fits in a single 32-byte storage slot together.
struct Order {
    uint256 id;
    address maker;
    bool isBuy;
    bool active;
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 remainingIn;
    uint256 startPrice;
    int256 slope;
    uint256 minPrice;
    uint256 maxPrice;
    uint256 createdAt;
    uint256 expiry;
}

/// @notice Signed off-chain order request accepted by `createOrderWithSignature`.
/// @dev    `nonce` is sequential per maker and `deadline` is the last timestamp at which a
///         relayer may submit the intent. The signature binds every field.
struct OrderIntent {
    address maker;
    address tokenIn;
    address tokenOut;
    uint256 amountIn;
    uint256 startPrice;
    int256 slope;
    uint256 minPrice;
    uint256 maxPrice;
    uint256 expiry;
    bool isBuy;
    uint256 nonce;
    uint256 deadline;
}

/// @notice Maker-signed request to retire a pending `OrderIntent` nonce without touching the
///         maker's ERC-20 allowance.
/// @dev    Uses a distinct EIP-712 primary type so an order-creation signature cannot cancel an
///         intent, and a cancellation signature cannot create an order.
struct CancelOrderIntent {
    address maker;
    uint256 nonce;
}

function pairKeyOf(address tokenA, address tokenB) pure returns (bytes32) {
    (address t0, address t1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
    return keccak256(abi.encodePacked(t0, t1));
}
