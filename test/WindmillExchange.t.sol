// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { Test } from "forge-std/Test.sol";
import { WindmillExchange } from "../src/core/WindmillExchange.sol";
import { IWindmillExchange } from "../src/interfaces/IWindmillExchange.sol";
import { MockERC20 as DecimalMockERC20 } from "../src/mocks/MockERC20.sol";
import { Order } from "../src/types/OrderTypes.sol";
import { MathUtils } from "../src/libraries/MathUtils.sol";
import {
    ZeroAddress,
    SameToken,
    ZeroAmount,
    ZeroStartPrice,
    InvalidExpiry,
    InvalidPriceBounds,
    SlopeOverflow,
    NotMaker,
    OrderInactive,
    OrderExpired,
    SelfMatch,
    OrdersNotMatchable,
    PairMismatch,
    ZeroSettlementPrice,
    UnsupportedTokenBehavior,
    NotOwner,
    ExchangePaused,
    InvalidProtocolFee,
    MismatchedValue,
    NativeEthNotSupported,
    EthTransferFailed,
    KeeperDeadlineExpired,
    EmptyCounterOrders
} from "../src/core/WindmillExchange.sol";
import { OrderNotFound } from "../src/storage/OrderStorage.sol";

contract MockERC20 {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory _name, string memory _symbol) {
        name = _name;
        symbol = _symbol;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
        emit Transfer(address(0), to, amount);
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "insufficient");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(balanceOf[from] >= amount, "insufficient");
        if (allowance[from][msg.sender] != type(uint256).max) {
            require(allowance[from][msg.sender] >= amount, "allowance");
            allowance[from][msg.sender] -= amount;
        }
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }
}

contract FeeToken {
    function transferFrom(address, address, uint256) external pure returns (bool) {
        return true;
    }

    function balanceOf(address) external pure returns (uint256) {
        return 0;
    }
}

contract MockWETH is MockERC20 {
    constructor() MockERC20("Wrapped Ether", "WETH") { }

    fallback() external payable {
        deposit();
    }

    receive() external payable {
        deposit();
    }

    function deposit() public payable {
        balanceOf[msg.sender] += msg.value;
        totalSupply += msg.value;
        emit Transfer(address(0), msg.sender, msg.value);
    }

    function withdraw(uint256 amount) public {
        require(balanceOf[msg.sender] >= amount, "insufficient balance");
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        emit Transfer(msg.sender, address(0), amount);
        (bool success,) = msg.sender.call{ value: amount }("");
        require(success, "ETH transfer failed");
    }
}

contract RejectETHReceiver {
    function approveToken(address token, address spender) external {
        MockERC20(token).approve(spender, type(uint256).max);
    }

    function createOrder(
        WindmillExchange exchange,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 startPrice,
        bool isBuy
    ) external returns (uint256) {
        return exchange.createOrder(tokenIn, tokenOut, amountIn, startPrice, 0, 0, 0, 0, isBuy);
    }

    receive() external payable {
        revert("ETH not accepted");
    }
}

