// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { IERC20 } from "../interfaces/IERC20.sol";
import { Order, OrderIntent, CancelOrderIntent } from "../types/OrderTypes.sol";
import { OrderStorage } from "../storage/OrderStorage.sol";
import { PairStorage } from "../storage/PairStorage.sol";
import { PriceCurve } from "../libraries/PriceCurve.sol";
import { TokenTransfer } from "../libraries/TokenTransfer.sol";
import { MathUtils } from "../libraries/MathUtils.sol";
import { IWindmillExchange } from "../interfaces/IWindmillExchange.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

error ZeroAddress();
error SameToken();
error ZeroAmount();
error ZeroStartPrice();
error InvalidExpiry();
error InvalidPriceBounds();
error SlopeOverflow();
error NotMaker();
error OrderInactive();
error OrderExpired();
error SelfMatch();
error OrdersNotMatchable();
error PairMismatch();
error ZeroSettlementPrice();
error UnsupportedTokenBehavior();

error NotOwner();
error ExchangePaused();
error InvalidProtocolFee();
error MismatchedValue();
error NativeEthNotSupported();
error EthTransferFailed();
error InsufficientGasForPayout();
error KeeperDeadlineExpired();
error EmptyCounterOrders();
error IntentDeadlineExpired();
error InvalidIntentNonce();
error InvalidIntentSignature();

interface IWETH {
    function deposit() external payable;
    function withdraw(uint256) external;
}

