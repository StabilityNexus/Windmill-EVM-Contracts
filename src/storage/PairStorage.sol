// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { pairKeyOf } from "../types/OrderTypes.sol";

abstract contract PairStorage {
    /// @dev Append-only: one slot per order ever created in the pair, never moved or reclaimed.
    mapping(bytes32 => uint256[]) private _pairOrders;
    /// @dev Slot + 1 of each open order; 0 once the order is cancelled or filled.
    mapping(bytes32 => mapping(uint256 => uint256)) private _pairIndex;

    function _addOrderToPair(address tokenA, address tokenB, uint256 orderId) internal {
        bytes32 key = pairKeyOf(tokenA, tokenB);
        require(_pairIndex[key][orderId] == 0, "PairStorage: duplicate order");

        _pairOrders[key].push(orderId);
        _pairIndex[key][orderId] = _pairOrders[key].length;
    }

    /// @dev Clears the index only. Moving another order into the freed slot would make paged readers
    ///      miss it. The trade-off is that `_pairOrders` grows with every order created.
    function _removeOrderFromPair(address tokenA, address tokenB, uint256 orderId) internal {
        bytes32 key = pairKeyOf(tokenA, tokenB);
        require(_pairIndex[key][orderId] != 0, "PairStorage: order not in pair");

        delete _pairIndex[key][orderId];
    }

    function _isOrderInPair(address tokenA, address tokenB, uint256 orderId)
        internal
        view
        returns (bool)
    {
        return _pairIndex[pairKeyOf(tokenA, tokenB)][orderId] != 0;
    }

    /// @dev Number of slots, including those of cancelled and filled orders. Not the open order count.
    function _getPairOrdersCount(address tokenA, address tokenB) internal view returns (uint256) {
        return _pairOrders[pairKeyOf(tokenA, tokenB)].length;
    }

    function _getPairOrderIdAt(address tokenA, address tokenB, uint256 index)
        internal
        view
        returns (uint256)
    {
        return _pairOrders[pairKeyOf(tokenA, tokenB)][index];
    }
}
