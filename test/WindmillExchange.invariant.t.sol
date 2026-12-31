// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { Test } from "forge-std/Test.sol";
import { CommonBase } from "forge-std/Base.sol";
import { StdAssertions } from "forge-std/StdAssertions.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { WindmillExchange, ExchangePaused } from "../src/core/WindmillExchange.sol";
import { MockERC20 } from "../src/mocks/MockERC20.sol";
import { Order } from "../src/types/OrderTypes.sol";
import { MathUtils } from "../src/libraries/MathUtils.sol";
import { PriceCurve } from "../src/libraries/PriceCurve.sol";

contract InvariantRejectETHReceiver {
    error EthRejected();

    receive() external payable {
        revert EthRejected();
    }
}

contract WindmillExchangeHandler is CommonBase, StdUtils, StdAssertions {
    uint256 private constant RAY = MathUtils.RAY;
    uint256 private constant MAX_FEE_BPS = 500;
    int256 private constant MAX_SLOPE_18 = 1e22;
    int256 private constant MAX_SLOPE_6 = 1e11;
    uint256 private constant MAX_ORDER_AMOUNT_18 = 1_000e18;
    uint256 private constant MAX_ORDER_AMOUNT_6 = 1_000e6;
    uint256 private constant MAX_WARP_DELTA = 7 days;
    uint256 private constant MAX_EXPIRY_DELTA = 30 days;
    uint256 private constant MAX_BATCH_COUNTERS = 5;

    WindmillExchange public immutable EXCHANGE;
    MockERC20 public immutable TOKEN_A;
    MockERC20 public immutable TOKEN_B;
    MockERC20 public immutable USDC;
    MockERC20 public immutable WETH;
    address public immutable TREASURY;
    address public immutable KEEPER;
    address public immutable REJECTER;

    address[4] private _makers;
    uint256[] private _activeOrderIds;
    mapping(uint256 => uint256) private _activeIndexPlusOne;

    uint256 public ghostOrdersCreated;
    uint256 public ghostOrdersCancelled;
    uint256 public ghostOrdersFilled;
    uint256 public ghostPausedViolations;

    mapping(address => uint256) public ghostActiveRemaining;
    mapping(uint256 => bool) public ghostEverInactive;

    constructor(
        WindmillExchange _exchange,
        MockERC20 _tokenA,
        MockERC20 _tokenB,
        MockERC20 _usdc,
        MockERC20 _weth,
        address[4] memory makers_,
        address _keeper,
        address _treasury
    ) {
        EXCHANGE = _exchange;
        TOKEN_A = _tokenA;
        TOKEN_B = _tokenB;
        USDC = _usdc;
        WETH = _weth;
        _makers = makers_;
        REJECTER = makers_[3];
        KEEPER = _keeper;
        TREASURY = _treasury;
    }

    struct CreateOrderInput {
        uint256 actorSeed;
        uint256 pairSeed;
        bool isBuy;
        bool useNativeEth;
        uint256 amountSeed;
        uint256 priceSeed;
        int256 slopeSeed;
        uint256 boundsSeed;
        uint256 expirySeed;
    }

    /// @notice Creates a bounded buy or sell order across canonical pairs.
    function createOrder(
        uint256 actorSeed,
        uint256 pairSeed,
        bool isBuy,
        bool useNativeEth,
        uint256 amountSeed,
        uint256 priceSeed,
        int256 slopeSeed,
        uint256 boundsSeed,
        uint256 expirySeed
    ) external {
        if (EXCHANGE.paused()) return;

        CreateOrderInput memory input = CreateOrderInput({
            actorSeed: actorSeed,
            pairSeed: pairSeed,
            isBuy: isBuy,
            useNativeEth: useNativeEth,
            amountSeed: amountSeed,
            priceSeed: priceSeed,
            slopeSeed: slopeSeed,
            boundsSeed: boundsSeed,
            expirySeed: expirySeed
        });

        (Order memory o, bool payWithNativeEth) = _prepareOrder(input);
        _submitOrder(o, payWithNativeEth);
    }

    /// @notice Creates an opposite-side crossing order for an active order (or a fresh order if empty).
    function createCounterOrder(
        uint256 targetSeed,
        uint256 actorSeed,
        uint256 amountSeed,
        uint256 priceSeed,
        bool useNativeEth
    ) external {
        if (EXCHANGE.paused()) return;
        uint256 count = _activeOrderIds.length;
        if (count == 0) {
            _createSeedOrder(targetSeed, actorSeed, amountSeed, priceSeed, useNativeEth);
            return;
        }

        Order memory target = EXCHANGE.getOrder(_activeOrderIds[targetSeed % count]);
        Order memory o;
        uint256 actorIdx = actorSeed % _makers.length;
        o.maker = _makers[actorIdx];
        if (o.maker == target.maker) o.maker = _makers[(actorIdx + 1) % _makers.length];
        o.isBuy = !target.isBuy;
        o.tokenIn = target.tokenOut;
        o.tokenOut = target.tokenIn;

        bool payWithNativeEth = useNativeEth && o.tokenIn == address(WETH) && o.maker != REJECTER;
        uint256 available =
            payWithNativeEth ? o.maker.balance : MockERC20(o.tokenIn).balanceOf(o.maker);
        if (available == 0) return;

        uint256 maxAmount = o.tokenIn == address(USDC) ? MAX_ORDER_AMOUNT_6 : MAX_ORDER_AMOUNT_18;
        uint256 cap = available < maxAmount ? available : maxAmount;
        o.amountIn = bound(amountSeed, 1, cap);

        uint256 targetPrice = PriceCurve.currentPriceAtTime(target, block.timestamp);
        if (targetPrice == 0) targetPrice = target.startPrice;
        if (o.isBuy) {
            uint256 upper = targetPrice > type(uint128).max ? targetPrice : targetPrice * 2;
            o.startPrice = bound(priceSeed, targetPrice, upper);
        } else {
            uint256 lower = targetPrice / 2;
            if (lower == 0) lower = 1;
            o.startPrice = bound(priceSeed, lower, targetPrice);
        }

        _submitOrder(o, payWithNativeEth);
    }

    /// @notice Cancels an active order as its maker (allowed even while paused).
    function cancelOrder(uint256 orderSeed) external {
        uint256 count = _activeOrderIds.length;
        if (count == 0) return;

        uint256 orderId = _activeOrderIds[orderSeed % count];
        Order memory order = EXCHANGE.getOrder(orderId);

        vm.prank(order.maker);
        EXCHANGE.cancelOrder(orderId);

        ghostActiveRemaining[order.tokenIn] -= order.remainingIn;
        ghostEverInactive[orderId] = true;
        _removeActiveOrder(orderId);
        ++ghostOrdersCancelled;
    }

    /// @notice Matches one valid pair of active crossing orders as the keeper.
    function matchOrders(uint256 buySeed, uint256 sellSeed) external {
        if (EXCHANGE.paused()) return;
        uint256 count = _activeOrderIds.length;
        if (count < 2) return;

        (uint256 buyId, uint256 sellId) = _findCrossingPair(buySeed, sellSeed, count);
        if (buyId == 0) return;

        Order memory buyPre = EXCHANGE.getOrder(buyId);
        Order memory sellPre = EXCHANGE.getOrder(sellId);

        vm.prank(KEEPER);
        EXCHANGE.matchOrders(buyId, sellId, block.timestamp);

        _syncMatchedOrder(buyPre);
        _syncMatchedOrder(sellPre);
    }

    /// @notice Matches a primary active order against up to 5 compatible counter orders.
    function matchOrdersBatch(uint256 primarySeed, uint256 counterSeed, uint256 batchSizeSeed)
        external
    {
        if (EXCHANGE.paused()) return;
        uint256 count = _activeOrderIds.length;
        if (count < 2) return;

        uint256 maxCounters = bound(batchSizeSeed, 1, MAX_BATCH_COUNTERS);
        (uint256 primaryId, uint256[] memory counterIds) =
            _buildValidBatch(primarySeed, counterSeed, count, maxCounters);
        if (counterIds.length == 0) return;

        Order memory primaryPre = EXCHANGE.getOrder(primaryId);
        Order[] memory countersPre = new Order[](counterIds.length);
        for (uint256 i = 0; i < counterIds.length; ++i) {
            countersPre[i] = EXCHANGE.getOrder(counterIds[i]);
        }

        vm.prank(KEEPER);
        EXCHANGE.matchOrdersBatch(primaryId, counterIds, block.timestamp);

        _syncMatchedOrder(primaryPre);
        for (uint256 i = 0; i < countersPre.length; ++i) {
            _syncMatchedOrder(countersPre[i]);
        }
    }

    /// @notice Advances block timestamp to exercise price curves and order expiries.
    function warpTime(uint256 deltaSeed) external {
        vm.warp(block.timestamp + bound(deltaSeed, 1, MAX_WARP_DELTA));
    }

    /// @notice Updates protocol fee bps within the 5% cap as the exchange owner.
    function setProtocolFee(uint256 feeBpsSeed) external {
        uint256 feeBps = bound(feeBpsSeed, 0, MAX_FEE_BPS);
        vm.prank(EXCHANGE.owner());
        EXCHANGE.setProtocolFee(TREASURY, feeBps);
    }

    /// @notice Toggles exchange pause state (~20% pause, ~80% unpause) and probes paused guards.
    function togglePause(uint256 pauseSeed) external {
        vm.prank(EXCHANGE.owner());
        if (pauseSeed % 5 == 0) {
            EXCHANGE.pause();
            _probePausedOperations();
        } else {
            EXCHANGE.unpause();
        }
    }

    function _probePausedOperations() private {
        address maker = _makers[0];
        if (TOKEN_A.balanceOf(maker) > 0) {
            vm.prank(maker);
            try EXCHANGE.createOrder(
                address(TOKEN_A), address(TOKEN_B), 1, RAY, 0, 0, 0, 0, true
            ) returns (
                uint256
            ) {
                ++ghostPausedViolations;
            } catch (bytes memory reason) {
                _checkPausedRevert(reason);
            }
        }

        uint256 count = _activeOrderIds.length;
        if (count >= 2) {
            (uint256 buyId, uint256 sellId) = _findCrossingPair(0, 0, count);
            if (buyId != 0) {
                vm.prank(KEEPER);
                try EXCHANGE.matchOrders(buyId, sellId, block.timestamp) {
                    ++ghostPausedViolations;
                } catch (bytes memory reason) {
                    _checkPausedRevert(reason);
                }

                uint256[] memory counterIds = new uint256[](1);
                counterIds[0] = sellId;
                vm.prank(KEEPER);
                try EXCHANGE.matchOrdersBatch(buyId, counterIds, block.timestamp) {
                    ++ghostPausedViolations;
                } catch (bytes memory reason) {
                    _checkPausedRevert(reason);
                }
            }
        }
    }

    function _checkPausedRevert(bytes memory reason) private {
        if (keccak256(reason) != keccak256(abi.encodeWithSelector(ExchangePaused.selector))) {
            ++ghostPausedViolations;
        }
    }

    function _pairTokens(uint256 pairIdx, bool isBuy)
        private
        view
        returns (address tokenIn, address tokenOut)
    {
        address base;
        address quote;
        if (pairIdx == 0) {
            base = address(TOKEN_A);
            quote = address(TOKEN_B);
        } else if (pairIdx == 1) {
            base = address(WETH);
            quote = address(TOKEN_B);
        } else {
            base = address(USDC);
            quote = address(TOKEN_A);
        }
        return isBuy ? (base, quote) : (quote, base);
    }

    function _createSeedOrder(
        uint256 pairSeed,
        uint256 actorSeed,
        uint256 amountSeed,
        uint256 priceSeed,
        bool useNativeEth
    ) private {
        CreateOrderInput memory input = CreateOrderInput({
            actorSeed: actorSeed,
            pairSeed: pairSeed,
            isBuy: (actorSeed & 1) == 0,
            useNativeEth: useNativeEth,
            amountSeed: amountSeed,
            priceSeed: priceSeed,
            slopeSeed: 0,
            boundsSeed: 0,
            expirySeed: 0
        });
        (Order memory o, bool payWithNativeEth) = _prepareOrder(input);
        _submitOrder(o, payWithNativeEth);
    }

    function _submitOrder(Order memory o, bool payWithNativeEth) private {
        if (o.amountIn == 0) return;

        vm.prank(o.maker);
        uint256 orderId = EXCHANGE.createOrder{ value: payWithNativeEth ? o.amountIn : 0 }(
            o.tokenIn,
            o.tokenOut,
            o.amountIn,
            o.startPrice,
            o.slope,
            o.minPrice,
            o.maxPrice,
            o.expiry,
            o.isBuy
        );

        ++ghostOrdersCreated;
        ghostActiveRemaining[o.tokenIn] += o.amountIn;
        _addActiveOrder(orderId);
    }

    function _prepareOrder(CreateOrderInput memory input)
        private
        view
        returns (Order memory o, bool payWithNativeEth)
    {
        o.maker = _makers[input.actorSeed % _makers.length];
        o.isBuy = input.isBuy;
        o.active = true;
        o.createdAt = block.timestamp;

        uint256 pairIdx = input.pairSeed % 3;
        (o.tokenIn, o.tokenOut) = _pairTokens(pairIdx, input.isBuy);

        payWithNativeEth = input.useNativeEth && o.tokenIn == address(WETH) && o.maker != REJECTER;
        uint256 available =
            payWithNativeEth ? o.maker.balance : MockERC20(o.tokenIn).balanceOf(o.maker);
        if (available == 0) return (o, false);

        uint256 maxAmount = o.tokenIn == address(USDC) ? MAX_ORDER_AMOUNT_6 : MAX_ORDER_AMOUNT_18;
        o.amountIn = bound(input.amountSeed, 1, available < maxAmount ? available : maxAmount);
        o.remainingIn = o.amountIn;

        o.startPrice = _boundedStartPrice(pairIdx, input.isBuy, input.priceSeed);
        int256 maxSlope = pairIdx == 2 ? MAX_SLOPE_6 : MAX_SLOPE_18;
        o.slope = bound(input.slopeSeed, -maxSlope, maxSlope);

        (o.minPrice, o.maxPrice) = _boundedPriceBounds(o.startPrice, input.boundsSeed);
        o.expiry = input.expirySeed % 3 == 0
            ? 0
            : block.timestamp + bound(input.expirySeed, 1, MAX_EXPIRY_DELTA);
    }

    function _boundedStartPrice(uint256 pairIdx, bool isBuy, uint256 priceSeed)
        private
        pure
        returns (uint256)
    {
        uint256 bucket = priceSeed % 5;
        uint256 valSeed = priceSeed >> 3;
        if (pairIdx == 2) {
            // Pair 2 expresses price as usdc (6 dec) per tokenA (18 dec), centered at 1e15.
            if (bucket == 0) return bound(valSeed, 1e12, 1e14);
            if (bucket == 4) return bound(valSeed, 1e16, 1e18);
            return bound(valSeed, isBuy ? 9e14 : 5e14, isBuy ? 15e14 : 11e14);
        }
        if (bucket == 0) return bound(valSeed, 1e18, 1e24);
        if (bucket == 4) return bound(valSeed, 1e29, 1e33);
        return bound(valSeed, isBuy ? 9e26 : 5e26, isBuy ? 15e26 : 11e26);
    }

    function _boundedPriceBounds(uint256 startPrice, uint256 boundsSeed)
        private
        pure
        returns (uint256 minPrice, uint256 maxPrice)
    {
        uint256 mode = boundsSeed % 4;
        if (mode == 0) return (0, 0);
        if (mode == 1) return (startPrice / 2, 0);
        if (mode == 2) return (0, startPrice * 2);
        return (startPrice / 2, startPrice * 2);
    }

    function _findCrossingPair(uint256 buySeed, uint256 sellSeed, uint256 count)
        private
        view
        returns (uint256 buyId, uint256 sellId)
    {
        uint256 buyStart = buySeed % count;
        uint256 sellStart = sellSeed % count;
        for (uint256 i = 0; i < count; ++i) {
            uint256 candidateBuyId = _activeOrderIds[(buyStart + i) % count];
            Order memory buy = EXCHANGE.getOrder(candidateBuyId);
            if (!buy.isBuy) continue;

            for (uint256 j = 0; j < count; ++j) {
                uint256 candidateSellId = _activeOrderIds[(sellStart + j) % count];
                if (candidateSellId == candidateBuyId) continue;
                Order memory sell = EXCHANGE.getOrder(candidateSellId);
                if (sell.isBuy) continue;

                (bool ok,,,,,) = _canMatch(buy, sell, buy.remainingIn, sell.remainingIn);
                if (ok) return (candidateBuyId, candidateSellId);
            }
        }
        return (0, 0);
    }

    function _buildValidBatch(
        uint256 primarySeed,
        uint256 counterSeed,
        uint256 count,
        uint256 maxCounters
    ) private view returns (uint256 primaryId, uint256[] memory counterIds) {
        uint256 primaryStart = primarySeed % count;
        uint256 counterStart = counterSeed % count;

        for (uint256 p = 0; p < count; ++p) {
            uint256 candPrimaryId = _activeOrderIds[(primaryStart + p) % count];
            Order memory primary = EXCHANGE.getOrder(candPrimaryId);

            uint256[] memory temp = new uint256[](maxCounters);
            uint256 found = 0;
            uint256 simPrimaryRem = primary.remainingIn;
            bool simPrimaryActive = true;

            for (uint256 c = 0; c < count && found < maxCounters && simPrimaryActive; ++c) {
                uint256 candCounterId = _activeOrderIds[(counterStart + c) % count];
                if (candCounterId == candPrimaryId) continue;

                Order memory counter = EXCHANGE.getOrder(candCounterId);
                if (counter.isBuy == primary.isBuy) continue;

                (
                    bool ok,
                    uint256 newBuyRem,
                    uint256 newSellRem,
                    bool buyFilled,
                    bool sellFilled,
                    uint256 dustRefund
                ) = primary.isBuy
                    ? _canMatch(primary, counter, simPrimaryRem, counter.remainingIn)
                    : _canMatch(counter, primary, counter.remainingIn, simPrimaryRem);

                if (!ok) continue;

                temp[found++] = candCounterId;
                if (primary.isBuy) {
                    simPrimaryRem = newBuyRem;
                    if (buyFilled || dustRefund > 0) simPrimaryActive = false;
                } else {
                    simPrimaryRem = newSellRem;
                    if (sellFilled) simPrimaryActive = false;
                }
            }

            if (found > 0) {
                counterIds = new uint256[](found);
                for (uint256 k = 0; k < found; ++k) {
                    counterIds[k] = temp[k];
                }
                return (candPrimaryId, counterIds);
            }
        }
        return (0, new uint256[](0));
    }

    function _canMatch(
        Order memory buy,
        Order memory sell,
        uint256 buyRemaining,
        uint256 sellRemaining
    )
        private
        view
        returns (
            bool ok,
            uint256 newBuyRem,
            uint256 newSellRem,
            bool buyFilled,
            bool sellFilled,
            uint256 dustRefund
        )
    {
        if (!buy.active || !sell.active) return (false, 0, 0, false, false, 0);
        if (buy.expiry != 0 && block.timestamp > buy.expiry) return (false, 0, 0, false, false, 0);
        if (sell.expiry != 0 && block.timestamp > sell.expiry) {
            return (false, 0, 0, false, false, 0);
        }
        if (!buy.isBuy || sell.isBuy) return (false, 0, 0, false, false, 0);
        if (buy.tokenOut != sell.tokenIn || buy.tokenIn != sell.tokenOut) {
            return (false, 0, 0, false, false, 0);
        }
        if (buy.maker == sell.maker) return (false, 0, 0, false, false, 0);
        if (!PriceCurve.isMatchable(buy, sell, block.timestamp)) {
            return (false, 0, 0, false, false, 0);
        }

        uint256 sPrice = PriceCurve.settlementPrice(buy, sell, block.timestamp);
        if (sPrice == 0) return (false, 0, 0, false, false, 0);

        uint256 execQty = sellRemaining;
        if (!MathUtils.mulGte(buyRemaining, RAY, sellRemaining, sPrice)) {
            execQty = MathUtils.mulDiv(buyRemaining, RAY, sPrice);
        }

        uint256 notional = MathUtils.mulDiv(execQty, sPrice, RAY);
        if (notional == 0) return (false, 0, 0, false, false, 0);
        if (mulmod(execQty, sPrice, RAY) != 0) ++notional;

        newBuyRem = buyRemaining - notional;
        uint256 minBuyPrice = buy.slope >= 0
            ? PriceCurve.currentPriceAtTime(buy, block.timestamp)
            : (buy.expiry != 0 ? PriceCurve.currentPriceAtTime(buy, buy.expiry) : buy.minPrice);
        uint256 minSettlementPrice = minBuyPrice / 2;
        if (
            newBuyRem > 0 && minSettlementPrice > RAY
                && MathUtils.mulDiv(newBuyRem, RAY, minSettlementPrice) == 0
        ) {
            dustRefund = newBuyRem;
            buyFilled = true;
            newBuyRem = 0;
        } else {
            buyFilled = newBuyRem == 0;
        }

        newSellRem = sellRemaining - execQty;
        sellFilled = newSellRem == 0;
        return (true, newBuyRem, newSellRem, buyFilled, sellFilled, dustRefund);
    }

    function _syncMatchedOrder(Order memory pre) private {
        Order memory post = EXCHANGE.getOrder(pre.id);
        if (!post.active) {
            ghostActiveRemaining[pre.tokenIn] -= pre.remainingIn;
            ghostEverInactive[pre.id] = true;
            _removeActiveOrder(pre.id);
            ++ghostOrdersFilled;
        } else {
            assertLe(post.remainingIn, pre.remainingIn, "remainingIn increased after match");
            ghostActiveRemaining[pre.tokenIn] -= (pre.remainingIn - post.remainingIn);
        }
    }

    function _addActiveOrder(uint256 orderId) private {
        _activeOrderIds.push(orderId);
        _activeIndexPlusOne[orderId] = _activeOrderIds.length;
    }

    function _removeActiveOrder(uint256 orderId) private {
        uint256 indexPlusOne = _activeIndexPlusOne[orderId];
        if (indexPlusOne == 0) return;

        uint256 index = indexPlusOne - 1;
        uint256 lastIndex = _activeOrderIds.length - 1;
        if (index != lastIndex) {
            uint256 movedId = _activeOrderIds[lastIndex];
            _activeOrderIds[index] = movedId;
            _activeIndexPlusOne[movedId] = index + 1;
        }
        _activeOrderIds.pop();
        delete _activeIndexPlusOne[orderId];
    }
}