contract WindmillExchangeTest is Test {
    uint256 internal constant RAY = 1e27;
    /// @dev 2^229 * RAY is a multiple of 2^256, so its low 256 bits are zero. A comparison of
    ///      truncated products would say the buyer can't afford the sell and take the wrong branch.
    uint256 private constant HUGE_BUY = 2 ** 229;

    WindmillExchange internal exchange;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    MockWETH internal weth;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        weth = new MockWETH();
        exchange = new WindmillExchange(address(weth));
        tokenA = new MockERC20("TokenA", "TKNA");
        tokenB = new MockERC20("TokenB", "TKNB");

        tokenA.mint(alice, 1_000_000 ether);
        tokenB.mint(bob, 1_000_000 ether);
        weth.mint(alice, 1_000_000 ether);
        deal(alice, 1_000_000 ether);
        deal(bob, 1_000_000 ether);

        vm.prank(alice);
        tokenA.approve(address(exchange), type(uint256).max);
        vm.prank(alice);
        tokenB.approve(address(exchange), type(uint256).max);
        vm.prank(alice);
        weth.approve(address(exchange), type(uint256).max);
        vm.prank(bob);
        tokenA.approve(address(exchange), type(uint256).max);
        vm.prank(bob);
        tokenB.approve(address(exchange), type(uint256).max);
        vm.prank(bob);
        weth.approve(address(exchange), type(uint256).max);
    }

    // Helpers

    /// @dev Alice buys tokenB with tokenA.  tokenIn=tokenA, tokenOut=tokenB.
    function _createBuyOrder(
        address maker,
        uint256 amountIn,
        uint256 startPrice,
        int256 slope,
        uint256 expiry
    ) internal returns (uint256) {
        vm.prank(maker);
        return exchange.createOrder(
            address(tokenA), address(tokenB), amountIn, startPrice, slope, 0, 0, expiry, true
        );
    }

    /// @dev Bob sells tokenB for tokenA.  tokenIn=tokenB, tokenOut=tokenA.
    function _createSellOrder(
        address maker,
        uint256 amountIn,
        uint256 startPrice,
        int256 slope,
        uint256 expiry
    ) internal returns (uint256) {
        vm.prank(maker);
        return exchange.createOrder(
            address(tokenB), address(tokenA), amountIn, startPrice, slope, 0, 0, expiry, false
        );
    }

    // createOrder — success

    function test_createBuyOrder_success() public {
        uint256 amount = 1000 ether;
        uint256 startPrice = 2 * RAY;

        vm.expectEmit(true, true, true, true);
        emit IWindmillExchange.OrderCreated(
            1, alice, address(tokenA), address(tokenB), amount, true
        );

        uint256 id = _createBuyOrder(alice, amount, startPrice, 0, 0);

        assertEq(id, 1);

        Order memory o = exchange.getOrder(id);
        assertEq(o.maker, alice);
        assertEq(o.tokenIn, address(tokenA));
        assertEq(o.tokenOut, address(tokenB));
        assertEq(o.amountIn, amount);
        assertEq(o.remainingIn, amount);
        assertEq(o.startPrice, startPrice);
        assertTrue(o.isBuy);
        assertTrue(o.active);

        assertEq(tokenA.balanceOf(address(exchange)), amount);
        assertEq(tokenA.balanceOf(alice), 1_000_000 ether - amount);
    }

    function test_createSellOrder_success() public {
        uint256 amount = 500 ether;
        uint256 id = _createSellOrder(bob, amount, 2 * RAY, 0, 0);

        Order memory o = exchange.getOrder(id);
        assertFalse(o.isBuy);
        assertEq(o.tokenIn, address(tokenB));
        assertEq(o.tokenOut, address(tokenA));
        assertEq(tokenB.balanceOf(address(exchange)), amount);
    }

    function test_createOrder_withExpiry() public {
        uint256 expiry = block.timestamp + 1 days;
        uint256 id = _createBuyOrder(alice, 100 ether, RAY, 0, expiry);
        assertEq(exchange.getOrder(id).expiry, expiry);
    }

    function test_createOrder_withSlope() public {
        int256 slope = int256(RAY / 1000);
        uint256 id = _createBuyOrder(alice, 100 ether, RAY, slope, 0);
        assertEq(exchange.getOrder(id).slope, slope);
    }

    function test_ordersByPair_registered() public {
        _createBuyOrder(alice, 100 ether, RAY, 0, 0);
        _createSellOrder(bob, 100 ether, RAY, 0, 0);
        assertEq(
            exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, type(uint256).max).length,
            2
        );
    }

    // createOrder — reverts

    function test_createOrder_revert_zeroTokenIn() public {
        vm.prank(alice);
        vm.expectRevert(ZeroAddress.selector);
        exchange.createOrder(address(0), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true);
    }

    function test_createOrder_revert_zeroTokenOut() public {
        vm.prank(alice);
        vm.expectRevert(ZeroAddress.selector);
        exchange.createOrder(address(tokenA), address(0), 100 ether, RAY, 0, 0, 0, 0, true);
    }

    function test_createOrder_revert_sameToken() public {
        vm.prank(alice);
        vm.expectRevert(SameToken.selector);
        exchange.createOrder(address(tokenA), address(tokenA), 100 ether, RAY, 0, 0, 0, 0, true);
    }

    function test_createOrder_revert_zeroAmount() public {
        vm.prank(alice);
        vm.expectRevert(ZeroAmount.selector);
        exchange.createOrder(address(tokenA), address(tokenB), 0, RAY, 0, 0, 0, 0, true);
    }

    function test_createOrder_revert_zeroStartPrice() public {
        vm.prank(alice);
        vm.expectRevert(ZeroStartPrice.selector);
        exchange.createOrder(address(tokenA), address(tokenB), 100 ether, 0, 0, 0, 0, 0, true);
    }

    function test_createOrder_revert_expiryInPast() public {
        vm.warp(1000);
        vm.prank(alice);
        vm.expectRevert(InvalidExpiry.selector);
        exchange.createOrder(address(tokenA), address(tokenB), 100 ether, RAY, 0, 0, 0, 999, true);
    }

    function test_createOrder_revert_slopeOverflow() public {
        vm.prank(alice);
        vm.expectRevert(SlopeOverflow.selector);
        exchange.createOrder(
            address(tokenA), address(tokenB), 100 ether, RAY, type(int128).max, 0, 0, 0, true
        );
    }

    function test_createOrder_revert_invalidPriceBounds() public {
        vm.prank(alice);
        vm.expectRevert(InvalidPriceBounds.selector);
        exchange.createOrder(
            address(tokenA), address(tokenB), 100 ether, RAY, 0, 2 * RAY, RAY, 0, true
        );
    }

    // cancelOrder

    function test_cancelOrder_success() public {
        uint256 amount = 200 ether;
        uint256 id = _createBuyOrder(alice, amount, RAY, 0, 0);
        uint256 balBefore = tokenA.balanceOf(alice);

        vm.expectEmit(true, true, false, true);
        emit IWindmillExchange.OrderCancelled(id, alice, amount);

        vm.prank(alice);
        exchange.cancelOrder(id);

        assertFalse(exchange.getOrder(id).active);
        assertEq(tokenA.balanceOf(alice), balBefore + amount);
        assertEq(
            exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, type(uint256).max).length,
            0
        );
    }

    function test_cancelOrder_updatesPairIndex() public {
        uint256 first = _createBuyOrder(alice, 10 ether, RAY, 0, 0);
        uint256 middle = _createBuyOrder(alice, 20 ether, RAY, 0, 0);
        uint256 last = _createBuyOrder(alice, 30 ether, RAY, 0, 0);

        // Cancelling the middle order moves the last order into its position.
        vm.prank(alice);
        exchange.cancelOrder(middle);

        uint256[] memory orders = exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, 10);

        assertEq(orders.length, 2);
        assertEq(orders[0], first);
        assertEq(orders[1], last);

        // Cancelling the moved order exercises its updated pair index.
        vm.prank(alice);
        exchange.cancelOrder(last);

        orders = exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, 10);

        assertEq(orders.length, 1);
        assertEq(orders[0], first);
    }

    function test_cancelOrder_revert_notMaker() public {
        uint256 id = _createBuyOrder(alice, 100 ether, RAY, 0, 0);
        vm.prank(bob);
        vm.expectRevert(NotMaker.selector);
        exchange.cancelOrder(id);
    }

    function test_cancelOrder_revert_alreadyInactive() public {
        uint256 id = _createBuyOrder(alice, 100 ether, RAY, 0, 0);
        vm.prank(alice);
        exchange.cancelOrder(id);
        vm.prank(alice);
        vm.expectRevert(OrderInactive.selector);
        exchange.cancelOrder(id);
    }

    function test_cancelOrder_revert_orderNotFound() public {
        vm.prank(alice);
        vm.expectRevert(OrderNotFound.selector);
        exchange.cancelOrder(999);
    }

    function test_getOrder_revert_orderNotFound() public {
        vm.expectRevert(OrderNotFound.selector);
        exchange.getOrder(999);
    }

    // matchOrders — success (full fill)

    /// @dev Equal amounts at same price → both orders fully filled.
    ///      buyPrice == sellPrice → hasCrossed == true, settlementPrice == startPrice.
    ///      When an order is fully filled, _deactivateOrder is called (not _updateRemainingIn),
    ///      so `remainingIn` in storage is unchanged — test checks active==false instead.
    function test_matchOrders_success_fullFill() public {
        uint256 price = RAY; // 1 tokenA per tokenB
        uint256 amount = 100 ether;

        // At price = 1 RAY, 100 tokenA buys exactly 100 tokenB.
        uint256 buyId = _createBuyOrder(alice, amount, price, 0, 0); // pays tokenA
        uint256 sellId = _createSellOrder(bob, amount, price, 0, 0); // pays tokenB

        uint256 aliceTokenBBefore = tokenB.balanceOf(alice);
        uint256 bobTokenABefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        // Both orders should be deactivated (fully filled)
        assertFalse(exchange.getOrder(buyId).active, "buy should be inactive");
        assertFalse(exchange.getOrder(sellId).active, "sell should be inactive");

        // Alice should have received tokenB (filledAsset from sell order)
        assertGt(tokenB.balanceOf(alice), aliceTokenBBefore, "alice should receive tokenB");
        // Bob should have received tokenA (paymentOwed from buy order)
        assertGt(tokenA.balanceOf(bob), bobTokenABefore, "bob should receive tokenA");

        // Pair should have no active orders
        assertEq(
            exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, type(uint256).max).length,
            0
        );
    }

    /// @dev Prices use raw quote units per raw base unit, scaled by RAY. The buy order pays the
    ///      quote token and receives the base token, so 3000 USDC (6 decimals) per WETH
    ///      (18 decimals) is 3e18, not 3000e27.
    function test_matchOrders_success_mixedDecimalsNormalizedPrice() public {
        DecimalMockERC20 base = new DecimalMockERC20("Wrapped Ether", "WETH", 18);
        DecimalMockERC20 quote = new DecimalMockERC20("USD Coin", "USDC", 6);
        uint256 baseAmount = 1e18;
        uint256 quoteAmount = 3_000e6;
        uint256 normalizedPrice = (quoteAmount * RAY) / baseAmount;
        assertEq(normalizedPrice, 3e18, "price should account for the 12-decimal gap");

        quote.mint(alice, quoteAmount);
        base.mint(bob, baseAmount);
        vm.prank(alice);
        quote.approve(address(exchange), type(uint256).max);
        vm.prank(bob);
        base.approve(address(exchange), type(uint256).max);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder(
            address(quote), address(base), quoteAmount, normalizedPrice, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(base), address(quote), baseAmount, normalizedPrice, 0, 0, 0, 0, false
        );

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        uint256 keeperFee = quoteAmount / 1000;
        assertEq(base.balanceOf(alice), baseAmount, "buyer should receive 1 WETH");
        assertEq(quote.balanceOf(bob), quoteAmount - keeperFee, "seller should receive 2997 USDC");
        assertEq(quote.balanceOf(address(this)), keeperFee, "keeper should receive 3 USDC");
        assertEq(base.balanceOf(address(exchange)), 0, "exchange should release all WETH");
        assertEq(quote.balanceOf(address(exchange)), 0, "exchange should release all USDC");
        assertFalse(exchange.getOrder(buyId).active, "buy should be inactive");
        assertFalse(exchange.getOrder(sellId).active, "sell should be inactive");
    }

    // matchOrders — partial fills

    /// @dev Buy order is smaller than sell order → buy fully fills, sell is partial.
    function test_matchOrders_partialFill_buySmaller() public {
        uint256 price = RAY;
        uint256 buyAmt = 50 ether; // buyer deposits 50 tokenA
        uint256 sellAmt = 100 ether; // seller deposits 100 tokenB

        uint256 buyId = _createBuyOrder(alice, buyAmt, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, sellAmt, price, 0, 0);

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        Order memory buyOrder = exchange.getOrder(buyId);
        Order memory sellOrder = exchange.getOrder(sellId);

        // Buy fully consumed — deactivated (remainingIn in storage is unchanged;
        // _updateRemainingIn is only called for partial fills)
        assertFalse(buyOrder.active, "buy should be inactive after full fill");

        // Sell still active with reduced remaining
        assertTrue(sellOrder.active, "sell should still be active");
        assertLt(sellOrder.remainingIn, sellAmt, "sell.remainingIn should have decreased");
        assertGt(sellOrder.remainingIn, 0, "sell.remainingIn should not be 0 yet");

        // Alice received tokenB
        assertGt(tokenB.balanceOf(alice), 0, "alice should receive some tokenB");
        // Bob received tokenA
        assertGt(tokenA.balanceOf(bob), 0, "bob should receive some tokenA");
    }

    /// @dev Sell order is smaller than buy order → sell fully fills, buy is partial.
    ///      When fully filled, _deactivateOrder is called but _updateRemainingIn is NOT.
    function test_matchOrders_partialFill_sellSmaller() public {
        uint256 price = RAY;
        uint256 buyAmt = 100 ether; // buyer deposits 100 tokenA
        uint256 sellAmt = 40 ether; // seller deposits 40 tokenB

        uint256 buyId = _createBuyOrder(alice, buyAmt, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, sellAmt, price, 0, 0);

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        Order memory buyOrder = exchange.getOrder(buyId);
        Order memory sellOrder = exchange.getOrder(sellId);

        // Sell fully consumed — deactivated
        assertFalse(sellOrder.active, "sell should be inactive after full fill");

        // Buy still active with reduced remaining
        assertTrue(buyOrder.active, "buy should still be active");
        assertLt(buyOrder.remainingIn, buyAmt, "buy.remainingIn should have decreased");
        assertGt(buyOrder.remainingIn, 0, "buy.remainingIn should not be 0 yet");
    }

    function test_matchOrders_revert_expired() public {
        vm.warp(1000);
        uint256 expiry = 1500;
        uint256 price = RAY;

        uint256 buyId = _createBuyOrder(alice, 100 ether, price, 0, expiry);
        uint256 sellId = _createSellOrder(bob, 100 ether, price, 0, 0);

        // Advance past expiry
        vm.warp(expiry + 1);
        vm.expectRevert(OrderExpired.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);
    }

    /// @notice Reverts with KeeperDeadlineExpired when matchOrders is called past the keeper deadline.
    function test_matchOrders_revert_keeperDeadlineExpired() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 100 ether, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, 100 ether, price, 0, 0);

        vm.warp(100);
        vm.expectRevert(KeeperDeadlineExpired.selector);
        exchange.matchOrders(buyId, sellId, 99);
    }

    function test_matchOrders_revert_selfMatch() public {
        // Give alice tokenB as well so she can create both sides
        tokenB.mint(alice, 100 ether);
        vm.prank(alice);
        tokenB.approve(address(exchange), type(uint256).max);

        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 100 ether, price, 0, 0);

        // Alice creates the sell order too
        vm.prank(alice);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(tokenA), 100 ether, price, 0, 0, 0, 0, false
        );

        vm.expectRevert(SelfMatch.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);
    }

    function test_matchOrders_revert_noCross() public {
        // buyPrice (0.5 RAY) < sellPrice (2 RAY) → no crossing
        uint256 buyId = _createBuyOrder(alice, 100 ether, RAY / 2, 0, 0);
        uint256 sellId = _createSellOrder(bob, 100 ether, RAY * 2, 0, 0);

        vm.expectRevert(OrdersNotMatchable.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);
    }

    function test_matchOrders_revert_pairMismatch_wrongIsBuy() public {
        // A buy order matched against another buy order (sell.isBuy=true) triggers PairMismatch.
        uint256 buyId = _createBuyOrder(alice, 100 ether, RAY, 0, 0);

        // Bob creates another buy-side order (isBuy=true) to act as the "sell" argument
        tokenA.mint(bob, 100 ether);
        vm.prank(bob);
        tokenA.approve(address(exchange), type(uint256).max);
        vm.prank(bob);
        uint256 wrongSellId = exchange.createOrder(
            address(tokenA), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );

        vm.expectRevert(PairMismatch.selector);
        exchange.matchOrders(buyId, wrongSellId, block.timestamp + 1);
    }

    function test_matchOrders_revert_pairMismatch_differentTokens() public {
        // Introduce a third token to create a genuine pair mismatch
        MockERC20 tokenC = new MockERC20("TokenC", "TKNC");
        tokenC.mint(bob, 100 ether);
        vm.prank(bob);
        tokenC.approve(address(exchange), type(uint256).max);

        uint256 buyId = _createBuyOrder(alice, 100 ether, RAY, 0, 0);

        // Sell order for tokenC→tokenA instead of tokenB→tokenA
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenC), address(tokenA), 100 ether, RAY, 0, 0, 0, 0, false
        );

        vm.expectRevert(PairMismatch.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);
    }

    // matchOrders — settlement price direction
    //
    // A price is tokenA (what the buyer pays) per tokenB (what the buyer gets), scaled by RAY.
    // A buy price is the most the buyer will pay; a sell price is the least the seller accepts.

    /// @dev A buy order with a huge price must not take a resting sell order for almost nothing.
    function test_matchOrders_hugeBuyPriceCannotDrainSellOrder() public {
        uint256 sellId = _createSellOrder(bob, 100 ether, RAY, 0, 0); // at least 1 A per B

        address eve = makeAddr("eve");
        tokenA.mint(eve, 1);
        vm.startPrank(eve);
        tokenA.approve(address(exchange), type(uint256).max);
        uint256 buyId = exchange.createOrder(
            address(tokenA), address(tokenB), 1, 2 * (100 ether * RAY) - RAY, 0, 0, 0, 0, true
        );
        // 1 wei of tokenA cannot buy any tokenB at a price of ~1e20 A per B.
        vm.expectRevert(ZeroAmount.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp);
        vm.stopPrank();

        assertEq(exchange.getOrder(sellId).remainingIn, 100 ether, "sell order must be untouched");
    }

    /// @dev A sell order with a tiny price must not fill a resting buy order above its price.
    function test_matchOrders_tinySellPriceCannotOverchargeBuyOrder() public {
        // Alice pays at most 0.5 A per B, so 100 A must buy at least 200 B.
        uint256 buyId = _createBuyOrder(alice, 100 ether, RAY / 2, 0, 0);
        uint256 sellId = _createSellOrder(bob, 1000 ether, 1, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        exchange.matchOrders(buyId, sellId, block.timestamp);
        uint256 received = tokenB.balanceOf(alice) - aliceBBefore;

        // Settles at the midpoint, ~0.25 A per B, so Alice gets ~400 B for her 100 A.
        assertGe(received, 200 ether, "buyer paid more than her own price");
        assertApproxEqRel(received, 400 ether, 1e9);
        assertFalse(exchange.getOrder(buyId).active, "buy order should be fully filled");
    }

    /// @dev Reference 512-bit product built from 128-bit limbs, used to check `MathUtils.mulGte`.
    function _mul512Reference(uint256 a, uint256 b) private pure returns (uint256 hi, uint256 lo) {
        unchecked {
            uint256 a0 = a & type(uint128).max;
            uint256 a1 = a >> 128;
            uint256 b0 = b & type(uint128).max;
            uint256 b1 = b >> 128;
            uint256 low = a0 * b0;
            uint256 cross = a0 * b1;
            uint256 cross2 = a1 * b0;
            uint256 mid = cross + cross2;
            uint256 midCarry = mid < cross ? 1 : 0;
            lo = low + (mid << 128);
            uint256 loCarry = lo < low ? 1 : 0;
            hi = a1 * b1 + (mid >> 128) + (midCarry << 128) + loCarry;
        }
    }

    /// @dev `mulGte` must agree with a full 512-bit comparison for any inputs.
    function testFuzz_mulGte_matchesFullProductComparison(
        uint256 a,
        uint256 b,
        uint256 c,
        uint256 d
    ) public pure {
        (uint256 hi1, uint256 lo1) = _mul512Reference(a, b);
        (uint256 hi2, uint256 lo2) = _mul512Reference(c, d);
        bool expected = hi1 > hi2 || (hi1 == hi2 && lo1 >= lo2);
        assertEq(MathUtils.mulGte(a, b, c, d), expected);
    }

    /// @dev `mulGte` at zero, at the maximum, with equal products, and with equal high words.
    function test_mulGte_edgeCases() public pure {
        uint256 max = type(uint256).max;
        assertTrue(MathUtils.mulGte(0, 0, 0, 0));
        assertTrue(MathUtils.mulGte(max, max, max, max));
        assertFalse(MathUtils.mulGte(max, max - 1, max, max));
        assertTrue(MathUtils.mulGte(max, max, max, max - 1));
        assertTrue(MathUtils.mulGte(3, 7, 7, 3));
        assertTrue(MathUtils.mulGte(max, 1, 2 ** 128, 2 ** 128 - 1));
        assertFalse(MathUtils.mulGte(max, 1, 2 ** 128, 2 ** 128));
        assertTrue(MathUtils.mulGte(2 ** 128, 2 ** 128 + 1, 2 ** 128, 2 ** 128));
        assertFalse(MathUtils.mulGte(2 ** 128, 2 ** 128, 2 ** 128, 2 ** 128 + 1));
    }

    function _hugeBuyTinyPriceOrders() private returns (uint256 buyId, uint256 sellId) {
        uint256 price = 1e9;
        tokenA.mint(alice, HUGE_BUY);
        buyId = _createBuyOrder(alice, HUGE_BUY, price, 0, 0);
        sellId = _createSellOrder(bob, 1 ether, price, 0, 0);
    }

    function _assertHugeBuyTinyPriceSettled(
        uint256 buyId,
        uint256 sellId,
        uint256 aliceBBefore,
        uint256 bobABefore
    ) private view {
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 1 ether, "buyer got the whole sell");
        assertEq(exchange.getOrder(buyId).remainingIn, HUGE_BUY - 1, "buyer paid 1 unit");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 1, "seller got the 1 unit payment");
        assertFalse(exchange.getOrder(sellId).active, "sell order should be fully filled");
    }

    /// @dev A huge buy at a tiny price could afford more tokenB than fits in uint256. The fill is
    ///      capped at the sell amount first, so 1e18 B for 1 A settles in `matchOrders`.
    function test_matchOrders_hugeBuyAtTinyPriceCapsAtSellAmount() public {
        (uint256 buyId, uint256 sellId) = _hugeBuyTinyPriceOrders();
        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        exchange.matchOrders(buyId, sellId, block.timestamp);
        _assertHugeBuyTinyPriceSettled(buyId, sellId, aliceBBefore, bobABefore);
    }

    /// @dev Same as the single match test, through `matchOrdersBatch`.
    function test_matchOrdersBatch_hugeBuyAtTinyPriceCapsAtSellAmount() public {
        (uint256 buyId, uint256 sellId) = _hugeBuyTinyPriceOrders();
        uint256[] memory counterOrderIds = new uint256[](1);
        counterOrderIds[0] = sellId;
        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp);
        _assertHugeBuyTinyPriceSettled(buyId, sellId, aliceBBefore, bobABefore);
    }

    /// @dev At 2 A per B, 100 A buys exactly 50 B and both orders fill.
    function test_matchOrders_settlesAtNonUnitPrice() public {
        uint256 buyId = _createBuyOrder(alice, 100 ether, 2 * RAY, 0, 0);
        uint256 sellId = _createSellOrder(bob, 50 ether, 2 * RAY, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        exchange.matchOrders(buyId, sellId, block.timestamp);

        assertFalse(exchange.getOrder(buyId).active, "buy should be fully filled");
        assertFalse(exchange.getOrder(sellId).active, "sell should be fully filled");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 50 ether);
        assertEq(tokenA.balanceOf(bob) - bobABefore, 100 ether - 0.1 ether); // 0.1% keeper fee
    }

    /// @dev Batch matching shares the settlement math and must price the same way.
    function test_matchOrdersBatch_settlesAtNonUnitPrice() public {
        uint256 buyId = _createBuyOrder(alice, 200 ether, 2 * RAY, 0, 0);
        uint256[] memory counterOrderIds = new uint256[](2);
        counterOrderIds[0] = _createSellOrder(bob, 50 ether, 2 * RAY, 0, 0);
        counterOrderIds[1] = _createSellOrder(bob, 50 ether, 2 * RAY, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp);

        assertFalse(exchange.getOrder(buyId).active, "buy should be fully filled");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 100 ether);
        assertEq(tokenA.balanceOf(bob) - bobABefore, 200 ether - 0.2 ether);
    }

    /// @dev Two units at 10.25 cost 20.5, rounded up to 21 without reducing the fill.
    function test_matchOrders_fractionalPaymentKeepsFullQuantity() public {
        uint256 price = 41 * RAY / 4;
        uint256 buyId = _createBuyOrder(alice, 21, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, 2, price, 0, 0);
        uint256 beforeB = tokenB.balanceOf(alice);
        uint256 beforeA = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId, sellId, block.timestamp);

        assertEq(tokenB.balanceOf(alice) - beforeB, 2);
        assertEq(tokenA.balanceOf(bob) - beforeA, 21);
        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(sellId).active);
    }

    /// @dev Rounding is per fill, so it adds up across a batch. At 10.25 the buy order fills 1 unit
    ///      four times (paying 11 each) and then 2 units (20.5, paid as 21), which uses its whole
    ///      escrow of 65. The 6 units are worth 61.5, so the buyer pays 3.5 extra over 5 fills.
    function test_matchOrdersBatch_partialFillRoundingStaysUnderOneUnitPerFill() public {
        uint256 price = 41 * RAY / 4;
        uint256 escrow = 65;
        uint256 buyId = _createBuyOrder(alice, escrow, price, 0, 0);
        uint256[] memory counterOrderIds = new uint256[](5);
        for (uint256 i = 0; i < 4; i++) {
            counterOrderIds[i] = _createSellOrder(bob, 1, price, 0, 0);
        }
        counterOrderIds[4] = _createSellOrder(bob, 10, price, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        uint256 exchangeABefore = tokenA.balanceOf(address(exchange));

        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp);

        uint256 bought = tokenB.balanceOf(alice) - aliceBBefore;
        uint256 paid = exchangeABefore - tokenA.balanceOf(address(exchange));
        assertEq(bought, 6, "buyer received every unit it could afford");
        assertEq(paid, escrow, "buyer paid its whole escrow and no more");
        assertEq(
            tokenA.balanceOf(bob) - bobABefore, paid, "keeper fee rounds to 0, no protocol fee"
        );
        assertFalse(exchange.getOrder(buyId).active, "buy order is exactly used up");
        assertEq(exchange.getOrder(counterOrderIds[4]).remainingIn, 8, "last sell partly filled");

        assertGt(paid * RAY, bought * price, "rounding cost the buyer something");
        assertLt(paid * RAY, bought * price + counterOrderIds.length * RAY, "under 1 unit per fill");
    }

    /// @dev Reject fills worth less than one payment unit instead of rounding them up.
    function test_matchOrders_rejectsSubUnitPayment() public {
        uint256 buyId = _createBuyOrder(alice, 1, RAY / 10, 0, 0);
        uint256 sellId = _createSellOrder(bob, 1, RAY / 10, 0, 0);
        vm.expectRevert(ZeroAmount.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp);
    }

    /// @dev For any crossing pair, the seller gets at least its own price (before fees), and the
    ///      buyer pays less than one extra base unit of tokenA per fill.
    function testFuzz_matchOrders_eachMakerGetsItsOwnPrice(
        uint96 buyAmount,
        uint96 sellAmount,
        uint128 sellPrice,
        uint128 priceGap
    ) public {
        buyAmount = uint96(bound(buyAmount, 1, 1_000_000 ether));
        sellAmount = uint96(bound(sellAmount, 1, 1_000_000 ether));
        uint256 askPrice = bound(sellPrice, RAY / 1e6, RAY * 1e6);
        uint256 bidPrice = askPrice + bound(priceGap, 0, RAY * 1e6);

        uint256 buyId = _createBuyOrder(alice, buyAmount, bidPrice, 0, 0);
        uint256 sellId = _createSellOrder(bob, sellAmount, askPrice, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        try exchange.matchOrders(buyId, sellId, block.timestamp) { }
        catch (bytes memory reason) {
            assertEq(reason, abi.encodeWithSelector(ZeroAmount.selector));
            uint256 mid = (askPrice + bidPrice) / 2;
            uint256 affordable = buyAmount * RAY / mid;
            uint256 takeable = affordable < sellAmount ? affordable : sellAmount;
            assertLt(takeable * mid, RAY, "a non-dust match reverted");
            return;
        }

        uint256 bought = tokenB.balanceOf(alice) - aliceBBefore;
        // Alice's tokenA was escrowed at creation; what she paid is what left her order.
        Order memory buyAfter = exchange.getOrder(buyId);
        uint256 paid = buyAfter.active ? buyAmount - buyAfter.remainingIn : buyAmount;
        Order memory sellAfter = exchange.getOrder(sellId);
        uint256 sold = sellAfter.active ? sellAmount - sellAfter.remainingIn : sellAmount;

        assertGt(bought, 0);
        assertEq(sold, bought, "seller gave what the buyer got");
        // Only the 0.1% keeper fee comes out: setUp leaves protocolFeeBps at 0.
        assertEq(exchange.protocolFeeBps(), 0);
        assertEq(tokenA.balanceOf(bob) - bobABefore, paid - paid / 1000, "seller got the payment");
        assertGe(paid * RAY, bought * askPrice, "seller got less than its own price");
        assertLt(paid * RAY, bought * bidPrice + RAY, "buyer paid more than its own price");

        _assertFillAndPayment(buyAmount, sellAmount, (askPrice + bidPrice) / 2, bought, paid);
    }

    /// @dev The fill is all the buyer can afford at the settlement price, capped at the sell
    ///      amount, and the payment is that fill rounded up once.
    function _assertFillAndPayment(
        uint256 buyAmount,
        uint256 sellAmount,
        uint256 settled,
        uint256 bought,
        uint256 paid
    ) private pure {
        uint256 canAfford = buyAmount * RAY / settled;
        assertEq(bought, canAfford < sellAmount ? canAfford : sellAmount, "fill size");
        assertEq(paid, (bought * settled + RAY - 1) / RAY, "payment rounded up once");
    }

    function test_currentPrice_flatOrder_returnsStartPrice() public {
        uint256 startPrice = 3 * RAY;
        uint256 id = _createBuyOrder(alice, 100 ether, startPrice, 0, 0);

        // With slope=0, price should always equal startPrice regardless of timestamp
        assertEq(exchange.currentPrice(id, block.timestamp), startPrice);
        assertEq(exchange.currentPrice(id, block.timestamp + 1 days), startPrice);
    }

    function test_currentPrice_descendingSlope_decreasesOverTime() public {
        uint256 startPrice = 4 * RAY;
        int256 slope = -int256(RAY / 1000); // price decreases 1e24 per second

        uint256 id = _createBuyOrder(alice, 100 ether, startPrice, slope, 0);
        uint256 t0 = block.timestamp;

        uint256 priceNow = exchange.currentPrice(id, t0);
        uint256 priceLater = exchange.currentPrice(id, t0 + 1000);

        assertEq(priceNow, startPrice);
        assertLt(priceLater, priceNow, "price should decrease over time with negative slope");
    }

    function test_currentPrice_afterFullMatch_orderInactive() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 100 ether, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, 100 ether, price, 0, 0);

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        // Order is inactive but getOrder still allows reading; price is still computable
        Order memory o = exchange.getOrder(buyId);
        assertFalse(o.active);
        // currentPrice still returns a value based on stored params (no revert)
        assertEq(exchange.currentPrice(buyId, block.timestamp), price);
    }

    function testFuzz_escrow(uint96 amount) public {
        vm.assume(amount > 0);
        tokenA.mint(alice, amount);
        uint256 id = _createBuyOrder(alice, amount, RAY, 0, 0);
        assertEq(exchange.getOrder(id).remainingIn, amount);
    }

    function test_pause_unpause() public {
        vm.prank(bob);
        vm.expectRevert(NotOwner.selector);
        exchange.pause();

        exchange.pause();
        assertTrue(exchange.paused());

        vm.expectRevert(ExchangePaused.selector);
        exchange.createOrder(address(tokenA), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true);

        exchange.unpause();
        assertFalse(exchange.paused());
        _createBuyOrder(alice, 100 ether, RAY, 0, 0);
    }

    function test_totalOrders() public {
        assertEq(exchange.totalOrders(), 0);
        _createBuyOrder(alice, 100 ether, RAY, 0, 0);
        assertEq(exchange.totalOrders(), 1);
    }

    function test_transferFrom_allowance() public {
        vm.prank(alice);
        tokenA.approve(address(exchange), 100 ether);

        vm.prank(alice);
        exchange.createOrder(address(tokenA), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true);
    }

    function test_transferFrom_insufficientAllowance() public {
        vm.prank(alice);
        tokenA.approve(address(exchange), 50 ether);

        vm.prank(alice);
        vm.expectRevert();
        exchange.createOrder(address(tokenA), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true);
    }

    function test_createOrder_unsupportedTokenBehavior() public {
        FeeToken badToken = new FeeToken();
        vm.prank(alice);
        vm.expectRevert(UnsupportedTokenBehavior.selector);
        exchange.createOrder(address(badToken), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true);
    }

    function test_currentPrice_maxPriceClamp() public {
        uint256 startPrice = 100;
        int256 slope = 10;
        uint256 maxPrice = 200;
        vm.prank(alice);
        uint256 id = exchange.createOrder(
            address(tokenA), address(tokenB), 100 ether, startPrice, slope, 0, maxPrice, 0, true
        );
        assertEq(exchange.currentPrice(id, block.timestamp + 20), maxPrice);
    }

    function test_currentPrice_minPriceClamp() public {
        uint256 startPrice = 100;
        int256 slope = -10;
        uint256 minPrice = 50;
        vm.prank(alice);
        uint256 id = exchange.createOrder(
            address(tokenA), address(tokenB), 100 ether, startPrice, slope, minPrice, 0, 0, true
        );
        assertEq(exchange.currentPrice(id, block.timestamp + 10), minPrice);
    }

    function test_ordersByPair_pagination() public {
        _createBuyOrder(alice, 100 ether, RAY, 0, 0);
        _createBuyOrder(alice, 100 ether, RAY, 0, 0);
        _createBuyOrder(alice, 100 ether, RAY, 0, 0);

        uint256[] memory orders = exchange.getOrdersByPair(address(tokenA), address(tokenB), 1, 1);
        assertEq(orders.length, 1);

        orders = exchange.getOrdersByPair(address(tokenA), address(tokenB), 5, 10);
        assertEq(orders.length, 0);
    }

    /// @notice Verifies pagination of orders by pair across consecutive pages and an empty terminal page.
    function test_ordersByPair_pagination_multiplePages() public {
        for (uint256 i = 0; i < 15; i++) {
            _createBuyOrder(alice, 10 ether, RAY, 0, 0);
        }

        uint256[] memory page1 = exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, 5);
        assertEq(page1.length, 5);
        assertEq(page1[0], 1);
        assertEq(page1[4], 5);

        uint256[] memory page2 = exchange.getOrdersByPair(address(tokenA), address(tokenB), 5, 5);
        assertEq(page2.length, 5);
        assertEq(page2[0], 6);
        assertEq(page2[4], 10);

        uint256[] memory page3 = exchange.getOrdersByPair(address(tokenA), address(tokenB), 10, 5);
        assertEq(page3.length, 5);
        assertEq(page3[0], 11);
        assertEq(page3[4], 15);

        uint256[] memory emptyPage =
            exchange.getOrdersByPair(address(tokenA), address(tokenB), 15, 5);
        assertEq(emptyPage.length, 0);
    }

    receive() external payable { }

    // ----------------------------------------------------
    // New Feature Tests: Batch Matching, Native ETH, Protocol Fees, Access & Pausing
    // ----------------------------------------------------

    function test_matchOrdersBatch_buyAgainstMultipleSells() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 300 ether, price, 0, 0);

        uint256 sellId1 = _createSellOrder(bob, 100 ether, price, 0, 0);
        uint256 sellId2 = _createSellOrder(bob, 100 ether, price, 0, 0);
        uint256 sellId3 = _createSellOrder(bob, 100 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](3);
        counterOrderIds[0] = sellId1;
        counterOrderIds[1] = sellId2;
        counterOrderIds[2] = sellId3;

        uint256 aliceTokenBBefore = tokenB.balanceOf(alice);
        uint256 bobTokenABefore = tokenA.balanceOf(bob);

        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(sellId1).active);
        assertFalse(exchange.getOrder(sellId2).active);
        assertFalse(exchange.getOrder(sellId3).active);

        assertEq(tokenB.balanceOf(alice) - aliceTokenBBefore, 300 ether);
        assertEq(tokenA.balanceOf(bob) - bobTokenABefore, 300 ether - 0.3 ether);
    }

    function test_matchOrdersBatch_sellAgainstMultipleBuys() public {
        uint256 price = RAY;
        uint256 sellId = _createSellOrder(bob, 250 ether, price, 0, 0);

        uint256 buyId1 = _createBuyOrder(alice, 100 ether, price, 0, 0);
        uint256 buyId2 = _createBuyOrder(alice, 100 ether, price, 0, 0);
        uint256 buyId3 = _createBuyOrder(alice, 100 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](3);
        counterOrderIds[0] = buyId1;
        counterOrderIds[1] = buyId2;
        counterOrderIds[2] = buyId3;

        exchange.matchOrdersBatch(sellId, counterOrderIds, block.timestamp + 1);

        assertFalse(exchange.getOrder(sellId).active);
        assertFalse(exchange.getOrder(buyId1).active);
        assertFalse(exchange.getOrder(buyId2).active);
        assertTrue(exchange.getOrder(buyId3).active);
        assertEq(exchange.getOrder(buyId3).remainingIn, 50 ether);
    }

    /// @notice The primary order's `remainingIn` is tracked in memory across the batch and
    /// flushed to storage once; a partially-filled sell primary must land on the exact total.
    function test_matchOrdersBatch_sellPrimary_partialFill_flushedOnce() public {
        uint256 price = RAY;
        uint256 sellId = _createSellOrder(bob, 400 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](3);
        counterOrderIds[0] = _createBuyOrder(alice, 100 ether, price, 0, 0);
        counterOrderIds[1] = _createBuyOrder(alice, 100 ether, price, 0, 0);
        counterOrderIds[2] = _createBuyOrder(alice, 100 ether, price, 0, 0);

        exchange.matchOrdersBatch(sellId, counterOrderIds, block.timestamp + 1);

        assertTrue(exchange.getOrder(sellId).active, "primary should survive the batch");
        assertEq(
            exchange.getOrder(sellId).remainingIn,
            100 ether,
            "primary remaining must reflect all three fills"
        );
        for (uint256 i; i < counterOrderIds.length; i++) {
            assertFalse(exchange.getOrder(counterOrderIds[i]).active);
        }
    }

    /// @notice Counter orders keep their per-iteration storage write: a sell counter that
    /// only partially fills must have its remainder persisted immediately.
    function test_matchOrdersBatch_buyPrimary_partiallyFillsLastSellCounter() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 250 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](3);
        counterOrderIds[0] = _createSellOrder(bob, 100 ether, price, 0, 0);
        counterOrderIds[1] = _createSellOrder(bob, 100 ether, price, 0, 0);
        counterOrderIds[2] = _createSellOrder(bob, 100 ether, price, 0, 0);

        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(counterOrderIds[0]).active);
        assertFalse(exchange.getOrder(counterOrderIds[1]).active);
        assertTrue(exchange.getOrder(counterOrderIds[2]).active);
        assertEq(exchange.getOrder(counterOrderIds[2]).remainingIn, 50 ether);
    }

    /// @notice Same deferred-flush path with the primary on the buy side.
    function test_matchOrdersBatch_buyPrimary_partialFill_flushedOnce() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 400 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](3);
        counterOrderIds[0] = _createSellOrder(bob, 100 ether, price, 0, 0);
        counterOrderIds[1] = _createSellOrder(bob, 100 ether, price, 0, 0);
        counterOrderIds[2] = _createSellOrder(bob, 100 ether, price, 0, 0);

        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp + 1);

        assertTrue(exchange.getOrder(buyId).active, "primary should survive the batch");
        assertEq(
            exchange.getOrder(buyId).remainingIn,
            100 ether,
            "primary remaining must reflect all three fills"
        );
        for (uint256 i; i < counterOrderIds.length; i++) {
            assertFalse(exchange.getOrder(counterOrderIds[i]).active);
        }
    }

    /// @notice Deferring the storage write must not change the event stream: the primary
    /// still reports its decreasing remainder once per counter order.
    function test_matchOrdersBatch_emitsPrimaryPartialFillPerIteration() public {
        uint256 price = RAY;
        uint256 sellId = _createSellOrder(bob, 400 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](3);
        counterOrderIds[0] = _createBuyOrder(alice, 100 ether, price, 0, 0);
        counterOrderIds[1] = _createBuyOrder(alice, 100 ether, price, 0, 0);
        counterOrderIds[2] = _createBuyOrder(alice, 100 ether, price, 0, 0);

        vm.expectEmit(true, false, false, true, address(exchange));
        emit IWindmillExchange.OrderPartiallyFilled(sellId, 300 ether);
        vm.expectEmit(true, false, false, true, address(exchange));
        emit IWindmillExchange.OrderPartiallyFilled(sellId, 200 ether);
        vm.expectEmit(true, false, false, true, address(exchange));
        emit IWindmillExchange.OrderPartiallyFilled(sellId, 100 ether);

        exchange.matchOrdersBatch(sellId, counterOrderIds, block.timestamp + 1);
    }

    /// @notice A primary that fills before the batch is exhausted still rejects the whole
    /// batch, because the in-memory copy is marked inactive exactly like the stored one.
    function test_matchOrdersBatch_revert_primaryFilledBeforeBatchEnds() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 200 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](3);
        counterOrderIds[0] = _createSellOrder(bob, 100 ether, price, 0, 0);
        counterOrderIds[1] = _createSellOrder(bob, 100 ether, price, 0, 0);
        counterOrderIds[2] = _createSellOrder(bob, 100 ether, price, 0, 0);

        vm.expectRevert(OrderInactive.selector);
        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp + 1);

        assertTrue(exchange.getOrder(buyId).active, "the whole batch must roll back");
        assertEq(exchange.getOrder(buyId).remainingIn, 200 ether);
    }

    /// @notice A batch that encounters a missing counter order reverts with OrderNotFound
    /// and rolls back all state changes (balances and orders) from prior iterations.
    function test_matchOrdersBatch_revert_missingCounterOrder_rollsBack() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 100 ether, price, 0, 0);
        uint256 validSellId = _createSellOrder(bob, 50 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](2);
        counterOrderIds[0] = validSellId;
        counterOrderIds[1] = 999;

        uint256 aliceTokenBBefore = tokenB.balanceOf(alice);
        uint256 bobTokenABefore = tokenA.balanceOf(bob);
        uint256 keeperTokenABefore = tokenA.balanceOf(address(this));
        uint256 exchangeTokenABefore = tokenA.balanceOf(address(exchange));
        uint256 exchangeTokenBBefore = tokenB.balanceOf(address(exchange));

        vm.expectRevert(OrderNotFound.selector);
        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp + 1);

        assertTrue(exchange.getOrder(validSellId).active, "valid counter order must remain active");
        assertEq(
            exchange.getOrder(validSellId).remainingIn, 50 ether, "counter remainingIn untouched"
        );
        assertTrue(exchange.getOrder(buyId).active, "primary order must remain active");
        assertEq(exchange.getOrder(buyId).remainingIn, 100 ether, "primary remainingIn untouched");
        assertEq(tokenB.balanceOf(alice), aliceTokenBBefore, "alice tokenB unchanged");
        assertEq(tokenA.balanceOf(bob), bobTokenABefore, "bob tokenA unchanged");
        assertEq(tokenA.balanceOf(address(this)), keeperTokenABefore, "keeper tokenA unchanged");
        assertEq(
            tokenA.balanceOf(address(exchange)), exchangeTokenABefore, "exchange tokenA unchanged"
        );
        assertEq(
            tokenB.balanceOf(address(exchange)), exchangeTokenBBefore, "exchange tokenB unchanged"
        );
    }

    /// @notice Reverts with KeeperDeadlineExpired when matchOrdersBatch is called past the keeper deadline.
    function test_matchOrdersBatch_revert_keeperDeadlineExpired() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 100 ether, price, 0, 0);
        uint256[] memory counterOrderIds = new uint256[](1);
        counterOrderIds[0] = _createSellOrder(bob, 100 ether, price, 0, 0);

        vm.warp(100);
        vm.expectRevert(KeeperDeadlineExpired.selector);
        exchange.matchOrdersBatch(buyId, counterOrderIds, 99);
    }

    /// @notice Reverts with EmptyCounterOrders when matchOrdersBatch is called with an empty counter orders array.
    function test_matchOrdersBatch_revert_emptyCounterOrders() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 100 ether, price, 0, 0);
        uint256[] memory emptyCounterOrderIds = new uint256[](0);

        vm.expectRevert(EmptyCounterOrders.selector);
        exchange.matchOrdersBatch(buyId, emptyCounterOrderIds, block.timestamp + 1);
    }

    function test_nativeETH_wrapOnDeposit() public {
        uint256 startBal = alice.balance;
        vm.prank(alice);
        uint256 id = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );

        assertEq(alice.balance, startBal - 100 ether);
        assertEq(weth.balanceOf(address(exchange)), 100 ether);
        Order memory o = exchange.getOrder(id);
        assertEq(o.tokenIn, address(weth));
        assertEq(o.remainingIn, 100 ether);
    }

    function test_nativeETH_unwrapOnCancel() public {
        vm.prank(alice);
        uint256 id = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );

        uint256 balBefore = alice.balance;
        vm.prank(alice);
        exchange.cancelOrder(id);

        assertEq(alice.balance, balBefore + 100 ether);
        assertEq(weth.balanceOf(address(exchange)), 0);
    }

    function test_nativeETH_unwrapOnSettlement() public {
        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );

        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobETHBefore = bob.balance;
        uint256 keeperETHBefore = address(this).balance;

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 100 ether);
        assertEq(bob.balance - bobETHBefore, 99.9 ether);
        assertEq(address(this).balance - keeperETHBefore, 0.1 ether);
    }

    function test_nativeETH_revertOnNonWethValue() public {
        vm.prank(alice);
        vm.expectRevert(NativeEthNotSupported.selector);
        exchange.createOrder{ value: 10 ether }(
            address(tokenA), address(tokenB), 10 ether, RAY, 0, 0, 0, 0, true
        );
    }

    function test_nativeETH_revertOnMismatchedValue() public {
        vm.prank(alice);
        vm.expectRevert(MismatchedValue.selector);
        exchange.createOrder{ value: 5 ether }(
            address(weth), address(tokenB), 10 ether, RAY, 0, 0, 0, 0, true
        );
    }

    function test_nativeETH_revertOnFailedEthTransfer() public {
        RejectETHReceiver rejecter = new RejectETHReceiver();
        tokenB.mint(address(rejecter), 100 ether);
        rejecter.approveToken(address(tokenB), address(exchange));

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );

        uint256 sellId =
            rejecter.createOrder(exchange, address(tokenB), address(weth), 100 ether, RAY, false);

        vm.expectRevert(EthTransferFailed.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertTrue(exchange.getOrder(buyId).active, "buy order should still be active");
        assertTrue(exchange.getOrder(sellId).active, "sell order should still be active");
        assertEq(weth.balanceOf(address(exchange)), 100 ether, "WETH escrow should be intact");
        assertEq(tokenB.balanceOf(address(exchange)), 100 ether, "tokenB escrow should be intact");
        assertEq(address(rejecter).balance, 0, "rejecter should hold no ETH");
    }

    /// @notice Verifies that prefunded ETH bypasses WETH withdrawal for the seller payout.
    function test_nativeETH_skipUnwrapWhenPrefunded() public {
        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );

        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 sellerPayout = 99.9 ether;
        uint256 keeperFee = 0.1 ether;
        vm.deal(address(exchange), sellerPayout);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobETHBefore = bob.balance;
        uint256 keeperETHBefore = address(this).balance;

        vm.expectCall(address(weth), abi.encodeCall(MockWETH.withdraw, (sellerPayout)), 0);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertEq(bob.balance - bobETHBefore, sellerPayout, "seller should be paid in native ETH");
        assertEq(
            address(this).balance - keeperETHBefore,
            keeperFee,
            "keeper should be paid in native ETH"
        );
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 100 ether, "buyer should receive tokenB");

        assertFalse(exchange.getOrder(buyId).active, "buy order should be filled");
        assertFalse(exchange.getOrder(sellId).active, "sell order should be filled");

        assertEq(
            weth.balanceOf(address(exchange)),
            100 ether - keeperFee,
            "WETH escrow should only be unwrapped for the keeper fee"
        );
        assertEq(address(exchange).balance, 0, "pre-funded ETH should be fully spent");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "tokenB escrow should be fully released");
    }

    /// @notice Verifies that a rejected ETH payout reverts and rolls back when the exchange
    /// pays from prefunded native ETH and skips the WETH withdrawal.
    function test_nativeETH_revertOnFailedEthTransferWhenPrefunded() public {
        RejectETHReceiver rejecter = new RejectETHReceiver();
        tokenB.mint(address(rejecter), 100 ether);
        rejecter.approveToken(address(tokenB), address(exchange));

        vm.prank(alice);
        uint256 buyId =
            exchange.createOrder(address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true);

        uint256 sellId =
            rejecter.createOrder(exchange, address(tokenB), address(weth), 100 ether, RAY, false);

        uint256 sellerPayout = 99.9 ether;
        vm.deal(address(exchange), sellerPayout);

        vm.expectCall(address(weth), abi.encodeWithSelector(MockWETH.withdraw.selector), 0);
        vm.expectRevert(EthTransferFailed.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertTrue(exchange.getOrder(buyId).active, "buy order should still be active");
        assertTrue(exchange.getOrder(sellId).active, "sell order should still be active");
        assertEq(exchange.getOrder(buyId).remainingIn, 100 ether, "buy order should be unfilled");
        assertEq(exchange.getOrder(sellId).remainingIn, 100 ether, "sell order should be unfilled");

        assertEq(weth.balanceOf(address(exchange)), 100 ether, "WETH escrow should be intact");
        assertEq(tokenB.balanceOf(address(exchange)), 100 ether, "tokenB escrow should be intact");
        assertEq(address(exchange).balance, sellerPayout, "pre-funded ETH should be untouched");
        assertEq(address(rejecter).balance, 0, "rejecter should hold no ETH");
    }

    function test_protocolFees_setFeeAndRespectCap() public {
        vm.prank(bob);
        vm.expectRevert(NotOwner.selector);
        exchange.setProtocolFee(bob, 100);

        vm.expectRevert(InvalidProtocolFee.selector);
        exchange.setProtocolFee(bob, 501);

        vm.expectRevert(ZeroAddress.selector);
        exchange.setProtocolFee(address(0), 100);

        exchange.setProtocolFee(bob, 200);
        assertEq(exchange.treasury(), bob);
        assertEq(exchange.protocolFeeBps(), 200);
    }

    function test_protocolFees_collectionOnSettlement() public {
        address treasuryAddr = makeAddr("treasury");
        exchange.setProtocolFee(treasuryAddr, 200);

        uint256 buyId = _createBuyOrder(alice, 100 ether, RAY, 0, 0);
        uint256 sellId = _createSellOrder(bob, 100 ether, RAY, 0, 0);

        uint256 treasuryBefore = tokenA.balanceOf(treasuryAddr);
        uint256 bobSellerBefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertEq(tokenA.balanceOf(bob) - bobSellerBefore, 97.9 ether);
        assertEq(tokenA.balanceOf(treasuryAddr) - treasuryBefore, 2 ether);
    }

    function test_cancelOrder_allowedDuringPause() public {
        uint256 id = _createBuyOrder(alice, 100 ether, RAY, 0, 0);

        exchange.pause();
        assertTrue(exchange.paused());

        uint256 balBefore = tokenA.balanceOf(alice);
        vm.prank(alice);
        exchange.cancelOrder(id);

        assertEq(tokenA.balanceOf(alice), balBefore + 100 ether);
        assertFalse(exchange.getOrder(id).active);
    }

    function test_transferOwnership() public {
        vm.prank(bob);
        vm.expectRevert(NotOwner.selector);
        exchange.transferOwnership(bob);

        vm.expectRevert(ZeroAddress.selector);
        exchange.transferOwnership(address(0));

        exchange.transferOwnership(bob);
        assertEq(exchange.owner(), bob);
    }
}
