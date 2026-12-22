// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { Script, console } from "forge-std/Script.sol";
import { WindmillExchange } from "../src/core/WindmillExchange.sol";

/// @title DeployWindmill
/// @notice Deploys `WindmillExchange` with a chain-validated WETH contract address.
contract DeployWindmill is Script {
    uint256 private constant ETHEREUM_MAINNET_CHAIN_ID = 1;
    address private constant ETHEREUM_MAINNET_WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    error MissingWethAddress(uint256 chainId);
    error ZeroWethAddress();
    error WethAddressNotContract(address wethAddress);

    /// @notice Resolves and validates the WETH contract address for the active chain.
    /// @dev Only Ethereum mainnet (`block.chainid == 1`) falls back to the canonical mainnet WETH
    ///      address when `rawWethAddress` is empty. Every other chain requires a configured address
    ///      pointing to a deployed contract.
    /// @param rawWethAddress Raw `WETH_ADDRESS` value read from the environment (empty if unset).
    /// @return wethAddress Validated WETH contract address for the active chain.
    function resolveWethAddress(string memory rawWethAddress)
        public
        view
        returns (address wethAddress)
    {
        if (bytes(rawWethAddress).length == 0) {
            if (block.chainid != ETHEREUM_MAINNET_CHAIN_ID) {
                revert MissingWethAddress(block.chainid);
            }
            wethAddress = ETHEREUM_MAINNET_WETH;
        } else {
            wethAddress = vm.parseAddress(rawWethAddress);
        }

        if (wethAddress == address(0)) revert ZeroWethAddress();
        if (wethAddress.code.length == 0) revert WethAddressNotContract(wethAddress);
    }

    /// @notice Deploys `WindmillExchange` using the given private key and raw WETH address.
    /// @param deployerKey Private key used to broadcast the deployment transaction.
    /// @param rawWethAddress Raw `WETH_ADDRESS` value (empty to allow mainnet fallback only).
    /// @return exchange Newly deployed `WindmillExchange` instance.
    function deploy(uint256 deployerKey, string memory rawWethAddress)
        public
        returns (WindmillExchange exchange)
    {
        address wethAddress = resolveWethAddress(rawWethAddress);

        vm.startBroadcast(deployerKey);
        exchange = new WindmillExchange(wethAddress);
        vm.stopBroadcast();

        console.log("WindmillExchange deployed at:", address(exchange));
    }

    /// @notice Reads deployment configuration from environment variables and deploys `WindmillExchange`.
    /// @return exchange Newly deployed `WindmillExchange` instance.
    function run() external returns (WindmillExchange exchange) {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        string memory rawWethAddress = vm.envOr("WETH_ADDRESS", string(""));
        exchange = deploy(deployerKey, rawWethAddress);
    }
}
