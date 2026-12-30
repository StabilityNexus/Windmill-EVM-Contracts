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
    InsufficientGasForPayout,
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

contract NonPayableETHReceiver {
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

    function cancelOrder(WindmillExchange exchange, uint256 orderId) external {
        exchange.cancelOrder(orderId);
    }

    function matchOrders(
        WindmillExchange exchange,
        uint256 buyOrderId,
        uint256 sellOrderId,
        uint256 deadline
    ) external {
        exchange.matchOrders(buyOrderId, sellOrderId, deadline);
    }

    function matchOrdersBatch(
        WindmillExchange exchange,
        uint256 orderId,
        uint256[] calldata counterOrderIds,
        uint256 deadline
    ) external {
        exchange.matchOrdersBatch(orderId, counterOrderIds, deadline);
    }
}

contract RejectETHReceiver is NonPayableETHReceiver {
    receive() external payable {
        revert("ETH not accepted");
    }
}

contract GasGriefingETHReceiver is NonPayableETHReceiver {
    receive() external payable {
        while (true) { }
    }
}

/// @dev Accepts ETH but spends gas in receive(), like a wallet that records each deposit.
contract StorageWritingETHReceiver is NonPayableETHReceiver {
    uint256 public lastDeposit;
    uint256 public lastBlock;
    uint256 public depositCount;

    receive() external payable {
        lastDeposit = msg.value;
        lastBlock = block.number;
        depositCount++;
    }
}

