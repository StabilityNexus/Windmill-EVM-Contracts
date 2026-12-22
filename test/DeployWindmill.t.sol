// SPDX-License-Identifier: MIT
pragma solidity ^0.8.23;

import { Test } from "forge-std/Test.sol";
import { DeployWindmill } from "../script/DeployWindmill.s.sol";
import { WindmillExchange } from "../src/core/WindmillExchange.sol";

contract DummyWeth { }

contract DeployWindmillTest is Test {
    uint256 private constant MAINNET_CHAIN_ID = 1;
    uint256 private constant SEPOLIA_CHAIN_ID = 11155111;
    uint256 private constant TEST_DEPLOYER_KEY = 1;
    address private constant MAINNET_WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    DeployWindmill private deployScript;
    DummyWeth private dummyWeth;

    function setUp() public {
        deployScript = new DeployWindmill();
        dummyWeth = new DummyWeth();
    }

    function test_resolveWethAddress_revertsWhenMissingOnAllNonMainnetNetworks() public {
        uint256[7] memory nonMainnetChains =
            [uint256(61), 137, 56, 8453, 43114, SEPOLIA_CHAIN_ID, 63];

        for (uint256 i = 0; i < nonMainnetChains.length; i++) {
            vm.chainId(nonMainnetChains[i]);
            vm.expectRevert(
                abi.encodeWithSelector(
                    DeployWindmill.MissingWethAddress.selector, nonMainnetChains[i]
                )
            );
            deployScript.resolveWethAddress("");
        }
    }

    function test_resolveWethAddress_revertsOnZeroAddress() public {
        vm.chainId(SEPOLIA_CHAIN_ID);

        vm.expectRevert(DeployWindmill.ZeroWethAddress.selector);
        deployScript.resolveWethAddress(vm.toString(address(0)));
    }

    function test_resolveWethAddress_revertsWhenAddressHasNoCode() public {
        vm.chainId(SEPOLIA_CHAIN_ID);
        address eoa = makeAddr("eoa");

        vm.expectRevert(abi.encodeWithSelector(DeployWindmill.WethAddressNotContract.selector, eoa));
        deployScript.resolveWethAddress(vm.toString(eoa));
    }

    function test_resolveWethAddress_revertsOnMainnetWhenDefaultHasNoCode() public {
        vm.chainId(MAINNET_CHAIN_ID);

        vm.expectRevert(
            abi.encodeWithSelector(DeployWindmill.WethAddressNotContract.selector, MAINNET_WETH)
        );
        deployScript.resolveWethAddress("");
    }

    function test_resolveWethAddress_usesDefaultOnMainnetWhenDeployed() public {
        vm.chainId(MAINNET_CHAIN_ID);
        vm.etch(MAINNET_WETH, hex"00");

        assertEq(deployScript.resolveWethAddress(""), MAINNET_WETH);
    }

    function test_resolveWethAddress_acceptsConfiguredContractOnNonMainnet() public {
        vm.chainId(SEPOLIA_CHAIN_ID);

        assertEq(
            deployScript.resolveWethAddress(vm.toString(address(dummyWeth))), address(dummyWeth)
        );
    }

    function test_resolveWethAddress_allowsExplicitOverrideOnMainnet() public {
        vm.chainId(MAINNET_CHAIN_ID);

        assertEq(
            deployScript.resolveWethAddress(vm.toString(address(dummyWeth))), address(dummyWeth)
        );
    }

    function test_deploy_deploysExchangeOnNonMainnetWithConfiguredWeth() public {
        vm.chainId(SEPOLIA_CHAIN_ID);

        WindmillExchange deployed =
            deployScript.deploy(TEST_DEPLOYER_KEY, vm.toString(address(dummyWeth)));
        assertEq(deployed.WETH(), address(dummyWeth));
    }

    function test_deploy_revertsOnNonMainnetWhenWethMissing() public {
        vm.chainId(SEPOLIA_CHAIN_ID);

        vm.expectRevert(
            abi.encodeWithSelector(DeployWindmill.MissingWethAddress.selector, SEPOLIA_CHAIN_ID)
        );
        deployScript.deploy(TEST_DEPLOYER_KEY, "");
    }
}