contract WindmillExchange is OrderStorage, PairStorage, IWindmillExchange, ReentrancyGuard {
    address public owner;
    bool public paused;
    address public immutable WETH;
    address public treasury;
    uint256 public protocolFeeBps;

    bytes32 private constant _DOMAIN_TYPEHASH = keccak256(
        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
    );
    bytes32 private constant _ORDER_INTENT_TYPEHASH = keccak256(
        "OrderIntent(address maker,address tokenIn,address tokenOut,uint256 amountIn,uint256 startPrice,int256 slope,uint256 minPrice,uint256 maxPrice,uint256 expiry,bool isBuy,uint256 nonce,uint256 deadline)"
    );
    bytes32 private constant _CANCEL_ORDER_INTENT_TYPEHASH =
        keccak256("CancelOrderIntent(address maker,uint256 nonce)");
    bytes32 private constant _HASHED_NAME = keccak256("WindmillExchange");
    bytes32 private constant _HASHED_VERSION = keccak256("1");

    uint256 private immutable _cachedChainId;
    address private immutable _cachedThis;
    bytes32 private immutable _cachedDomainSeparator;
    mapping(address => uint256) private _orderIntentNonces;

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier whenNotPaused() {
        if (paused) revert ExchangePaused();
        _;
    }

    constructor(address _weth) {
        if (_weth == address(0)) revert ZeroAddress();
        owner = msg.sender;
        WETH = _weth;
        _cachedChainId = block.chainid;
        _cachedThis = address(this);
        _cachedDomainSeparator = _buildDomainSeparator();
    }

    receive() external payable { }

    /// @inheritdoc IWindmillExchange
    function pause() external override onlyOwner {
        paused = true;
        emit Paused(msg.sender);
    }

    /// @inheritdoc IWindmillExchange
    function unpause() external override onlyOwner {
        paused = false;
        emit Unpaused(msg.sender);
    }

    function setProtocolFee(address _treasury, uint256 _protocolFeeBps)
        external
        override
        onlyOwner
    {
        if (_protocolFeeBps > 500) revert InvalidProtocolFee();
        if (_protocolFeeBps > 0 && _treasury == address(0)) revert ZeroAddress();
        treasury = _treasury;
        protocolFeeBps = _protocolFeeBps;
        emit ProtocolFeeUpdated(_treasury, _protocolFeeBps);
    }

    function transferOwnership(address newOwner) external override onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        address oldOwner = owner;
        owner = newOwner;
        emit OwnershipTransferred(oldOwner, newOwner);
    }

    function _safeTransferTokenOrETH(address token, address to, uint256 amount) private {
        if (amount == 0) return;
        if (token == WETH) {
            if (address(this).balance < amount && IERC20(WETH).balanceOf(address(this)) >= amount) {
                IWETH(WETH).withdraw(amount);
            }
            if (address(this).balance >= amount) {
                (bool success,) = to.call{ value: amount }("");
                if (!success) revert EthTransferFailed();
                return;
            }
        }
        TokenTransfer.safeTransfer(token, to, amount);
    }

    uint256 private constant DUST_ETH_CALL_GAS = 10_000;
    uint256 private constant MAKER_ETH_CALL_GAS = 100_000;
    uint256 private constant WETH_FALLBACK_GAS_RESERVE = 150_000;

    /// @dev Bounds ETH sends, falls back to WETH on rejection, and can require enough maker gas.
    function _safeTransferWithWethFallback(
        address token,
        address to,
        uint256 amount,
        uint256 ethCallGas,
        bool revertOnLowGas
    ) private {
        if (amount == 0) return;
        if (token == WETH) {
            if (gasleft() > ethCallGas + WETH_FALLBACK_GAS_RESERVE) {
                if (
                    address(this).balance < amount
                        && IERC20(WETH).balanceOf(address(this)) >= amount
                ) {
                    IWETH(WETH).withdraw(amount);
                }
                if (address(this).balance >= amount) {
                    bool success;
                    assembly {
                        // Use assembly with zero output buffer so oversized returndata is not copied.
                        success := call(ethCallGas, to, amount, 0, 0, 0, 0)
                    }
                    if (success) return;
                    // Re-wrap failed sends so the WETH fallback remains backed.
                    IWETH(WETH).deposit{ value: amount }();
                }
            } else if (revertOnLowGas) {
                revert InsufficientGasForPayout();
            } else if (
                IERC20(WETH).balanceOf(address(this)) < amount && address(this).balance >= amount
            ) {
                IWETH(WETH).deposit{ value: amount }();
            }
        }
        TokenTransfer.safeTransfer(token, to, amount);
    }
    uint256 private constant MAX_LIFETIME = 315_360_000;
    uint256 private constant MAX_PAGE_SIZE = 500;
    uint256 private constant SLOPE_ABS_LIMIT = type(uint128).max / MAX_LIFETIME;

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
    ) external payable override nonReentrant whenNotPaused returns (uint256 orderId) {
        // Checks + effects — store and register BEFORE the external transfer (CEI)
        orderId = _storeNewOrder(
            Order({
                id: 0,
                maker: msg.sender,
                isBuy: isBuy,
                active: true,
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                amountIn: amountIn,
                remainingIn: amountIn,
                startPrice: startPrice,
                slope: slope,
                minPrice: minPrice,
                maxPrice: maxPrice,
                createdAt: block.timestamp,
                expiry: expiry
            })
        );

        // Interactions
        if (tokenIn == WETH && msg.value > 0) {
            if (msg.value != amountIn) revert MismatchedValue();
            IWETH(WETH).deposit{ value: msg.value }();
        } else {
            if (msg.value > 0) revert NativeEthNotSupported();
            _pullToken(tokenIn, msg.sender, amountIn);
        }

        emit OrderCreated(orderId, msg.sender, tokenIn, tokenOut, amountIn, isBuy);
    }

    /// @inheritdoc IWindmillExchange
    function createOrderWithSignature(OrderIntent calldata intent, bytes calldata signature)
        external
        override
        nonReentrant
        whenNotPaused
        returns (uint256 orderId)
    {
        if (intent.maker == address(0)) revert ZeroAddress();
        if (block.timestamp > intent.deadline) revert IntentDeadlineExpired();
        if (intent.nonce != _orderIntentNonces[intent.maker]) revert InvalidIntentNonce();

        bytes32 digest = _hashTypedDataV4(_hashOrderIntent(intent));
        if (ECDSA.recoverCalldata(digest, signature) != intent.maker) {
            revert InvalidIntentSignature();
        }

        _orderIntentNonces[intent.maker] = intent.nonce + 1;

        orderId = _storeNewOrder(
            Order({
                id: 0,
                maker: intent.maker,
                isBuy: intent.isBuy,
                active: true,
                tokenIn: intent.tokenIn,
                tokenOut: intent.tokenOut,
                amountIn: intent.amountIn,
                remainingIn: intent.amountIn,
                startPrice: intent.startPrice,
                slope: intent.slope,
                minPrice: intent.minPrice,
                maxPrice: intent.maxPrice,
                createdAt: block.timestamp,
                expiry: intent.expiry
            })
        );

        _pullToken(intent.tokenIn, intent.maker, intent.amountIn);

        emit OrderCreated(
            orderId, intent.maker, intent.tokenIn, intent.tokenOut, intent.amountIn, intent.isBuy
        );
        emit OrderIntentConsumed(intent.maker, intent.nonce, msg.sender, orderId);
    }

    /// @inheritdoc IWindmillExchange
    function cancelOrderIntent(CancelOrderIntent calldata intent, bytes calldata signature)
        external
        override
        nonReentrant
        whenNotPaused
    {
        if (intent.maker == address(0)) revert ZeroAddress();
        if (intent.nonce != _orderIntentNonces[intent.maker]) revert InvalidIntentNonce();

        bytes32 digest = _hashTypedDataV4(_hashCancelOrderIntent(intent));
        if (ECDSA.recoverCalldata(digest, signature) != intent.maker) {
            revert InvalidIntentSignature();
        }

        _orderIntentNonces[intent.maker] = intent.nonce + 1;
        emit OrderIntentCancelled(intent.maker, intent.nonce, msg.sender);
    }

    /// @inheritdoc IWindmillExchange
    function orderIntentNonces(address maker) external view override returns (uint256) {
        return _orderIntentNonces[maker];
    }

    function _storeNewOrder(Order memory order) private returns (uint256 orderId) {
        if (order.tokenIn == address(0) || order.tokenOut == address(0)) revert ZeroAddress();
        if (order.tokenIn == order.tokenOut) revert SameToken();
        if (order.amountIn == 0) revert ZeroAmount();
        if (order.startPrice == 0) revert ZeroStartPrice();
        if (order.expiry != 0 && order.expiry <= block.timestamp) revert InvalidExpiry();
        if (order.maxPrice != 0 && order.maxPrice < order.minPrice) revert InvalidPriceBounds();
        if (order.slope != 0 && MathUtils.abs(order.slope) > SLOPE_ABS_LIMIT) {
            revert SlopeOverflow();
        }

        orderId = _storeOrder(order);
        _addOrderToPair(order.tokenIn, order.tokenOut, orderId);
    }

    function _pullToken(address tokenIn, address maker, uint256 amountIn) private {
        uint256 balBefore = IERC20(tokenIn).balanceOf(address(this));
        TokenTransfer.safeTransferFrom(tokenIn, maker, address(this), amountIn);
        if (IERC20(tokenIn).balanceOf(address(this)) - balBefore != amountIn) {
            revert UnsupportedTokenBehavior();
        }
    }

    function _hashOrderIntent(OrderIntent calldata intent) private pure returns (bytes32) {
        bytes memory head = abi.encode(
            _ORDER_INTENT_TYPEHASH,
            intent.maker,
            intent.tokenIn,
            intent.tokenOut,
            intent.amountIn,
            intent.startPrice,
            intent.slope
        );
        bytes memory tail = abi.encode(
            intent.minPrice,
            intent.maxPrice,
            intent.expiry,
            intent.isBuy,
            intent.nonce,
            intent.deadline
        );
        return keccak256(abi.encodePacked(head, tail));
    }

    function _hashCancelOrderIntent(CancelOrderIntent calldata intent)
        private
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(_CANCEL_ORDER_INTENT_TYPEHASH, intent.maker, intent.nonce));
    }

    function _buildDomainSeparator() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                _DOMAIN_TYPEHASH, _HASHED_NAME, _HASHED_VERSION, block.chainid, address(this)
            )
        );
    }

    function _domainSeparatorV4() private view returns (bytes32) {
        if (block.chainid == _cachedChainId && address(this) == _cachedThis) {
            return _cachedDomainSeparator;
        }
        return _buildDomainSeparator();
    }

    function _hashTypedDataV4(bytes32 structHash) private view returns (bytes32) {
        return keccak256(abi.encodePacked("\x19\x01", _domainSeparatorV4(), structHash));
    }

    function cancelOrder(uint256 orderId) external override nonReentrant {
        Order storage order = _getOrder(orderId);

        if (order.maker != msg.sender) revert NotMaker();
        if (!order.active) revert OrderInactive();

        uint256 refund = order.remainingIn;
        address tokenIn = order.tokenIn;
        address tokenOut = order.tokenOut;

        // Effects before interaction
        order.active = false;
        _removeOrderFromPair(tokenIn, tokenOut, orderId);

        // Interaction
        _safeTransferTokenOrETH(tokenIn, msg.sender, refund);

        emit OrderCancelled(orderId, msg.sender, refund);
    }

    function matchOrders(uint256 buyOrderId, uint256 sellOrderId, uint256 deadline)
        external
        override
        nonReentrant
        whenNotPaused
    {
        if (block.timestamp > deadline) revert KeeperDeadlineExpired();
        Order memory buy = _getOrderMem(buyOrderId);
        Order memory sell = _getOrderMem(sellOrderId);

        _validateMatch(buy, sell, block.timestamp);

        Settlement memory s = _computeSettlement(buy, sell, block.timestamp);

        uint256 newBuyRemaining = buy.remainingIn - s.notionalAmount - s.buyDustRefund;
        uint256 newSellRemaining = sell.remainingIn - s.executedQuantity;

        // Effects
        if (s.buyFilled) {
            _deactivateOrder(buyOrderId);
            _removeOrderFromPair(buy.tokenIn, buy.tokenOut, buyOrderId);
            if (s.buyDustRefund > 0) _updateRemainingIn(buyOrderId, 0);
            emit OrderFilled(buyOrderId);
        } else {
            _updateRemainingIn(buyOrderId, newBuyRemaining);
            emit OrderPartiallyFilled(buyOrderId, newBuyRemaining);
        }

        if (s.sellFilled) {
            _deactivateOrder(sellOrderId);
            _removeOrderFromPair(sell.tokenIn, sell.tokenOut, sellOrderId);
            emit OrderFilled(sellOrderId);
        } else {
            _updateRemainingIn(sellOrderId, newSellRemaining);
            emit OrderPartiallyFilled(sellOrderId, newSellRemaining);
        }

        // Interactions
        _transferSettlement(buy, sell, s);

        emit OrderMatched(buyOrderId, sellOrderId, msg.sender, s.price, s.executedQuantity);
    }

    function matchOrdersBatch(uint256 orderId, uint256[] calldata counterOrderIds, uint256 deadline)
        external
        override
        nonReentrant
        whenNotPaused
    {
        if (block.timestamp > deadline) revert KeeperDeadlineExpired();
        uint256 len = counterOrderIds.length;
        if (len == 0) revert EmptyCounterOrders();

        // The primary order is loaded from storage once for the whole batch.  Its mutable
        // fields (`remainingIn`, `active`) are carried in memory across iterations and
        // flushed to storage a single time after the loop, instead of once per counter order.
        Order memory order = _getOrderMem(orderId);
        if (!order.active) revert OrderInactive();
        bool primaryIsBuy = order.isBuy;

        for (uint256 i = 0; i < len && order.active; i++) {
            uint256 counterOrderId = counterOrderIds[i];

            Order memory counterOrder = _getOrderMem(counterOrderId);

            uint256 buyOrderId;
            uint256 sellOrderId;
            Order memory buy;
            Order memory sell;

            if (primaryIsBuy) {
                buyOrderId = orderId;
                sellOrderId = counterOrderId;
                buy = order;
                sell = counterOrder;
            } else {
                buyOrderId = counterOrderId;
                sellOrderId = orderId;
                buy = counterOrder;
                sell = order;
            }

            _validateMatch(buy, sell, block.timestamp);

            Settlement memory s = _computeSettlement(buy, sell, block.timestamp);

            uint256 newBuyRemaining = buy.remainingIn - s.notionalAmount - s.buyDustRefund;
            uint256 newSellRemaining = sell.remainingIn - s.executedQuantity;

            // Effects.  `buy` and `sell` are memory references: one of them aliases the
            // primary `order`, so updating them here keeps the primary's in-memory copy
            // authoritative for the next iteration without touching storage.
            if (s.buyFilled) {
                _deactivateOrder(buyOrderId);
                _removeOrderFromPair(buy.tokenIn, buy.tokenOut, buyOrderId);
                if (s.buyDustRefund > 0) _updateRemainingIn(buyOrderId, 0);
                buy.active = false;
                buy.remainingIn = 0;
                emit OrderFilled(buyOrderId);
            } else {
                if (!primaryIsBuy) _updateRemainingIn(buyOrderId, newBuyRemaining);
                buy.remainingIn = newBuyRemaining;
                emit OrderPartiallyFilled(buyOrderId, newBuyRemaining);
            }

            if (s.sellFilled) {
                _deactivateOrder(sellOrderId);
                _removeOrderFromPair(sell.tokenIn, sell.tokenOut, sellOrderId);
                sell.active = false;
                sell.remainingIn = 0;
                emit OrderFilled(sellOrderId);
            } else {
                if (primaryIsBuy) _updateRemainingIn(sellOrderId, newSellRemaining);
                sell.remainingIn = newSellRemaining;
                emit OrderPartiallyFilled(sellOrderId, newSellRemaining);
            }

            // Interactions
            _transferSettlement(buy, sell, s);

            emit OrderMatched(buyOrderId, sellOrderId, msg.sender, s.price, s.executedQuantity);

            // Exit cleanly if the primary buy order closed via dust refund so remaining
            // counter orders are not attempted against the deactivated primary.
            if (primaryIsBuy && s.buyDustRefund > 0) {
                break;
            }
        }

        // Single storage write for the primary order's remaining amount.  A primary that
        // filled during the batch was already deactivated in-loop; as in `matchOrders`, a
        // filled order's `remainingIn` is never read again and is left untouched.
        if (order.active) {
            _updateRemainingIn(orderId, order.remainingIn);
        }
    }

    function currentPrice(uint256 orderId, uint256 timestamp)
        external
        view
        override
        returns (uint256)
    {
        return PriceCurve.currentPriceAtTime(_getOrderMem(orderId), timestamp);
    }

    function getOrder(uint256 orderId) external view override returns (Order memory) {
        return _getOrderMem(orderId);
    }

    function getOrdersByPair(address tokenA, address tokenB, uint256 cursor, uint256 limit)
        external
        view
        override
        returns (uint256[] memory)
    {
        if (limit > MAX_PAGE_SIZE) {
            limit = MAX_PAGE_SIZE;
        }
        uint256 total = _getPairOrdersCount(tokenA, tokenB);

        if (cursor >= total) {
            return new uint256[](0);
        }

        uint256 remaining = total - cursor;
        uint256 size = remaining < limit ? remaining : limit;

        uint256[] memory result = new uint256[](size);
        uint256 found = 0;

        for (uint256 i; i < size; i++) {
            uint256 orderId = _getPairOrderIdAt(tokenA, tokenB, cursor + i);
            if (_isOrderInPair(tokenA, tokenB, orderId)) {
                result[found++] = orderId;
            }
        }

        // Drop the unused tail left by skipped orders.
        assembly {
            mstore(result, found)
        }
        return result;
    }

    function getPairSlotCount(address tokenA, address tokenB)
        external
        view
        override
        returns (uint256)
    {
        return _getPairOrdersCount(tokenA, tokenB);
    }

    function totalOrders() external view override returns (uint256) {
        return _totalOrders();
    }

    function _validateMatch(Order memory buy, Order memory sell, uint256 ts) private pure {
        if (!buy.active) revert OrderInactive();
        if (!sell.active) revert OrderInactive();
        if (buy.expiry != 0 && ts > buy.expiry) revert OrderExpired();
        if (sell.expiry != 0 && ts > sell.expiry) revert OrderExpired();
        if (!buy.isBuy || sell.isBuy) revert PairMismatch();
        if (buy.tokenOut != sell.tokenIn || buy.tokenIn != sell.tokenOut) revert PairMismatch();
        if (buy.maker == sell.maker) revert SelfMatch();
        if (!PriceCurve.isMatchable(buy, sell, ts)) revert OrdersNotMatchable();
    }

    struct Settlement {
        uint256 price;
        uint256 executedQuantity;
        uint256 notionalAmount;
        uint256 buyDustRefund;
        bool buyFilled;
        bool sellFilled;
    }

    function _transferSettlement(Order memory buy, Order memory sell, Settlement memory s) private {
        uint256 keeperFee = s.notionalAmount / 1000; // 0.1%
        uint256 protocolFee = (s.notionalAmount * protocolFeeBps) / 10000;

        _safeTransferWithWethFallback(
            sell.tokenIn, buy.maker, s.executedQuantity, MAKER_ETH_CALL_GAS, true
        );
        _safeTransferWithWethFallback(
            buy.tokenIn,
            sell.maker,
            s.notionalAmount - keeperFee - protocolFee,
            MAKER_ETH_CALL_GAS,
            true
        );
        _safeTransferTokenOrETH(buy.tokenIn, msg.sender, keeperFee);
        if (protocolFee > 0 && treasury != address(0)) {
            _safeTransferTokenOrETH(buy.tokenIn, treasury, protocolFee);
        }
        if (s.buyDustRefund > 0) {
            _safeTransferWithWethFallback(
                buy.tokenIn, buy.maker, s.buyDustRefund, DUST_ETH_CALL_GAS, false
            );
        }
    }

    function _minBuyLimitPrice(Order memory buy, uint256 ts) private pure returns (uint256) {
        if (buy.slope >= 0) {
            return PriceCurve.currentPriceAtTime(buy, ts);
        }
        if (buy.expiry != 0) {
            return PriceCurve.currentPriceAtTime(buy, buy.expiry);
        }
        return buy.minPrice;
    }

    function _computeSettlement(Order memory buy, Order memory sell, uint256 ts)
        private
        pure
        returns (Settlement memory s)
    {
        s.price = PriceCurve.settlementPrice(buy, sell, ts);
        if (s.price == 0) revert ZeroSettlementPrice();

        // Prices are buy.tokenIn paid per unit of sell.tokenIn received, scaled by RAY. This is
        // the direction `isMatchable` uses: a buy price is the most the buyer will pay and a
        // sell price is the least the seller accepts.
        //
        // Fill the whole sell if the buyer can pay for it. Comparing full products first means
        // an affordable quantity too large for uint256 never has to be computed.
        s.executedQuantity = sell.remainingIn;
        if (!MathUtils.mulGte(buy.remainingIn, MathUtils.RAY, sell.remainingIn, s.price)) {
            s.executedQuantity = MathUtils.mulDiv(buy.remainingIn, MathUtils.RAY, s.price);
        }

        // Reject dust, then round payment up once. The quantity never costs more than the
        // buyer's remaining balance, so even the ceiling fits it.
        s.notionalAmount = MathUtils.mulDiv(s.executedQuantity, s.price, MathUtils.RAY);
        if (s.notionalAmount == 0) revert ZeroAmount();
        if (mulmod(s.executedQuantity, s.price, MathUtils.RAY) != 0) {
            ++s.notionalAmount;
        }

        uint256 newBuyRemaining = buy.remainingIn - s.notionalAmount;
        // Any valid counter-ask has sellPrice >= 0, so settlementPrice >= minBuyPrice / 2.
        uint256 minSettlementPrice = _minBuyLimitPrice(buy, ts) / 2;
        if (
            newBuyRemaining > 0 && minSettlementPrice > MathUtils.RAY
                && MathUtils.mulDiv(newBuyRemaining, MathUtils.RAY, minSettlementPrice) == 0
        ) {
            s.buyDustRefund = newBuyRemaining;
            s.buyFilled = true;
        } else {
            s.buyFilled = newBuyRemaining == 0;
        }

        // Higher-bidding buyers can lift settlementPrice >= RAY, so no positive sell remainder
        // is permanently unmatchable.
        s.sellFilled = (sell.remainingIn - s.executedQuantity) == 0;
    }
}