contract WindmillExchangeInvariantTest is Test {
    uint256 private constant INITIAL_ERC20_PER_MAKER = 1_000_000_000e18;
    uint256 private constant INITIAL_USDC_PER_MAKER = 1_000_000_000e6;
    uint256 private constant INITIAL_ETH_PER_MAKER = 1_000_000e18;
    uint256 private constant MAX_FEE_BPS = 500;
    uint256 private constant PAGINATION_LIMIT = 3;

    WindmillExchange public exchange;
    WindmillExchangeHandler public handler;
    MockERC20 public tokenA;
    MockERC20 public tokenB;
    MockERC20 public usdc;
    MockERC20 public weth;

    address public alice;
    address public bob;
    address public charlie;
    address public rejecter;
    address public keeper;
    address public treasury;

    mapping(address => uint256) private _initialSystemTokenSupply;
    uint256 private _initialSystemEthPlusWeth;

    /// @notice Deploys exchange, tokens, actors, and handler for stateful invariant fuzzing.
    function setUp() public {
        tokenA = new MockERC20("Token A", "TKNA", 18);
        tokenB = new MockERC20("Token B", "TKNB", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);

        exchange = new WindmillExchange(address(weth));

        alice = makeAddr("alice");
        bob = makeAddr("bob");
        charlie = makeAddr("charlie");
        rejecter = address(new InvariantRejectETHReceiver());
        keeper = makeAddr("keeper");
        treasury = makeAddr("treasury");

        address[4] memory makers = [alice, bob, charlie, rejecter];
        for (uint256 i = 0; i < makers.length; ++i) {
            address maker = makers[i];
            tokenA.mint(maker, INITIAL_ERC20_PER_MAKER);
            tokenB.mint(maker, INITIAL_ERC20_PER_MAKER);
            usdc.mint(maker, INITIAL_USDC_PER_MAKER);

            if (maker == rejecter) {
                vm.deal(address(this), INITIAL_ETH_PER_MAKER);
                weth.deposit{ value: INITIAL_ETH_PER_MAKER }();
                assertTrue(weth.transfer(maker, INITIAL_ETH_PER_MAKER));
            } else {
                vm.deal(maker, 2 * INITIAL_ETH_PER_MAKER);
                vm.prank(maker);
                weth.deposit{ value: INITIAL_ETH_PER_MAKER }();
            }

            vm.startPrank(maker);
            tokenA.approve(address(exchange), type(uint256).max);
            tokenB.approve(address(exchange), type(uint256).max);
            usdc.approve(address(exchange), type(uint256).max);
            weth.approve(address(exchange), type(uint256).max);
            vm.stopPrank();
        }

        _initialSystemTokenSupply[address(tokenA)] = INITIAL_ERC20_PER_MAKER * 4;
        _initialSystemTokenSupply[address(tokenB)] = INITIAL_ERC20_PER_MAKER * 4;
        _initialSystemTokenSupply[address(usdc)] = INITIAL_USDC_PER_MAKER * 4;
        _initialSystemEthPlusWeth = _totalEthAndWeth();

        handler = new WindmillExchangeHandler(
            exchange, tokenA, tokenB, usdc, weth, makers, keeper, treasury
        );

        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = WindmillExchangeHandler.createOrder.selector;
        selectors[1] = WindmillExchangeHandler.createCounterOrder.selector;
        selectors[2] = WindmillExchangeHandler.cancelOrder.selector;
        selectors[3] = WindmillExchangeHandler.matchOrders.selector;
        selectors[4] = WindmillExchangeHandler.matchOrdersBatch.selector;
        selectors[5] = WindmillExchangeHandler.warpTime.selector;
        selectors[6] = WindmillExchangeHandler.setProtocolFee.selector;
        selectors[7] = WindmillExchangeHandler.togglePause.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    /// @notice Exchange balances match active escrowed remainingIn and never hold unwrapped ETH.
    function invariant_tokenAndEthSolvency() public view {
        uint256 total = exchange.totalOrders();
        uint256 sumA;
        uint256 sumB;
        uint256 sumUsdc;
        uint256 sumWeth;

        for (uint256 id = 1; id <= total; ++id) {
            Order memory o = exchange.getOrder(id);
            if (!o.active) continue;

            if (o.tokenIn == address(tokenA)) sumA += o.remainingIn;
            else if (o.tokenIn == address(tokenB)) sumB += o.remainingIn;
            else if (o.tokenIn == address(usdc)) sumUsdc += o.remainingIn;
            else if (o.tokenIn == address(weth)) sumWeth += o.remainingIn;
            else revert("unexpected order tokenIn");
        }

        assertEq(sumA, handler.ghostActiveRemaining(address(tokenA)), "ghost mismatch: tokenA");
        assertEq(sumB, handler.ghostActiveRemaining(address(tokenB)), "ghost mismatch: tokenB");
        assertEq(sumUsdc, handler.ghostActiveRemaining(address(usdc)), "ghost mismatch: usdc");
        assertEq(sumWeth, handler.ghostActiveRemaining(address(weth)), "ghost mismatch: weth");

        assertEq(tokenA.balanceOf(address(exchange)), sumA, "insolvent: tokenA");
        assertEq(tokenB.balanceOf(address(exchange)), sumB, "insolvent: tokenB");
        assertEq(usdc.balanceOf(address(exchange)), sumUsdc, "insolvent: usdc");
        assertEq(weth.balanceOf(address(exchange)), sumWeth, "insolvent: weth");
        assertEq(address(exchange).balance, 0, "exchange holds unwrapped ETH");
    }

    /// @notice Total ERC20 tokens and ETH+WETH across all participants remain strictly conserved.
    function invariant_systemBalanceConservation() public view {
        assertEq(
            _totalTokenBalance(address(tokenA)),
            _initialSystemTokenSupply[address(tokenA)],
            "tokenA supply leaked"
        );
        assertEq(
            _totalTokenBalance(address(tokenB)),
            _initialSystemTokenSupply[address(tokenB)],
            "tokenB supply leaked"
        );
        assertEq(
            _totalTokenBalance(address(usdc)),
            _initialSystemTokenSupply[address(usdc)],
            "usdc supply leaked"
        );
        assertEq(_totalEthAndWeth(), _initialSystemEthPlusWeth, "ETH+WETH conservation broken");
        assertEq(address(weth).balance, weth.totalSupply(), "WETH ETH backing mismatch");
    }

    /// @notice OrderStorage and PairStorage pagination remain consistent across creates, fills, and cancels.
    function invariant_orderAndPairStorageConsistency() public view {
        uint256 total = exchange.totalOrders();
        assertEq(total, handler.ghostOrdersCreated(), "totalOrders mismatch");

        uint256 activeCount;
        for (uint256 id = 1; id <= total; ++id) {
            Order memory o = exchange.getOrder(id);
            assertEq(o.id, id, "order id mismatch");
            assertTrue(o.maker != address(0), "zero maker");
            assertTrue(o.tokenIn != address(0) && o.tokenOut != address(0), "zero token");
            assertTrue(o.tokenIn != o.tokenOut, "same token");
            assertGt(o.amountIn, 0, "zero amountIn");
            assertLe(o.remainingIn, o.amountIn, "remainingIn exceeds amountIn");

            if (o.active) {
                ++activeCount;
                assertGt(o.remainingIn, 0, "active order has zero remainingIn");
                assertFalse(handler.ghostEverInactive(id), "inactive order reopened");
            }
        }

        assertEq(
            activeCount + handler.ghostOrdersCancelled() + handler.ghostOrdersFilled(),
            total,
            "order lifecycle count mismatch"
        );

        _verifyPairPagination(address(tokenA), address(tokenB), total);
        _verifyPairPagination(address(weth), address(tokenB), total);
        _verifyPairPagination(address(usdc), address(tokenA), total);
    }

    /// @notice Protocol fee bounds and pause gating invariants hold unconditionally.
    function invariant_protocolAndPauseConsistency() public view {
        uint256 feeBps = exchange.protocolFeeBps();
        assertLe(feeBps, MAX_FEE_BPS, "protocolFeeBps exceeded cap");
        if (feeBps > 0) {
            assertTrue(exchange.treasury() != address(0), "non-zero fee with zero treasury");
        }
        assertEq(handler.ghostPausedViolations(), 0, "paused operation succeeded or wrong revert");
    }

    function _verifyPairPagination(address t0, address t1, uint256 total) private view {
        uint256 slotCount = exchange.getPairSlotCount(t0, t1);
        assertEq(slotCount, exchange.getPairSlotCount(t1, t0), "asymmetric pair slot count");
        assertEq(exchange.getOrdersByPair(t0, t1, slotCount, PAGINATION_LIMIT).length, 0);
        assertEq(exchange.getOrdersByPair(t0, t1, 0, 0).length, 0);

        uint256 expectedActiveCount;
        for (uint256 id = 1; id <= total; ++id) {
            Order memory o = exchange.getOrder(id);
            if (o.active && _belongsToPair(o, t0, t1)) ++expectedActiveCount;
        }

        uint256 collectedCount;
        uint256 lastSeenId;
        for (uint256 cursor = 0; cursor < slotCount; cursor += PAGINATION_LIMIT) {
            uint256[] memory page = exchange.getOrdersByPair(t0, t1, cursor, PAGINATION_LIMIT);
            for (uint256 i = 0; i < page.length; ++i) {
                uint256 id = page[i];
                assertGt(id, lastSeenId, "paginated order ids not strictly increasing");
                lastSeenId = id;

                Order memory o = exchange.getOrder(id);
                assertTrue(o.active, "inactive order returned by getOrdersByPair");
                assertTrue(_belongsToPair(o, t0, t1), "wrong pair order returned");
                ++collectedCount;
            }
        }

        assertEq(collectedCount, expectedActiveCount, "paginated open count mismatch");
    }

    function _belongsToPair(Order memory o, address t0, address t1) private pure returns (bool) {
        return (o.tokenIn == t0 && o.tokenOut == t1) || (o.tokenIn == t1 && o.tokenOut == t0);
    }

    function _totalTokenBalance(address token) private view returns (uint256 sum) {
        MockERC20 t = MockERC20(token);
        sum = t.balanceOf(address(exchange)) + t.balanceOf(alice) + t.balanceOf(bob)
            + t.balanceOf(charlie) + t.balanceOf(rejecter) + t.balanceOf(keeper)
            + t.balanceOf(treasury);
    }

    function _totalEthAndWeth() private view returns (uint256 sum) {
        address[7] memory holders =
            [address(exchange), alice, bob, charlie, rejecter, keeper, treasury];
        for (uint256 i = 0; i < holders.length; ++i) {
            sum += holders[i].balance + weth.balanceOf(holders[i]);
        }
    }
}