contract ReturnDataBombETHReceiver is NonPayableETHReceiver {
    receive() external payable {
        assembly {
            // Allocate and revert with 32 KB (< 10_000 gas) to test returndata-bomb immunity.
            revert(0, 32768)
        }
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

        // Cancelling the middle order leaves the last order in its own slot.
        vm.prank(alice);
        exchange.cancelOrder(middle);

        uint256[] memory orders = exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, 10);

        assertEq(orders.length, 2);
        assertEq(orders[0], first);
        assertEq(orders[1], last);

        // The last order's pair index is still valid, so it can be cancelled too.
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

    /// @notice A WETH order from a contract that rejects ETH can still be cancelled. The refund
    /// falls back to WETH instead of reverting with EthTransferFailed.
    function test_cancelOrder_wethRefundFallsBackToWethForEthRejectingMaker() public {
        RejectETHReceiver rejecter = new RejectETHReceiver();
        vm.deal(address(rejecter), 100 ether);
        vm.prank(address(rejecter));
        weth.deposit{ value: 100 ether }();
        rejecter.approveToken(address(weth), address(exchange));
        uint256 id =
            rejecter.createOrder(exchange, address(weth), address(tokenB), 100 ether, RAY, true);

        rejecter.cancelOrder(exchange, id);

        assertFalse(exchange.getOrder(id).active, "order cancelled");
        assertEq(weth.balanceOf(address(rejecter)), 100 ether, "refund paid as WETH");
        assertEq(address(rejecter).balance, 0, "rejecter holds no ETH");
        assertEq(weth.balanceOf(address(exchange)), 0, "exchange holds 0 WETH");
        assertEq(address(exchange).balance, 0, "exchange holds 0 ETH");
    }

    /// @notice An EOA's WETH refund is never paid as WETH: too little gas reverts the cancel, and a
    /// normal limit pays ETH.
    function test_cancelOrder_wethRefundToEoaRevertsOnLowGasThenPaysEth() public {
        vm.prank(alice);
        uint256 id = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        uint256 ethBefore = alice.balance;
        uint256 wethBefore = weth.balanceOf(alice);

        vm.prank(alice);
        vm.expectRevert(InsufficientGasForPayout.selector);
        exchange.cancelOrder{ gas: 250_000 }(id);
        assertTrue(exchange.getOrder(id).active, "order stays active after the gas guard revert");
        assertEq(weth.balanceOf(alice), wethBefore, "low-gas attempt must not pay WETH");

        vm.prank(alice);
        exchange.cancelOrder{ gas: 300_000 }(id);

        assertEq(alice.balance - ethBefore, 100 ether, "refund paid as ETH");
        assertEq(weth.balanceOf(alice), wethBefore, "no WETH sent");
        assertEq(weth.balanceOf(address(exchange)), 0, "exchange holds 0 WETH");
    }

    /// @notice A maker whose receive() burns all the gas it is given can still cancel a WETH
    /// order. 500,000 gas is a normal wallet limit; this cancel needs about 260,000.
    function test_cancelOrder_wethRefundFallsBackToWethWhenReceiverBurnsGas() public {
        GasGriefingETHReceiver burner = new GasGriefingETHReceiver();
        vm.deal(address(burner), 100 ether);
        vm.prank(address(burner));
        weth.deposit{ value: 100 ether }();
        burner.approveToken(address(weth), address(exchange));
        uint256 id =
            burner.createOrder(exchange, address(weth), address(tokenB), 100 ether, RAY, true);

        burner.cancelOrder{ gas: 500_000 }(exchange, id);

        assertFalse(exchange.getOrder(id).active, "order cancelled");
        assertEq(weth.balanceOf(address(burner)), 100 ether, "refund paid as WETH");
        assertEq(address(burner).balance, 0, "burner holds no ETH");
        assertEq(weth.balanceOf(address(exchange)), 0, "exchange holds 0 WETH");
        assertEq(address(exchange).balance, 0, "exchange holds 0 ETH");
    }

    /// @notice A maker whose receive() accepts ETH but writes storage still gets ETH.
    function test_cancelOrder_wethRefundPaysEthToGasUsingReceiver() public {
        StorageWritingETHReceiver wallet = new StorageWritingETHReceiver();
        vm.deal(address(wallet), 100 ether);
        vm.prank(address(wallet));
        weth.deposit{ value: 100 ether }();
        wallet.approveToken(address(weth), address(exchange));
        uint256 id =
            wallet.createOrder(exchange, address(weth), address(tokenB), 100 ether, RAY, true);

        wallet.cancelOrder{ gas: 500_000 }(exchange, id);

        assertEq(address(wallet).balance, 100 ether, "refund paid as ETH");
        assertEq(weth.balanceOf(address(wallet)), 0, "no WETH sent");
        assertEq(wallet.lastDeposit(), 100 ether, "receive() ran");
        assertEq(weth.balanceOf(address(exchange)), 0, "exchange holds 0 WETH");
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

        uint256 aliceABefore = tokenA.balanceOf(alice);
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
        uint256 paid;
        {
            // Alice's tokenA was escrowed at creation; subtract any still-escrowed remainder (and
            // implicitly any auto-refunded unspendable dust returned directly to Alice).
            Order memory buyAfter = exchange.getOrder(buyId);
            paid = aliceABefore - tokenA.balanceOf(alice)
                - (buyAfter.active ? buyAfter.remainingIn : 0);
            Order memory sellAfter = exchange.getOrder(sellId);
            assertEq(
                sellAfter.active ? sellAmount - sellAfter.remainingIn : sellAmount,
                bought,
                "seller gave what the buyer got"
            );
        }

        assertGt(bought, 0);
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

    function test_ordersByPair_pagination_cancelBetweenPages() public {
        for (uint256 i = 0; i < 10; i++) {
            _createBuyOrder(alice, 10 ether, RAY, 0, 0);
        }

        uint256[] memory page1 = exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, 5);

        vm.prank(alice);
        exchange.cancelOrder(2);

        uint256[] memory page2 = exchange.getOrdersByPair(address(tokenA), address(tokenB), 5, 5);

        bool seen;
        for (uint256 i = 0; i < page1.length; i++) {
            if (page1[i] == 10) seen = true;
        }
        for (uint256 i = 0; i < page2.length; i++) {
            if (page2[i] == 10) seen = true;
        }
        assertTrue(seen, "order 10 skipped");
    }

    /// @notice An order filled between two page reads must not move a later order out of view.
    function test_ordersByPair_pagination_fillBetweenPages() public {
        for (uint256 i = 0; i < 10; i++) {
            _createBuyOrder(alice, 10 ether, RAY, 0, 0);
        }

        uint256[] memory page1 = exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, 5);
        assertEq(page1.length, 5);

        uint256 sellId = _createSellOrder(bob, 10 ether, RAY, 0, 0);
        exchange.matchOrders(2, sellId, block.timestamp);
        assertFalse(exchange.getOrder(2).active);
        assertFalse(exchange.getOrder(sellId).active);

        uint256[] memory page2 = exchange.getOrdersByPair(address(tokenA), address(tokenB), 5, 5);
        assertEq(page2.length, 5);
        for (uint256 i = 0; i < page2.length; i++) {
            assertEq(page2[i], i + 6);
        }
    }

    /// @notice A page whose orders are all closed is empty, but later pages still return open orders.
    function test_ordersByPair_pagination_emptyIntermediatePage() public {
        for (uint256 i = 0; i < 15; i++) {
            _createBuyOrder(alice, 10 ether, RAY, 0, 0);
        }
        for (uint256 id = 6; id <= 10; id++) {
            vm.prank(alice);
            exchange.cancelOrder(id);
        }

        uint256[] memory page2 = exchange.getOrdersByPair(address(tokenA), address(tokenB), 5, 5);
        assertEq(page2.length, 0);

        // Paging by `limit` up to the pair's slot count finds every open order.
        uint256 total = exchange.getPairSlotCount(address(tokenA), address(tokenB));
        uint256 found;
        for (uint256 cursor = 0; cursor < total; cursor += 5) {
            uint256[] memory page =
                exchange.getOrdersByPair(address(tokenA), address(tokenB), cursor, 5);
            for (uint256 i = 0; i < page.length; i++) {
                assertEq(page[i], found < 5 ? found + 1 : found + 6);
                found++;
            }
        }
        assertEq(found, 10);
    }

    /// @notice The slot count keeps cancelled and filled orders but ignores other pairs.
    function test_getPairSlotCount_includesClosedExcludesOtherPairs() public {
        MockERC20 tokenC = new MockERC20("TokenC", "TKNC");
        assertEq(exchange.getPairSlotCount(address(tokenA), address(tokenB)), 0);

        uint256 cancelled = _createBuyOrder(alice, 10 ether, RAY, 0, 0);
        uint256 buyId = _createBuyOrder(alice, 10 ether, RAY, 0, 0);
        uint256 sellId = _createSellOrder(bob, 10 ether, RAY, 0, 0);

        // An order in another pair that shares tokenA.
        vm.prank(alice);
        exchange.createOrder(address(tokenA), address(tokenC), 10 ether, RAY, 0, 0, 0, 0, true);

        vm.prank(alice);
        exchange.cancelOrder(cancelled);
        exchange.matchOrders(buyId, sellId, block.timestamp);
        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(sellId).active);

        // No open orders are left in the pair, but its three slots still count.
        assertEq(exchange.getOrdersByPair(address(tokenA), address(tokenB), 0, 10).length, 0);
        assertEq(exchange.getPairSlotCount(address(tokenA), address(tokenB)), 3);
        assertEq(exchange.getPairSlotCount(address(tokenB), address(tokenA)), 3);
        assertEq(exchange.getPairSlotCount(address(tokenA), address(tokenC)), 1);
        assertEq(exchange.totalOrders(), 4);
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

    /// @notice An already inactive primary must revert even when counterorders are supplied.
    function test_matchOrdersBatch_revert_inactivePrimary() public {
        uint256 buyId = _createBuyOrder(alice, 100 ether, RAY, 0, 0);
        uint256[] memory counterOrderIds = new uint256[](1);
        counterOrderIds[0] = _createSellOrder(bob, 100 ether, RAY, 0, 0);

        vm.prank(alice);
        exchange.cancelOrder(buyId);

        vm.expectRevert(OrderInactive.selector);
        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp + 1);

        assertTrue(exchange.getOrder(counterOrderIds[0]).active);
        assertEq(exchange.getOrder(counterOrderIds[0]).remainingIn, 100 ether);
    }

    /// @notice A filled primary stops the batch and leaves surplus counterorders untouched.
    function test_matchOrdersBatch_stopsWhenPrimaryFilled() public {
        uint256 price = RAY;
        uint256 buyId = _createBuyOrder(alice, 200 ether, price, 0, 0);

        uint256[] memory counterOrderIds = new uint256[](3);
        counterOrderIds[0] = _createSellOrder(bob, 100 ether, price, 0, 0);
        counterOrderIds[1] = _createSellOrder(bob, 100 ether, price, 0, 0);
        counterOrderIds[2] = _createSellOrder(bob, 100 ether, price, 0, 0);

        uint256 aliceTokenBBefore = tokenB.balanceOf(alice);
        uint256 bobTokenABefore = tokenA.balanceOf(bob);
        uint256 keeperTokenABefore = tokenA.balanceOf(address(this));

        exchange.matchOrdersBatch(buyId, counterOrderIds, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(counterOrderIds[0]).active);
        assertFalse(exchange.getOrder(counterOrderIds[1]).active);
        assertTrue(exchange.getOrder(counterOrderIds[2]).active);
        assertEq(exchange.getOrder(counterOrderIds[2]).remainingIn, 100 ether);
        assertEq(tokenB.balanceOf(alice) - aliceTokenBBefore, 200 ether);
        assertEq(tokenA.balanceOf(bob) - bobTokenABefore, 200 ether - 0.2 ether);
        assertEq(tokenA.balanceOf(address(this)) - keeperTokenABefore, 0.2 ether);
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

    function test_nativeETH_rejectingSellerPaidInWeth() public {
        RejectETHReceiver rejecter = new RejectETHReceiver();
        tokenB.mint(address(rejecter), 100 ether);
        rejecter.approveToken(address(tokenB), address(exchange));

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );

        uint256 sellId =
            rejecter.createOrder(exchange, address(tokenB), address(weth), 100 ether, RAY, false);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 keeperETHBefore = address(this).balance;
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active, "buy order should be filled");
        assertFalse(exchange.getOrder(sellId).active, "sell order should be filled");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 100 ether);
        assertEq(weth.balanceOf(address(rejecter)), 99.9 ether);
        assertEq(address(rejecter).balance, 0);
        assertEq(address(this).balance - keeperETHBefore, 0.1 ether);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    function test_nativeETH_lowGasMakerPayoutRevertsInsteadOfPayingWeth() public {
        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 bobETHBefore = bob.balance;
        vm.expectRevert(InsufficientGasForPayout.selector);
        exchange.matchOrders{ gas: 290_000 }(buyId, sellId, block.timestamp + 1);

        assertTrue(exchange.getOrder(buyId).active, "buy remains active after gas guard revert");
        assertTrue(exchange.getOrder(sellId).active, "sell remains active after gas guard revert");
        assertEq(weth.balanceOf(bob), 0, "low-gas attempt must not pay WETH");

        exchange.matchOrders{ gas: 5_000_000 }(buyId, sellId, block.timestamp + 1);

        assertEq(bob.balance - bobETHBefore, 99.9 ether, "seller receives native ETH");
        assertEq(weth.balanceOf(bob), 0, "seller receives no WETH");
        assertFalse(exchange.getOrder(buyId).active, "buy order is filled");
        assertFalse(exchange.getOrder(sellId).active, "sell order is filled");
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

    /// @notice Verifies that a rejected prefunded ETH payout falls back to WETH while the
    /// keeper fee is still paid in native ETH.
    function test_nativeETH_rejectingSellerPaidInWethWhenPrefunded() public {
        RejectETHReceiver rejecter = new RejectETHReceiver();
        tokenB.mint(address(rejecter), 100 ether);
        rejecter.approveToken(address(tokenB), address(exchange));

        vm.prank(alice);
        uint256 buyId =
            exchange.createOrder(address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true);

        uint256 sellId =
            rejecter.createOrder(exchange, address(tokenB), address(weth), 100 ether, RAY, false);

        uint256 sellerPayout = 99.9 ether;
        uint256 keeperFee = 0.1 ether;
        vm.deal(address(exchange), sellerPayout);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 keeperETHBefore = address(this).balance;
        vm.expectCall(address(weth), abi.encodeCall(MockWETH.withdraw, (sellerPayout)), 0);
        vm.expectCall(address(weth), abi.encodeCall(MockWETH.withdraw, (keeperFee)), 1);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active, "buy order should be filled");
        assertFalse(exchange.getOrder(sellId).active, "sell order should be filled");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 100 ether);
        assertEq(weth.balanceOf(address(rejecter)), sellerPayout);
        assertEq(address(rejecter).balance, 0);
        assertEq(address(this).balance - keeperETHBefore, keeperFee);
        assertEq(weth.balanceOf(address(exchange)), sellerPayout);
        assertEq(address(exchange).balance, 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    function test_nativeETH_batchNotBlockedByEthRejectingMaker() public {
        RejectETHReceiver rejecter = new RejectETHReceiver();
        address charlie = makeAddr("charlie");
        tokenB.mint(address(rejecter), 100 ether);
        tokenB.mint(charlie, 100 ether);
        rejecter.approveToken(address(tokenB), address(exchange));
        vm.prank(charlie);
        tokenB.approve(address(exchange), type(uint256).max);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 300 ether }(
            address(weth), address(tokenB), 300 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 bobSellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );
        uint256 rejecterSellId =
            rejecter.createOrder(exchange, address(tokenB), address(weth), 100 ether, RAY, false);
        vm.prank(charlie);
        uint256 charlieSellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256[] memory sellIds = new uint256[](3);
        sellIds[0] = bobSellId;
        sellIds[1] = rejecterSellId;
        sellIds[2] = charlieSellId;

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobETHBefore = bob.balance;
        uint256 charlieETHBefore = charlie.balance;
        uint256 keeperETHBefore = address(this).balance;

        exchange.matchOrdersBatch(buyId, sellIds, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(bobSellId).active);
        assertFalse(exchange.getOrder(rejecterSellId).active);
        assertFalse(exchange.getOrder(charlieSellId).active);
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 300 ether);
        assertEq(bob.balance - bobETHBefore, 99.9 ether);
        assertEq(charlie.balance - charlieETHBefore, 99.9 ether);
        assertEq(weth.balanceOf(address(rejecter)), 99.9 ether);
        assertEq(address(rejecter).balance, 0);
        assertEq(address(this).balance - keeperETHBefore, 0.3 ether);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    function test_nativeETH_gasGriefingMakerCannotDrainKeeper() public {
        GasGriefingETHReceiver griefer = new GasGriefingETHReceiver();
        tokenB.mint(address(griefer), 100 ether);
        griefer.approveToken(address(tokenB), address(exchange));

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        uint256 sellId =
            griefer.createOrder(exchange, address(tokenB), address(weth), 100 ether, RAY, false);
        uint256 aliceBBefore = tokenB.balanceOf(alice);

        uint256 gasBefore = gasleft();
        exchange.matchOrders{ gas: 5_000_000 }(buyId, sellId, block.timestamp + 1);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("gas used by gas-griefing maker payout", gasUsed);
        assertLt(gasUsed, 400_000, "maker payout gas must remain bounded");
        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(sellId).active);
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 100 ether);
        assertEq(weth.balanceOf(address(griefer)), 99.9 ether);
        assertEq(address(griefer).balance, 0);
    }

    function test_nativeETH_returnDataBombMakerPaidInWeth() public {
        ReturnDataBombETHReceiver bomb = new ReturnDataBombETHReceiver();
        tokenB.mint(address(bomb), 100 ether);
        bomb.approveToken(address(tokenB), address(exchange));

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        uint256 sellId =
            bomb.createOrder(exchange, address(tokenB), address(weth), 100 ether, RAY, false);
        uint256 aliceBBefore = tokenB.balanceOf(alice);

        uint256 beforeMatch = vm.snapshotState();
        vm.etch(address(bomb), type(RejectETHReceiver).runtimeCode);
        uint256 gasBefore = gasleft();
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);
        uint256 plainRevertGas = gasBefore - gasleft();
        assertTrue(vm.revertToStateAndDelete(beforeMatch));

        vm.expectCall(address(bomb), 99.9 ether, bytes(""));
        gasBefore = gasleft();
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);
        uint256 largeRevertGas = gasBefore - gasleft();

        assertLt(largeRevertGas, plainRevertGas + 8_000, "large revert data must not be copied");

        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(sellId).active);
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 100 ether);
        assertEq(weth.balanceOf(address(bomb)), 99.9 ether);
        assertEq(address(bomb).balance, 0);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    function test_nativeETH_treasuryAndKeeperHappyPath() public {
        address treasuryAddr = makeAddr("treasury");
        address keeperAddr = makeAddr("keeper");
        exchange.setProtocolFee(treasuryAddr, 200);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 bobETHBefore = bob.balance;
        uint256 keeperETHBefore = keeperAddr.balance;
        uint256 treasuryETHBefore = treasuryAddr.balance;

        vm.prank(keeperAddr);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertEq(bob.balance - bobETHBefore, 97.9 ether);
        assertEq(keeperAddr.balance - keeperETHBefore, 0.1 ether);
        assertEq(treasuryAddr.balance - treasuryETHBefore, 2 ether);
        assertEq(weth.balanceOf(keeperAddr), 0);
        assertEq(weth.balanceOf(treasuryAddr), 0);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
    }

    function test_nativeETH_nonPayableAndRejectingTreasuryPaidInWeth() public {
        NonPayableETHReceiver nonPayableTreasury = new NonPayableETHReceiver();
        RejectETHReceiver rejectTreasury = new RejectETHReceiver();

        address[2] memory treasuries = [address(nonPayableTreasury), address(rejectTreasury)];
        for (uint256 i = 0; i < treasuries.length; i++) {
            address treasuryAddr = treasuries[i];
            exchange.setProtocolFee(treasuryAddr, 200);

            vm.prank(alice);
            uint256 buyId = exchange.createOrder{ value: 100 ether }(
                address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
            );
            vm.prank(bob);
            uint256 sellId = exchange.createOrder(
                address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
            );

            uint256 bobETHBefore = bob.balance;
            uint256 keeperETHBefore = address(this).balance;
            exchange.matchOrders(buyId, sellId, block.timestamp + 1);

            assertFalse(exchange.getOrder(buyId).active);
            assertFalse(exchange.getOrder(sellId).active);
            assertEq(bob.balance - bobETHBefore, 97.9 ether);
            assertEq(address(this).balance - keeperETHBefore, 0.1 ether);
            assertEq(weth.balanceOf(treasuryAddr), 2 ether);
            assertEq(treasuryAddr.balance, 0);
            assertEq(weth.balanceOf(address(exchange)), 0);
            assertEq(address(exchange).balance, 0);
            assertEq(tokenB.balanceOf(address(exchange)), 0);
        }
    }

    function test_nativeETH_nonPayableAndRejectingKeeperPaidInWeth() public {
        NonPayableETHReceiver nonPayableKeeper = new NonPayableETHReceiver();
        RejectETHReceiver rejectKeeper = new RejectETHReceiver();
        address treasuryAddr = makeAddr("treasury");
        exchange.setProtocolFee(treasuryAddr, 200);

        NonPayableETHReceiver[2] memory keepers =
            [nonPayableKeeper, NonPayableETHReceiver(address(rejectKeeper))];
        for (uint256 i = 0; i < keepers.length; i++) {
            NonPayableETHReceiver keeper = keepers[i];

            vm.prank(alice);
            uint256 buyId = exchange.createOrder{ value: 100 ether }(
                address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
            );
            vm.prank(bob);
            uint256 sellId = exchange.createOrder(
                address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
            );

            uint256 bobETHBefore = bob.balance;
            uint256 treasuryETHBefore = treasuryAddr.balance;
            keeper.matchOrders(exchange, buyId, sellId, block.timestamp + 1);

            assertFalse(exchange.getOrder(buyId).active);
            assertFalse(exchange.getOrder(sellId).active);
            assertEq(bob.balance - bobETHBefore, 97.9 ether);
            assertEq(treasuryAddr.balance - treasuryETHBefore, 2 ether);
            assertEq(weth.balanceOf(address(keeper)), 0.1 ether);
            assertEq(address(keeper).balance, 0);
            assertEq(weth.balanceOf(address(exchange)), 0);
            assertEq(address(exchange).balance, 0);
        }
    }

    function test_nativeETH_rejectingTreasuryAndKeeperBothPaidInWeth() public {
        RejectETHReceiver rejectTreasury = new RejectETHReceiver();
        RejectETHReceiver rejectKeeper = new RejectETHReceiver();
        exchange.setProtocolFee(address(rejectTreasury), 200);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 bobETHBefore = bob.balance;
        rejectKeeper.matchOrders(exchange, buyId, sellId, block.timestamp + 1);

        assertEq(bob.balance - bobETHBefore, 97.9 ether);
        assertEq(weth.balanceOf(address(rejectKeeper)), 0.1 ether);
        assertEq(weth.balanceOf(address(rejectTreasury)), 2 ether);
        assertEq(address(rejectKeeper).balance, 0);
        assertEq(address(rejectTreasury).balance, 0);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
    }

    function test_nativeETH_gasGriefingTreasuryCannotDrainKeeper() public {
        GasGriefingETHReceiver griefTreasury = new GasGriefingETHReceiver();
        exchange.setProtocolFee(address(griefTreasury), 200);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 bobETHBefore = bob.balance;
        uint256 keeperETHBefore = address(this).balance;
        uint256 gasBefore = gasleft();
        exchange.matchOrders{ gas: 5_000_000 }(buyId, sellId, block.timestamp + 1);
        uint256 gasUsed = gasBefore - gasleft();

        assertLt(gasUsed, 450_000, "treasury payout gas must remain bounded");
        assertEq(bob.balance - bobETHBefore, 97.9 ether);
        assertEq(address(this).balance - keeperETHBefore, 0.1 ether);
        assertEq(weth.balanceOf(address(griefTreasury)), 2 ether);
        assertEq(address(griefTreasury).balance, 0);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
    }

    function test_nativeETH_gasGriefingKeeperPaidInWeth() public {
        GasGriefingETHReceiver griefKeeper = new GasGriefingETHReceiver();
        address treasuryAddr = makeAddr("treasury");
        exchange.setProtocolFee(treasuryAddr, 200);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 bobETHBefore = bob.balance;
        uint256 treasuryETHBefore = treasuryAddr.balance;
        uint256 gasBefore = gasleft();
        griefKeeper.matchOrders{ gas: 5_000_000 }(exchange, buyId, sellId, block.timestamp + 1);
        uint256 gasUsed = gasBefore - gasleft();

        assertLt(gasUsed, 450_000, "keeper payout gas must remain bounded");
        assertEq(bob.balance - bobETHBefore, 97.9 ether);
        assertEq(treasuryAddr.balance - treasuryETHBefore, 2 ether);
        assertEq(weth.balanceOf(address(griefKeeper)), 0.1 ether);
        assertEq(address(griefKeeper).balance, 0);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
    }

    function test_nativeETH_returnDataBombTreasuryAndKeeperPaidInWeth() public {
        ReturnDataBombETHReceiver bombTreasury = new ReturnDataBombETHReceiver();
        ReturnDataBombETHReceiver bombKeeper = new ReturnDataBombETHReceiver();
        exchange.setProtocolFee(address(bombTreasury), 200);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 beforeMatch = vm.snapshotState();
        vm.etch(address(bombTreasury), type(RejectETHReceiver).runtimeCode);
        vm.etch(address(bombKeeper), type(RejectETHReceiver).runtimeCode);
        uint256 gasBefore = gasleft();
        bombKeeper.matchOrders(exchange, buyId, sellId, block.timestamp + 1);
        uint256 plainRevertGas = gasBefore - gasleft();
        assertTrue(vm.revertToStateAndDelete(beforeMatch));

        uint256 bobETHBefore = bob.balance;
        vm.expectCall(address(bombKeeper), 0.1 ether, bytes(""));
        vm.expectCall(address(bombTreasury), 2 ether, bytes(""));
        gasBefore = gasleft();
        bombKeeper.matchOrders(exchange, buyId, sellId, block.timestamp + 1);
        uint256 largeRevertGas = gasBefore - gasleft();

        assertLt(largeRevertGas, plainRevertGas + 16_000, "large revert data must not be copied");
        assertEq(bob.balance - bobETHBefore, 97.9 ether);
        assertEq(weth.balanceOf(address(bombKeeper)), 0.1 ether);
        assertEq(weth.balanceOf(address(bombTreasury)), 2 ether);
        assertEq(address(bombKeeper).balance, 0);
        assertEq(address(bombTreasury).balance, 0);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
    }

    function test_nativeETH_prefunded_rejectingTreasuryAndKeeperPaidInWeth() public {
        RejectETHReceiver rejectTreasury = new RejectETHReceiver();
        RejectETHReceiver rejectKeeper = new RejectETHReceiver();
        exchange.setProtocolFee(address(rejectTreasury), 200);

        vm.prank(alice);
        weth.deposit{ value: 100 ether }();
        vm.prank(alice);
        uint256 buyId =
            exchange.createOrder(address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true);
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 sellerPayout = 97.9 ether;
        uint256 keeperFee = 0.1 ether;
        uint256 protocolFee = 2 ether;
        vm.deal(address(exchange), keeperFee + protocolFee);

        uint256 bobETHBefore = bob.balance;
        vm.expectCall(address(weth), abi.encodeCall(MockWETH.withdraw, (sellerPayout)), 1);
        vm.expectCall(address(weth), abi.encodeCall(MockWETH.withdraw, (keeperFee)), 0);
        vm.expectCall(address(weth), abi.encodeCall(MockWETH.withdraw, (protocolFee)), 0);
        rejectKeeper.matchOrders(exchange, buyId, sellId, block.timestamp + 1);

        assertEq(bob.balance - bobETHBefore, sellerPayout);
        assertEq(weth.balanceOf(address(rejectKeeper)), keeperFee);
        assertEq(weth.balanceOf(address(rejectTreasury)), protocolFee);
        assertEq(address(rejectKeeper).balance, 0);
        assertEq(address(rejectTreasury).balance, 0);
        assertEq(weth.balanceOf(address(exchange)), keeperFee + protocolFee);
        assertEq(address(exchange).balance, 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    function test_nativeETH_batchNotBlockedByRejectingOrGriefingTreasuryAndKeeper() public {
        GasGriefingETHReceiver griefTreasury = new GasGriefingETHReceiver();
        ReturnDataBombETHReceiver bombKeeper = new ReturnDataBombETHReceiver();
        exchange.setProtocolFee(address(griefTreasury), 200);

        address charlie = makeAddr("charlie");
        tokenB.mint(charlie, 100 ether);
        vm.prank(charlie);
        tokenB.approve(address(exchange), type(uint256).max);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 200 ether }(
            address(weth), address(tokenB), 200 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 bobSellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );
        vm.prank(charlie);
        uint256 charlieSellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256[] memory sellIds = new uint256[](2);
        sellIds[0] = bobSellId;
        sellIds[1] = charlieSellId;

        uint256 bobETHBefore = bob.balance;
        uint256 charlieETHBefore = charlie.balance;
        bombKeeper.matchOrdersBatch{ gas: 5_000_000 }(exchange, buyId, sellIds, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active);
        assertFalse(exchange.getOrder(bobSellId).active);
        assertFalse(exchange.getOrder(charlieSellId).active);
        assertEq(bob.balance - bobETHBefore, 97.9 ether);
        assertEq(charlie.balance - charlieETHBefore, 97.9 ether);
        assertEq(weth.balanceOf(address(bombKeeper)), 0.2 ether);
        assertEq(weth.balanceOf(address(griefTreasury)), 4 ether);
        assertEq(address(bombKeeper).balance, 0);
        assertEq(address(griefTreasury).balance, 0);
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    function test_nativeETH_lowGasFeePayoutRevertsInsteadOfPayingWeth() public {
        address treasuryAddr = makeAddr("treasury");
        exchange.setProtocolFee(treasuryAddr, 200);

        vm.prank(alice);
        uint256 buyId = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        exchange.setProtocolFee(address(0), 0);
        // Pass enough gas to clear sell.maker (>250k) but starve keeperFee (<=250k remaining).
        vm.expectRevert(InsufficientGasForPayout.selector);
        exchange.matchOrders{ gas: 310_000 }(buyId, sellId, block.timestamp + 1);
        exchange.setProtocolFee(treasuryAddr, 200);

        // Pass enough gas to clear sell.maker and keeperFee (>250k) but starve treasury (<=250k).
        vm.expectRevert(InsufficientGasForPayout.selector);
        exchange.matchOrders{ gas: 325_000 }(buyId, sellId, block.timestamp + 1);

        assertTrue(exchange.getOrder(buyId).active);
        assertTrue(exchange.getOrder(sellId).active);
        assertEq(weth.balanceOf(treasuryAddr), 0);
        assertEq(weth.balanceOf(address(this)), 0);

        uint256 treasuryETHBefore = treasuryAddr.balance;
        exchange.matchOrders{ gas: 5_000_000 }(buyId, sellId, block.timestamp + 1);
        assertEq(treasuryAddr.balance - treasuryETHBefore, 2 ether);
        assertEq(weth.balanceOf(treasuryAddr), 0);
    }

    function test_nativeETH_zeroProtocolFeeAndDustFeePaths() public {
        // 1. Zero protocolFeeBps with zero-address treasury skips treasury payout.
        exchange.setProtocolFee(address(0), 0);
        vm.prank(alice);
        uint256 buyId1 = exchange.createOrder{ value: 100 ether }(
            address(weth), address(tokenB), 100 ether, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId1 = exchange.createOrder(
            address(tokenB), address(weth), 100 ether, RAY, 0, 0, 0, 0, false
        );

        uint256 bobETHBefore = bob.balance;
        exchange.matchOrders(buyId1, sellId1, block.timestamp + 1);
        assertEq(bob.balance - bobETHBefore, 99.9 ether);

        // 2. Non-zero protocolFeeBps with sub-threshold notional where protocolFee == 0 and keeperFee == 0.
        NonPayableETHReceiver nonPayableTreasury = new NonPayableETHReceiver();
        exchange.setProtocolFee(address(nonPayableTreasury), 200);
        vm.prank(alice);
        uint256 buyId2 = exchange.createOrder{ value: 49 }(
            address(weth), address(tokenB), 49, RAY, 0, 0, 0, 0, true
        );
        vm.prank(bob);
        uint256 sellId2 =
            exchange.createOrder(address(tokenB), address(weth), 49, RAY, 0, 0, 0, 0, false);

        bobETHBefore = bob.balance;
        exchange.matchOrders(buyId2, sellId2, block.timestamp + 1);
        assertEq(bob.balance - bobETHBefore, 49);
        assertEq(weth.balanceOf(address(nonPayableTreasury)), 0);
        assertEq(address(nonPayableTreasury).balance, 0);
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

    // ----------------------------------------------------
    // Settlement Rounding & Dust Conservation Tests (Issue #36)
    // ----------------------------------------------------

    /// @notice Buyer-limiting at RAY + 1 fills buy cleanly; at 3 * RAY with unspendable 1-wei
    /// remainder it auto-refunds instead of locking permanently.
    function test_dust_permanentLock() public {
        // Case 1: price = RAY + 1, buy = 7, sell = 7 -> executed = 6, notional = 7, sell keeps 1
        uint256 price = RAY + 1;
        uint256 buyId = _createBuyOrder(alice, 7, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, 7, price, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        Order memory buy = exchange.getOrder(buyId);
        Order memory sell = exchange.getOrder(sellId);

        assertFalse(buy.active, "buy order should be completely filled");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 6, "buyer should receive 6 wei");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 7, "seller should receive full 7 wei");
        assertTrue(sell.active, "sell order should have 1 wei remaining");
        assertEq(sell.remainingIn, 1);

        uint256 buyId2 = _createBuyOrder(alice, 100, price, 0, 0);
        exchange.matchOrders(buyId2, sellId, block.timestamp + 1);
        assertFalse(exchange.getOrder(sellId).active, "sell remainder should fill");

        vm.prank(alice);
        exchange.cancelOrder(buyId2);

        // Case 2: price = 3 * RAY, buy = 10, sell = 10 -> 1 wei buy remainder auto-refunded cleanly
        uint256 aliceAStart = tokenA.balanceOf(alice);
        uint256 buyId3 = _createBuyOrder(alice, 10, 3 * RAY, 0, 0);
        uint256 sellId3 = _createSellOrder(bob, 10, 3 * RAY, 0, 0);
        aliceBBefore = tokenB.balanceOf(alice);
        bobABefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId3, sellId3, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId3).active, "buy must close after dust refund");
        assertEq(exchange.getOrder(buyId3).remainingIn, 0, "buy remainingIn cleared");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 3, "alice buys 3 tokenB");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 9, "bob receives 9 tokenA");
        assertEq(aliceAStart - tokenA.balanceOf(alice), 9, "1 wei dust refunded to alice");
        assertEq(exchange.getOrder(sellId3).remainingIn, 7, "sell retains 7");

        vm.prank(bob);
        exchange.cancelOrder(sellId3);

        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange tokenA must balance to 0");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange tokenB must balance to 0");
    }

    /// @notice Buyer-limiting at RAY / 3 consumes full remainingIn with exact conservation.
    function test_dust_roundingEdgeCase_rayDiv3() public {
        uint256 price = RAY / 3;
        uint256 buyId = _createBuyOrder(alice, 7, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, 100, price, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active, "buy order should be filled");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 21, "buyer should receive 21 wei");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 7, "seller should receive 7 wei");

        Order memory sell = exchange.getOrder(sellId);
        assertTrue(sell.active);
        assertEq(sell.remainingIn, 79);

        vm.prank(bob);
        exchange.cancelOrder(sellId);
        assertEq(tokenA.balanceOf(address(exchange)), 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    /// @notice Buyer-limiting at 3 * RAY - 1 fills 3 for 9 and auto-refunds the 1-wei buy change.
    function test_dust_roundingEdgeCase_3xRayMinus1() public {
        uint256 price = 3 * RAY - 1;
        uint256 aliceAStart = tokenA.balanceOf(alice);
        uint256 buyId = _createBuyOrder(alice, 10, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, 10, price, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active, "buy order should close on dust refund");
        assertEq(exchange.getOrder(buyId).remainingIn, 0, "buy remainingIn must be 0");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 3, "buyer should receive 3 wei");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 9, "seller should receive 9 wei");
        assertEq(aliceAStart - tokenA.balanceOf(alice), 9, "1 wei change auto-refunded");

        Order memory sell = exchange.getOrder(sellId);
        assertTrue(sell.active);
        assertEq(sell.remainingIn, 7);

        uint256 buyId2 = _createBuyOrder(alice, 100, price, 0, 0);
        exchange.matchOrders(buyId2, sellId, block.timestamp + 1);
        assertFalse(exchange.getOrder(sellId).active);

        vm.prank(alice);
        exchange.cancelOrder(buyId2);
        assertEq(tokenA.balanceOf(address(exchange)), 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    /// @notice Seller-limiting fills complete across prices while buyer-limiting with high price
    /// auto-refunds unspendable buyer change cleanly.
    function test_dust_sellerLimiting_exactFillAndConservation() public {
        // Seller-limiting at price < RAY (RAY / 3): full 7 sold for ceil(7 * (RAY/3) / RAY) = 3
        uint256 buyId1 = _createBuyOrder(alice, 100, RAY / 3, 0, 0);
        uint256 sellId1 = _createSellOrder(bob, 7, RAY / 3, 0, 0);
        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        exchange.matchOrders(buyId1, sellId1, block.timestamp + 1);
        assertFalse(exchange.getOrder(sellId1).active, "sell must fill at RAY / 3");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 7);
        assertEq(tokenA.balanceOf(bob) - bobABefore, 3);
        assertEq(exchange.getOrder(buyId1).remainingIn, 97);

        // Seller-limiting at price > RAY (3 * RAY - 1): full 7 sold for ceil(7*(3*RAY-1)/RAY) = 21
        uint256 buyId2 = _createBuyOrder(alice, 100, 3 * RAY - 1, 0, 0);
        uint256 sellId2 = _createSellOrder(bob, 7, 3 * RAY - 1, 0, 0);
        aliceBBefore = tokenB.balanceOf(alice);
        bobABefore = tokenA.balanceOf(bob);
        exchange.matchOrders(buyId2, sellId2, block.timestamp + 1);
        assertFalse(exchange.getOrder(sellId2).active, "sell must fill at 3 * RAY - 1");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 7);
        assertEq(tokenA.balanceOf(bob) - bobABefore, 21);
        assertEq(exchange.getOrder(buyId2).remainingIn, 79);

        // Buyer-limiting at 4 * RAY with 9 quote vs 10 base: fills 2 for 8, auto-refunds 1 wei
        uint256 aliceAStart = tokenA.balanceOf(alice);
        uint256 buyId3 = _createBuyOrder(alice, 9, 4 * RAY, 0, 0);
        uint256 sellId3 = _createSellOrder(bob, 10, 4 * RAY, 0, 0);
        aliceBBefore = tokenB.balanceOf(alice);
        bobABefore = tokenA.balanceOf(bob);
        exchange.matchOrders(buyId3, sellId3, block.timestamp + 1);
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 2, "executedQuantity must be 2");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 8, "notionalAmount must be 8");
        assertEq(aliceAStart - tokenA.balanceOf(alice), 8, "1 wei buy dust auto-refunded");
        assertFalse(exchange.getOrder(buyId3).active, "buy must deactivate on dust refund");
        assertEq(exchange.getOrder(buyId3).remainingIn, 0, "buy remainingIn must be 0");
        assertEq(exchange.getOrder(sellId3).remainingIn, 8);

        vm.prank(alice);
        exchange.cancelOrder(buyId1);
        vm.prank(alice);
        exchange.cancelOrder(buyId2);
        vm.prank(bob);
        exchange.cancelOrder(sellId3);
        assertEq(tokenA.balanceOf(address(exchange)), 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    /// @notice Orders smaller than 1 unit of counter-token revert ZeroAmount and stay cancellable.
    function test_dust_subUnitOrder_revertsZeroAmountAndCancelsCleanly() public {
        // High price: 1 wei of quote cannot buy 1 wei of asset at 3 * RAY
        uint256 buyId = _createBuyOrder(alice, 1, 3 * RAY, 0, 0);
        uint256 sellId = _createSellOrder(bob, 100, 3 * RAY, 0, 0);

        vm.expectRevert(ZeroAmount.selector);
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        uint256 aliceABefore = tokenA.balanceOf(alice);
        vm.prank(alice);
        exchange.cancelOrder(buyId);
        assertEq(tokenA.balanceOf(alice), aliceABefore + 1);

        // Low price: 1 wei of asset is worth < 1 wei of quote at RAY / 3
        uint256 buyId2 = _createBuyOrder(alice, 100, RAY / 3, 0, 0);
        uint256 sellId2 = _createSellOrder(bob, 1, RAY / 3, 0, 0);

        vm.expectRevert(ZeroAmount.selector);
        exchange.matchOrders(buyId2, sellId2, block.timestamp + 1);

        uint256 bobBBefore = tokenB.balanceOf(bob);
        vm.prank(bob);
        exchange.cancelOrder(sellId2);
        assertEq(tokenB.balanceOf(bob), bobBBefore + 1);

        vm.prank(bob);
        exchange.cancelOrder(sellId);
        vm.prank(alice);
        exchange.cancelOrder(buyId2);
        assertEq(tokenA.balanceOf(address(exchange)), 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    /// @notice Buyer-limiting at very high price auto-refunds unspendable change instead of
    /// overpaying or trapping dust.
    function test_dust_highPrice_noBuyerOverpayment() public {
        uint256 price = 1000 * RAY;
        uint256 aliceAStart = tokenA.balanceOf(alice);
        uint256 buyId = _createBuyOrder(alice, 1499, price, 0, 0);
        uint256 sellId = _createSellOrder(bob, 100, price, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        uint256 keeperABefore = tokenA.balanceOf(address(this));

        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 1, "executedQuantity must be 1");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 999, "seller receives 1000 - 1 keeper fee");
        assertEq(tokenA.balanceOf(address(this)) - keeperABefore, 1, "keeper receives 1 wei fee");
        assertEq(aliceAStart - tokenA.balanceOf(alice), 1000, "499 wei dust auto-refunded");

        Order memory buy = exchange.getOrder(buyId);
        assertFalse(buy.active, "buy must deactivate after dust refund");
        assertEq(buy.remainingIn, 0, "buy remainingIn must be 0");

        vm.prank(bob);
        exchange.cancelOrder(sellId);
        assertEq(tokenA.balanceOf(address(exchange)), 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    /// @notice Low-price sub-unit sellers revert cleanly, and full 1e9 asset fill pays 1 wei.
    function test_dust_lowPrice_antiDrain() public {
        uint256 price = RAY / 1e9;

        // 1 wei of asset is worth < 1 wei of quote -> must revert ZeroAmount()
        uint256 buyId1 = _createBuyOrder(alice, 100, price, 0, 0);
        uint256 sellId1 = _createSellOrder(bob, 1, price, 0, 0);
        vm.expectRevert(ZeroAmount.selector);
        exchange.matchOrders(buyId1, sellId1, block.timestamp + 1);

        // 1e9 wei of asset equals 1 wei quote cleanly with zero overpayment
        uint256 buyId2 = _createBuyOrder(alice, 100, price, 0, 0);
        uint256 sellId2 = _createSellOrder(bob, 1e9, price, 0, 0);

        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId2, sellId2, block.timestamp + 1);

        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 1e9);
        assertEq(tokenA.balanceOf(bob) - bobABefore, 1, "buyer pays 1");
        assertFalse(exchange.getOrder(sellId2).active, "sell must fill cleanly");
        assertEq(exchange.getOrder(buyId2).remainingIn, 99);

        vm.prank(alice);
        exchange.cancelOrder(buyId1);
        vm.prank(bob);
        exchange.cancelOrder(sellId1);
        vm.prank(alice);
        exchange.cancelOrder(buyId2);
        assertEq(tokenA.balanceOf(address(exchange)), 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    /// @notice Auto-refunds unspendable buyer dust at prices > 2*RAY and charges zero fees
    /// on the refunded dust.
    function test_dust_autoRefund_buyRemainder_highPriceAndFees() public {
        // Case 1: price = 3 * RAY, buy = 10, sell = 10 -> executed = 3, seller = 9, refund = 1
        uint256 aliceAStart = tokenA.balanceOf(alice);
        uint256 buyId1 = _createBuyOrder(alice, 10, 3 * RAY, 0, 0);
        uint256 sellId1 = _createSellOrder(bob, 10, 3 * RAY, 0, 0);
        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId1, sellId1, block.timestamp + 1);

        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 3, "executedQuantity must be 3");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 9, "seller receives 9");
        assertEq(aliceAStart - tokenA.balanceOf(alice), 9, "buyer refunded 1 wei tokenA");
        assertFalse(exchange.getOrder(buyId1).active, "buy must be deactivated");
        assertEq(exchange.getOrder(buyId1).remainingIn, 0, "buy remainingIn must be 0");
        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds 0 tokenA");

        // Case 2: price = 4 * RAY, buy = 9, sell = 10 -> executed = 2, seller = 8, refund = 1
        aliceAStart = tokenA.balanceOf(alice);
        uint256 buyId2 = _createBuyOrder(alice, 9, 4 * RAY, 0, 0);
        uint256 sellId2 = _createSellOrder(bob, 10, 4 * RAY, 0, 0);
        aliceBBefore = tokenB.balanceOf(alice);
        bobABefore = tokenA.balanceOf(bob);

        exchange.matchOrders(buyId2, sellId2, block.timestamp + 1);

        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 2, "executedQuantity must be 2");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 8, "seller receives 8");
        assertEq(aliceAStart - tokenA.balanceOf(alice), 8, "buyer refunded 1 wei tokenA");
        assertFalse(exchange.getOrder(buyId2).active, "buy must be deactivated");
        assertEq(exchange.getOrder(buyId2).remainingIn, 0, "buy remainingIn must be 0");
        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds 0 tokenA");

        // Fee-bearing case: protocolFeeBps = 200, price = 4 * RAY, buy = 10_001, sell = 5_000
        address treasuryAddr = makeAddr("treasury");
        exchange.setProtocolFee(treasuryAddr, 200);
        aliceAStart = tokenA.balanceOf(alice);
        uint256 buyId3 = _createBuyOrder(alice, 10_001, 4 * RAY, 0, 0);
        uint256 sellId3 = _createSellOrder(bob, 5_000, 4 * RAY, 0, 0);
        bobABefore = tokenA.balanceOf(bob);
        uint256 keeperABefore = tokenA.balanceOf(address(this));

        exchange.matchOrders(buyId3, sellId3, block.timestamp + 1);

        // 10_001 -> executed 2_500, notional 10_000, refund 1 (zero fees on refund)
        assertEq(tokenA.balanceOf(address(this)) - keeperABefore, 10, "keeper fee on 10_000");
        assertEq(tokenA.balanceOf(treasuryAddr), 200, "protocol fee on 10_000");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 9_790, "seller net = 10_000 - 210");
        assertEq(aliceAStart - tokenA.balanceOf(alice), 10_000, "buyer refunded 1 wei fee-free");
        assertFalse(exchange.getOrder(buyId3).active);
        assertEq(exchange.getOrder(buyId3).remainingIn, 0);
        assertEq(tokenA.balanceOf(address(exchange)), 0);

        vm.prank(bob);
        exchange.cancelOrder(sellId1);
        vm.prank(bob);
        exchange.cancelOrder(sellId2);
        vm.prank(bob);
        exchange.cancelOrder(sellId3);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    /// @notice Batch matching exits cleanly when primary closes via buy dust refund
    /// without attempting further matches against the deactivated primary.
    function test_dust_matchOrdersBatch_autoRefund_exitsCleanly() public {
        uint256 aliceAStart = tokenA.balanceOf(alice);
        uint256 aliceBStart = tokenB.balanceOf(alice);
        uint256 bobAStart = tokenA.balanceOf(bob);

        uint256 buyId = _createBuyOrder(alice, 10, 3 * RAY, 0, 0);
        uint256[] memory sellIds = new uint256[](3);
        sellIds[0] = _createSellOrder(bob, 2, 3 * RAY, 0, 0);
        sellIds[1] = _createSellOrder(bob, 10, 3 * RAY, 0, 0);
        sellIds[2] = _createSellOrder(bob, 10, 3 * RAY, 0, 0);

        exchange.matchOrdersBatch(buyId, sellIds, block.timestamp + 1);

        // sellIds[0]: 2 bought for 6; sellIds[1]: 1 bought for 3 -> 1 wei buy dust refunded, break
        assertFalse(exchange.getOrder(buyId).active, "buy primary deactivated");
        assertEq(exchange.getOrder(buyId).remainingIn, 0, "buy remainingIn == 0");
        assertEq(tokenB.balanceOf(alice) - aliceBStart, 3);
        assertEq(tokenA.balanceOf(bob) - bobAStart, 9);
        assertEq(aliceAStart - tokenA.balanceOf(alice), 9, "1 wei dust refunded");
        assertFalse(exchange.getOrder(sellIds[0]).active);
        assertEq(exchange.getOrder(sellIds[1]).remainingIn, 9);
        assertTrue(exchange.getOrder(sellIds[2]).active);
        assertEq(exchange.getOrder(sellIds[2]).remainingIn, 10, "sellIds[2] untouched");

        vm.prank(bob);
        exchange.cancelOrder(sellIds[1]);
        vm.prank(bob);
        exchange.cancelOrder(sellIds[2]);
        assertEq(tokenA.balanceOf(address(exchange)), 0);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    struct FuzzDustCtx {
        address treasury;
        uint256 totalABefore;
        uint256 nonAliceABefore;
        uint256 aliceBBefore;
        uint256 totalBBefore;
        uint256 buyId;
        uint256 sellId;
    }

    function _totalTokenA(address treasuryAddr) internal view returns (uint256) {
        return tokenA.balanceOf(alice) + tokenA.balanceOf(bob) + tokenA.balanceOf(address(this))
            + tokenA.balanceOf(treasuryAddr);
    }

    function _assertDustInvariants(
        FuzzDustCtx memory ctx,
        uint256 buyAmt,
        uint256 sellAmt,
        uint256 price
    ) internal {
        uint256 notionalPaid = (_totalTokenA(ctx.treasury) - tokenA.balanceOf(alice))
            - ctx.nonAliceABefore;
        uint256 qtyReceived = tokenB.balanceOf(alice) - ctx.aliceBBefore;

        assertLe(notionalPaid, buyAmt, "notional exceeded buy.remainingIn");
        assertLe(qtyReceived, sellAmt, "executedQuantity exceeded sell.remainingIn");

        // Verify exact settlement branch and ceiling bound
        uint256 affordable = MathUtils.mulDiv(buyAmt, RAY, price);
        uint256 expectedExec = affordable < sellAmt ? affordable : sellAmt;
        assertEq(qtyReceived, expectedExec, "unexpected executedQuantity branch");
        assertGe(notionalPaid * RAY, qtyReceived * price, "notional rounded down");
        assertLt(notionalPaid * RAY, qtyReceived * price + RAY, "notional over-rounded >= 1 unit");

        Order memory buy = exchange.getOrder(ctx.buyId);
        Order memory sell = exchange.getOrder(ctx.sellId);

        if (buy.active) {
            assertEq(buy.remainingIn, buyAmt - notionalPaid, "unexpected buy remainingIn");
            if (price / 2 > RAY) {
                assertGe(
                    MathUtils.mulDiv(buy.remainingIn, RAY, price / 2),
                    1,
                    "active buy order left with provably unspendable dust"
                );
            }
            vm.prank(alice);
            exchange.cancelOrder(ctx.buyId);
        } else if (buyAmt > notionalPaid) {
            assertEq(buy.remainingIn, 0, "dust-refunded buy must have remainingIn == 0");
            assertGt(price / 2, RAY, "buy closed early when cheaper ask could fill <= RAY");
            assertEq(
                MathUtils.mulDiv(buyAmt - notionalPaid, RAY, price / 2),
                0,
                "buy closed early despite fillable remainder at cheaper ask"
            );
        }

        if (sell.active) {
            assertEq(sell.remainingIn, sellAmt - qtyReceived, "unexpected sell remainingIn");
            vm.prank(bob);
            exchange.cancelOrder(ctx.sellId);
        } else {
            assertEq(sellAmt, qtyReceived, "sell closed early with unspent remainder");
        }
    }

    /// @notice Fuzzes arbitrary order amounts, prices, and protocol fees to verify exact
    /// balance conservation, solvency, both settlement branches, and zero premature dust closure.
    function testFuzz_settlement_solvencyAndNoBuyerDust(
        uint96 buyAmt,
        uint96 sellAmt,
        uint128 price,
        uint16 feeBps
    ) public {
        vm.assume(buyAmt > 0 && sellAmt > 0);
        vm.assume(price > 0);
        feeBps = uint16(bound(feeBps, 0, 500));

        {
            uint256 affordable = MathUtils.mulDiv(buyAmt, RAY, price);
            uint256 execQty = affordable < sellAmt ? affordable : sellAmt;
            vm.assume(MathUtils.mulDiv(execQty, price, RAY) > 0);
        }

        tokenA.mint(alice, buyAmt);
        tokenB.mint(bob, sellAmt);
        FuzzDustCtx memory ctx;
        ctx.treasury = makeAddr("treasury");
        exchange.setProtocolFee(ctx.treasury, feeBps);

        ctx.totalABefore = _totalTokenA(ctx.treasury);
        ctx.nonAliceABefore = ctx.totalABefore - tokenA.balanceOf(alice);
        ctx.aliceBBefore = tokenB.balanceOf(alice);
        ctx.totalBBefore = ctx.aliceBBefore + tokenB.balanceOf(bob);

        ctx.buyId = _createBuyOrder(alice, buyAmt, price, 0, 0);
        ctx.sellId = _createSellOrder(bob, sellAmt, price, 0, 0);

        exchange.matchOrders(ctx.buyId, ctx.sellId, block.timestamp + 1);

        _assertDustInvariants(ctx, buyAmt, sellAmt, price);

        assertEq(_totalTokenA(ctx.treasury), ctx.totalABefore, "tokenA conservation violated");
        assertEq(
            tokenB.balanceOf(alice) + tokenB.balanceOf(bob),
            ctx.totalBBefore,
            "tokenB conservation violated"
        );
        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds leftover tokenA");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds leftover tokenB");
    }

    /// @notice Verifies dust and maker payouts fall back to WETH for an ETH-rejecting maker while
    /// preserving native ETH refunds for EOAs.
    function test_dust_wethRefund_fallbackForEthRejectingMaker() public {
        RejectETHReceiver rejecter = new RejectETHReceiver();

        // 1. ETH-rejecting buyer funded with WETH: buy = 10 vs sell = 10 at 3 * RAY -> 1 wei WETH
        vm.deal(address(rejecter), 10);
        vm.prank(address(rejecter));
        weth.deposit{ value: 10 }();
        rejecter.approveToken(address(weth), address(exchange));
        uint256 buyId =
            rejecter.createOrder(exchange, address(weth), address(tokenB), 10, 3 * RAY, true);
        vm.prank(bob);
        uint256 sellId =
            exchange.createOrder(address(tokenB), address(weth), 10, 3 * RAY, 0, 0, 0, 0, false);

        uint256 bobEthBefore = bob.balance;
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertEq(tokenB.balanceOf(address(rejecter)), 3, "rejecter buys 3 tokenB");
        assertEq(bob.balance - bobEthBefore, 9, "seller still receives native ETH");
        assertEq(weth.balanceOf(address(rejecter)), 1, "buy dust refunded as WETH");
        assertEq(address(rejecter).balance, 0, "rejecter holds no ETH");
        assertFalse(exchange.getOrder(buyId).active, "buy closed after dust refund");
        assertEq(exchange.getOrder(buyId).remainingIn, 0, "buy remainingIn cleared");
        assertEq(weth.balanceOf(address(exchange)), 0, "exchange holds 0 WETH");
        assertEq(address(exchange).balance, 0, "exchange holds 0 ETH");
        vm.prank(bob);
        exchange.cancelOrder(sellId);
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds 0 tokenB");

        // 2. EOA buyer still receives native ETH dust refund
        vm.prank(alice);
        weth.deposit{ value: 10 }();
        uint256 aliceWethBefore = weth.balanceOf(alice);
        uint256 aliceEthBefore = alice.balance;
        bobEthBefore = bob.balance;
        vm.prank(alice);
        uint256 aliceBuy =
            exchange.createOrder(address(weth), address(tokenB), 10, 3 * RAY, 0, 0, 0, 0, true);
        vm.prank(bob);
        uint256 bobSell =
            exchange.createOrder(address(tokenB), address(weth), 10, 3 * RAY, 0, 0, 0, 0, false);

        exchange.matchOrders(aliceBuy, bobSell, block.timestamp + 1);

        assertEq(aliceWethBefore - weth.balanceOf(alice), 10, "alice spent 10 WETH");
        assertEq(alice.balance - aliceEthBefore, 1, "EOA dust refund paid in native ETH");
        assertEq(bob.balance - bobEthBefore, 9, "seller paid 9 native ETH");
        assertEq(weth.balanceOf(address(exchange)), 0, "exchange holds 0 WETH");
        assertEq(address(exchange).balance, 0, "exchange holds 0 ETH");
        vm.prank(bob);
        exchange.cancelOrder(bobSell);
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds 0 tokenB");

        // 3. An ordinary WETH payout to an ETH-rejecting buyer falls back to WETH.
        tokenA.mint(address(rejecter), 10);
        rejecter.approveToken(address(tokenA), address(exchange));
        uint256 rejecterBuy =
            rejecter.createOrder(exchange, address(tokenA), address(weth), 10, RAY, true);
        vm.prank(alice);
        weth.deposit{ value: 10 }();
        vm.prank(alice);
        uint256 aliceSellWeth =
            exchange.createOrder(address(weth), address(tokenA), 10, RAY, 0, 0, 0, 0, false);

        uint256 rejecterWethBefore = weth.balanceOf(address(rejecter));
        exchange.matchOrders(rejecterBuy, aliceSellWeth, block.timestamp + 1);

        assertFalse(exchange.getOrder(rejecterBuy).active, "rejecter buy order should be filled");
        assertFalse(exchange.getOrder(aliceSellWeth).active, "Alice's sell order should be filled");
        assertEq(weth.balanceOf(address(rejecter)) - rejecterWethBefore, 10);
        assertEq(address(rejecter).balance, 0, "rejecter holds no ETH");
    }

    /// @notice Does not prematurely refund a buy remainder that can still fill at a cheaper ask
    /// (both against sell's price < buy.price and down toward 0), in matchOrders and matchOrdersBatch.
    function test_dust_mixedPrice_buyRemainderMatchable() public {
        // Case A (sequential): buy = 6 @ 4*RAY vs sell1 = 1 @ 2*RAY (s.price = 3*RAY, notional = 3)
        // leaves 3 wei buy remainder, which is < 4 but >= 2*RAY (minSettlement), so it fills sell2.
        uint256 aliceABefore = tokenA.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobBBefore = tokenB.balanceOf(bob);

        uint256 buyId = _createBuyOrder(alice, 6, 4 * RAY, 0, 0);
        uint256 sellId1 = _createSellOrder(bob, 1, 2 * RAY, 0, 0);
        uint256 sellId2 = _createSellOrder(bob, 1, 2 * RAY, 0, 0);

        exchange.matchOrders(buyId, sellId1, block.timestamp + 1);

        assertTrue(exchange.getOrder(buyId).active, "buy 3 wei remains matchable");
        assertEq(exchange.getOrder(buyId).remainingIn, 3, "buy remainingIn is 3");
        assertFalse(exchange.getOrder(sellId1).active, "sell1 filled");
        assertEq(tokenA.balanceOf(address(exchange)), 3, "3 tokenA remains in escrow");

        exchange.matchOrders(buyId, sellId2, block.timestamp + 1);

        assertFalse(exchange.getOrder(buyId).active, "buy closed after 2nd match");
        assertFalse(exchange.getOrder(sellId2).active, "sell2 filled");
        assertEq(aliceABefore - tokenA.balanceOf(alice), 6, "alice spent all 6 tokenA");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 6, "bob received all 6 tokenA");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 2, "alice received 2 tokenB");
        assertEq(bobBBefore - tokenB.balanceOf(bob), 2, "bob spent 2 tokenB");
        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds 0 tokenA");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds 0 tokenB");

        // Case B (cheaper ask down to midpoint 1.5*RAY, batch): buy = 11 @ 3*RAY vs
        // [sell1 = 3 @ 3*RAY, sell2 = 1 @ 1 wei] -> 2 wei remainder fills sell2 at 1.5*RAY.
        aliceABefore = tokenA.balanceOf(alice);
        aliceBBefore = tokenB.balanceOf(alice);

        uint256 batchBuy = _createBuyOrder(alice, 11, 3 * RAY, 0, 0);
        uint256[] memory sellIds = new uint256[](2);
        sellIds[0] = _createSellOrder(bob, 3, 3 * RAY, 0, 0);
        sellIds[1] = _createSellOrder(bob, 1, 1, 0, 0);

        exchange.matchOrdersBatch(batchBuy, sellIds, block.timestamp + 1);

        assertFalse(exchange.getOrder(batchBuy).active, "batchBuy filled all 11");
        assertFalse(exchange.getOrder(sellIds[0]).active, "sell1 filled in batch");
        assertFalse(exchange.getOrder(sellIds[1]).active, "sell2 filled in batch");
        assertEq(aliceABefore - tokenA.balanceOf(alice), 11, "alice spent 11 in batch");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 4, "alice received 4 in batch");
        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds 0 tokenA");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds 0 tokenB");
    }

    /// @notice Does not classify a sell remainder < RAY/price as dust because higher future bids
    /// can lift settlementPrice >= RAY and fill it cleanly (sequential and batch).
    function test_dust_mixedPrice_sellRemainderMatchable() public {
        // 1. matchOrdersBatch: sell = 5 @ RAY/2 against [buy1 = 2 @ RAY/2, buy2 = 2 @ 2*RAY]
        uint256 aliceABefore = tokenA.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobBBefore = tokenB.balanceOf(bob);

        uint256 sellId = _createSellOrder(bob, 5, RAY / 2, 0, 0);
        uint256[] memory buyIds = new uint256[](2);
        buyIds[0] = _createBuyOrder(alice, 2, RAY / 2, 0, 0);
        buyIds[1] = _createBuyOrder(alice, 2, 2 * RAY, 0, 0);

        exchange.matchOrdersBatch(sellId, buyIds, block.timestamp + 1);

        assertFalse(exchange.getOrder(sellId).active, "sell must close after both matches");
        assertFalse(exchange.getOrder(buyIds[0]).active, "buy 1 must be filled");
        assertFalse(exchange.getOrder(buyIds[1]).active, "buy 2 must be filled");
        assertEq(tokenB.balanceOf(alice) - aliceBBefore, 5, "alice receives all 5 tokenB");
        assertEq(bobBBefore - tokenB.balanceOf(bob), 5, "bob spends all 5 tokenB");
        assertEq(aliceABefore - tokenA.balanceOf(alice), 4, "alice spends 4 tokenA (2 + 2)");
        assertEq(tokenA.balanceOf(bob) - bobABefore, 4, "bob receives 4 tokenA");
        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds 0 tokenA");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds 0 tokenB");

        // 2. Sequential matchOrders keeps 1 wei sell remainder active after first match at RAY/2
        uint256 sellSeq = _createSellOrder(bob, 5, RAY / 2, 0, 0);
        uint256 buySeq1 = _createBuyOrder(alice, 2, RAY / 2, 0, 0);
        uint256 buySeq2 = _createBuyOrder(alice, 2, 2 * RAY, 0, 0);

        exchange.matchOrders(buySeq1, sellSeq, block.timestamp + 1);

        assertFalse(exchange.getOrder(buySeq1).active, "buySeq1 filled");
        assertTrue(exchange.getOrder(sellSeq).active, "sellSeq 1 wei remains matchable");
        assertEq(exchange.getOrder(sellSeq).remainingIn, 1, "sellSeq remainingIn is 1");
        assertEq(tokenB.balanceOf(address(exchange)), 1, "1 tokenB remains in escrow");

        exchange.matchOrders(buySeq2, sellSeq, block.timestamp + 1);

        assertFalse(exchange.getOrder(sellSeq).active, "sellSeq closed after 2nd match");
        assertFalse(exchange.getOrder(buySeq2).active, "buySeq2 filled");
        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds 0 tokenA");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds 0 tokenB");
    }

    /// @notice Verifies curve-aware dust classification for dynamic slopes, expiries, and bounds.
    function test_dust_priceCurve_respectsFutureBounds() public {
        // 1. Descending buy (slope < 0 with expiry) starts at 4*RAY, reaches 2*RAY -> no dust
        uint256 expiry = block.timestamp + 2;
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 buyDownExp = _createBuyOrder(alice, 9, 4 * RAY, -int256(RAY), expiry);
        uint256 sellFlat = _createSellOrder(bob, 2, 4 * RAY, 0, 0);
        exchange.matchOrders(buyDownExp, sellFlat, block.timestamp + 1);
        assertTrue(exchange.getOrder(buyDownExp).active, "descending buy stays open for expiry");
        assertEq(exchange.getOrder(buyDownExp).remainingIn, 1, "1 wei stays escrowed");

        vm.warp(expiry);
        uint256 sellAtMin = _createSellOrder(bob, 1, 1, 0, 0);
        exchange.matchOrders(buyDownExp, sellAtMin, block.timestamp + 1);
        assertFalse(exchange.getOrder(buyDownExp).active, "descending buy fills 1 wei at expiry");

        // 2. Descending buy floored above 2*RAY (minPrice = 4*RAY, expiry = 0) auto-refunds 1 wei
        vm.prank(alice);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 buyFloored = exchange.createOrder(
            address(tokenA), address(tokenB), 9, 4 * RAY, -int256(RAY / 1000), 4 * RAY, 0, 0, true
        );
        uint256 sellFloored = _createSellOrder(bob, 10, 4 * RAY, 0, 0);
        exchange.matchOrders(buyFloored, sellFloored, block.timestamp + 1);
        assertFalse(exchange.getOrder(buyFloored).active, "floored buy refunds 1 wei dust");
        assertEq(exchange.getOrder(buyFloored).remainingIn, 0, "floored buy remainingIn is 0");
        vm.prank(bob);
        exchange.cancelOrder(sellFloored);

        // 3. Descending buy unbounded (slope < 0, expiry == 0, minPrice == 0) stays open
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 buyUnbounded = _createBuyOrder(alice, 9, 4 * RAY, -int256(RAY), 0);
        uint256 sellUnbounded = _createSellOrder(bob, 10, 4 * RAY, 0, 0);
        exchange.matchOrders(buyUnbounded, sellUnbounded, block.timestamp + 1);
        assertTrue(exchange.getOrder(buyUnbounded).active, "unbounded descending buy stays open");
        assertEq(exchange.getOrder(buyUnbounded).remainingIn, 1, "1 wei remains matchable");
        vm.prank(alice);
        exchange.cancelOrder(buyUnbounded);
        vm.prank(bob);
        exchange.cancelOrder(sellUnbounded);

        // 4. Ascending buy (slope > 0, startPrice = 4*RAY) has minBuyPrice = 4*RAY -> refunds 1 wei
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 buyUp = _createBuyOrder(alice, 9, 4 * RAY, int256(RAY), 0);
        uint256 sellUp = _createSellOrder(bob, 10, 4 * RAY, 0, 0);
        exchange.matchOrders(buyUp, sellUp, block.timestamp + 1);
        assertFalse(exchange.getOrder(buyUp).active, "ascending buy refunds 1 wei dust");
        assertEq(exchange.getOrder(buyUp).remainingIn, 0, "ascending buy remainingIn is 0");
        vm.prank(bob);
        exchange.cancelOrder(sellUp);

        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds 0 tokenA");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds 0 tokenB");
    }

    /// @notice Verifies backed-WETH dust refunds reserve gas and fall back cleanly to ERC-20 WETH
    /// when the buyer rejects/griefs native ETH via an infinite loop, in both matchOrders and
    /// matchOrdersBatch.
    function test_dust_wethRefund_gasGriefingRecipient_fallbackSucceeds() public {
        GasGriefingETHReceiver griefer = new GasGriefingETHReceiver();
        vm.deal(address(griefer), 20);
        vm.prank(address(griefer));
        weth.deposit{ value: 20 }();
        griefer.approveToken(address(weth), address(exchange));

        // 1. matchOrders: 10 WETH vs 10 tokenB at 3 * RAY -> 1 wei dust falls back to WETH
        uint256 buyId =
            griefer.createOrder(exchange, address(weth), address(tokenB), 10, 3 * RAY, true);
        vm.prank(bob);
        uint256 sellId =
            exchange.createOrder(address(tokenB), address(weth), 10, 3 * RAY, 0, 0, 0, 0, false);

        uint256 bobEthBefore = bob.balance;
        exchange.matchOrders(buyId, sellId, block.timestamp + 1);

        assertEq(tokenB.balanceOf(address(griefer)), 3, "griefer receives 3 tokenB");
        assertEq(bob.balance - bobEthBefore, 9, "seller receives 9 native ETH");
        assertEq(weth.balanceOf(address(griefer)), 11, "1 wei dust fell back to WETH (10 + 1)");
        assertEq(address(griefer).balance, 0, "griefer holds 0 ETH");
        assertFalse(exchange.getOrder(buyId).active, "buy closed cleanly");
        assertEq(exchange.getOrder(buyId).remainingIn, 0, "buy remainingIn cleared");
        assertEq(weth.balanceOf(address(exchange)), 0, "exchange holds 0 WETH");
        assertEq(address(exchange).balance, 0, "exchange holds 0 ETH");
        vm.prank(bob);
        exchange.cancelOrder(sellId);
        assertEq(tokenB.balanceOf(address(exchange)), 0);

        // 2. matchOrdersBatch: primary 10 WETH vs [2, 10, 10] -> mid-batch WETH dust fallback
        uint256 batchBuyId =
            griefer.createOrder(exchange, address(weth), address(tokenB), 10, 3 * RAY, true);
        uint256[] memory sellIds = new uint256[](3);
        vm.startPrank(bob);
        sellIds[0] =
            exchange.createOrder(address(tokenB), address(weth), 2, 3 * RAY, 0, 0, 0, 0, false);
        sellIds[1] =
            exchange.createOrder(address(tokenB), address(weth), 10, 3 * RAY, 0, 0, 0, 0, false);
        sellIds[2] =
            exchange.createOrder(address(tokenB), address(weth), 10, 3 * RAY, 0, 0, 0, 0, false);
        vm.stopPrank();

        bobEthBefore = bob.balance;
        exchange.matchOrdersBatch(batchBuyId, sellIds, block.timestamp + 1);

        assertEq(tokenB.balanceOf(address(griefer)), 6, "griefer bought 3 more tokenB in batch");
        assertEq(bob.balance - bobEthBefore, 9, "seller received 9 ETH across batch");
        assertEq(weth.balanceOf(address(griefer)), 2, "1 wei dust fell back to WETH (1 + 1)");
        assertEq(address(griefer).balance, 0, "griefer holds 0 ETH");
        assertFalse(exchange.getOrder(batchBuyId).active, "batchBuy closed cleanly");
        assertEq(exchange.getOrder(batchBuyId).remainingIn, 0, "batchBuy remainingIn cleared");
        assertTrue(exchange.getOrder(sellIds[2]).active, "sellIds[2] untouched after clean break");
        assertEq(weth.balanceOf(address(exchange)), 0, "exchange holds 0 WETH");
        assertEq(address(exchange).balance, 0, "exchange holds 0 ETH");

        vm.prank(bob);
        exchange.cancelOrder(sellIds[1]);
        vm.prank(bob);
        exchange.cancelOrder(sellIds[2]);
        assertEq(tokenB.balanceOf(address(exchange)), 0);

        // 3. Return-data bomb recipient (reverts with 32 KB inside 10_000 gas) falls back cleanly
        ReturnDataBombETHReceiver bomb = new ReturnDataBombETHReceiver();
        vm.deal(address(bomb), 10);
        vm.prank(address(bomb));
        weth.deposit{ value: 10 }();
        bomb.approveToken(address(weth), address(exchange));
        uint256 bombBuyId =
            bomb.createOrder(exchange, address(weth), address(tokenB), 10, 3 * RAY, true);
        vm.prank(bob);
        uint256 bobSellBomb =
            exchange.createOrder(address(tokenB), address(weth), 10, 3 * RAY, 0, 0, 0, 0, false);

        bobEthBefore = bob.balance;
        exchange.matchOrders(bombBuyId, bobSellBomb, block.timestamp + 1);

        assertEq(tokenB.balanceOf(address(bomb)), 3, "bomb buys 3 tokenB");
        assertEq(bob.balance - bobEthBefore, 9, "seller receives 9 native ETH");
        assertEq(weth.balanceOf(address(bomb)), 1, "1 wei dust fell back to WETH");
        assertFalse(exchange.getOrder(bombBuyId).active, "bomb buy closed cleanly");
        assertEq(exchange.getOrder(bombBuyId).remainingIn, 0, "bomb remainingIn cleared");
        assertEq(weth.balanceOf(address(exchange)), 0);
        assertEq(address(exchange).balance, 0);

        vm.prank(bob);
        exchange.cancelOrder(bobSellBomb);
        assertEq(tokenB.balanceOf(address(exchange)), 0);
    }

    function _assertRayDiv3TwoStage(uint256 followUpSellQty, bool useBatch) internal {
        uint256 price = RAY / 3;
        uint256 aliceABefore = tokenA.balanceOf(alice);
        uint256 bobABefore = tokenA.balanceOf(bob);
        uint256 aliceBBefore = tokenB.balanceOf(alice);
        uint256 bobBBefore = tokenB.balanceOf(bob);

        uint256 buyId = _createBuyOrder(alice, 3, price, 0, 0);
        uint256 sellId1 = _createSellOrder(bob, 4, price, 0, 0);
        uint256 sellId2 = _createSellOrder(bob, followUpSellQty, price, 0, 0);

        if (useBatch) {
            uint256[] memory sellIds = new uint256[](2);
            sellIds[0] = sellId1;
            sellIds[1] = sellId2;
            vm.expectRevert(ZeroAmount.selector);
            exchange.matchOrdersBatch(buyId, sellIds, block.timestamp + 1);

            assertEq(tokenA.balanceOf(alice), aliceABefore - 3);
            assertEq(tokenA.balanceOf(bob), bobABefore);
            assertEq(tokenB.balanceOf(alice), aliceBBefore);
            assertEq(tokenB.balanceOf(bob), bobBBefore - 4 - followUpSellQty);

            vm.prank(alice);
            exchange.cancelOrder(buyId);
            vm.prank(bob);
            exchange.cancelOrder(sellId1);
            vm.prank(bob);
            exchange.cancelOrder(sellId2);
        } else {
            exchange.matchOrders(buyId, sellId1, block.timestamp + 1);
            assertTrue(exchange.getOrder(buyId).active, "1 wei buy remainder must stay open");
            assertEq(exchange.getOrder(buyId).remainingIn, 1, "buy remainingIn must be 1");
            assertFalse(exchange.getOrder(sellId1).active, "sell1 must fill completely");

            vm.expectRevert(ZeroAmount.selector);
            exchange.matchOrders(buyId, sellId2, block.timestamp + 1);

            assertEq(tokenA.balanceOf(alice), aliceABefore - 3);
            assertEq(tokenA.balanceOf(bob) - bobABefore, 2, "bob received 2 wei for sell1");
            assertEq(tokenB.balanceOf(alice) - aliceBBefore, 4, "alice received 4 units");
            assertEq(bobBBefore - tokenB.balanceOf(bob), 4 + followUpSellQty);

            vm.prank(alice);
            exchange.cancelOrder(buyId);
            vm.prank(bob);
            exchange.cancelOrder(sellId2);
        }

        assertEq(tokenA.balanceOf(address(exchange)), 0, "exchange holds 0 tokenA");
        assertEq(tokenB.balanceOf(address(exchange)), 0, "exchange holds 0 tokenB");
    }

    /// @notice Two-stage fill at flat RAY / 3: buy 3 wei vs sell 4 units leaves 1 wei buy
    /// remainder whose sub-unit follow-up (1..3 units) reverts ZeroAmount() without
    /// exceeding the buyer's limit price, and cancels cleanly across matchOrders and
    /// matchOrdersBatch.
    function test_dust_rayDiv3_twoStageRemainder_revertsZeroAmountAndCancelsCleanly() public {
        for (uint256 followUp = 1; followUp <= 3; followUp++) {
            _assertRayDiv3TwoStage(followUp, false);
            _assertRayDiv3TwoStage(followUp, true);
        }
    }
}
