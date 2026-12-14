// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TidewellLaunchHook} from "../src/launchpad/TidewellLaunchHook.sol";
import {TidewellHookTestLaunch} from "../src/launchpad/TidewellHookTestLaunch.sol";

/// @notice Deploys the Tidewell launch hook and one live test pool for Uniswap's hook review.
///  1. TidewellHookTestLaunch: the one-time test launcher (fees from the test pool go to the Team Safe).
///  2. TidewellLaunchHook at a CREATE2 address whose last bits carry exactly its hook permissions. Owner is the 48-hour
///     timelock straight away (it can only allow or remove launch contracts); the test launcher is allowed from the start.
///  3. The test launch: a new 1,000,000,000 token, an ETH pool with the hook, all tokens as locked liquidity.
/// Writes the addresses to deployments/mainnet-launch-hook.json.
///
///     forge script script/DeployLaunchHook.s.sol --rpc-url <rpc> --broadcast
contract DeployLaunchHook is Script {
    using PoolIdLibrary for PoolKey;

    address constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant TEAM_SAFE = 0x4Ba5CB57AE4881F8A5341543b85f298C7693dA4A;
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    /// Start price of the test pool: tick 200,200 is about 490 million tokens per ETH, so the whole supply is worth
    /// about 2 ETH at the start. Only for the test pool.
    int24 constant START_TICK = 200_200;

    uint160 constant FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    function run() external returns (TidewellLaunchHook hook, TidewellHookTestLaunch testLaunch) {
        string memory saved = vm.readFile(vm.envOr("MAINNET_JSON", string("../deployments/mainnet.json")));
        address timelock = vm.parseJsonAddress(saved, ".timelock");
        require(block.chainid == 4663, "not Robinhood Chain mainnet");
        require(timelock.code.length > 0, "timelock missing");
        require(POOL_MANAGER.code.length > 0 && CREATE2_DEPLOYER.code.length > 0, "PoolManager or CREATE2 deployer missing");
        require(TEAM_SAFE.code.length > 0, "Team Safe missing");

        vm.startBroadcast();
        testLaunch = new TidewellHookTestLaunch(IPoolManager(POOL_MANAGER), TEAM_SAFE);
        vm.stopBroadcast();

        address[] memory launchers = new address[](1);
        launchers[0] = address(testLaunch);
        bytes memory args = abi.encode(IPoolManager(POOL_MANAGER), timelock, launchers);
        bytes32 salt = _mine(keccak256(abi.encodePacked(type(TidewellLaunchHook).creationCode, args)));

        vm.startBroadcast();
        hook = new TidewellLaunchHook{salt: salt}(IPoolManager(POOL_MANAGER), timelock, launchers);
        require(uint160(address(hook)) & Hooks.ALL_HOOK_MASK == FLAGS, "hook address has the wrong permission bits");
        testLaunch.launch(hook, START_TICK);
        vm.stopBroadcast();

        PoolKey memory key = testLaunch.key();
        console.log("TidewellLaunchHook", address(hook));
        console.log("TidewellHookTestLaunch", address(testLaunch));
        console.log("Test token", address(testLaunch.token()));

        string memory k = "launchHook";
        vm.serializeUint(k, "fromBlock", block.number);
        vm.serializeAddress(k, "launchHook", address(hook));
        vm.serializeBytes32(k, "salt", salt);
        vm.serializeAddress(k, "testLaunch", address(testLaunch));
        vm.serializeAddress(k, "testToken", address(testLaunch.token()));
        string memory json = vm.serializeBytes32(k, "testPoolId", PoolId.unwrap(key.toId()));
        vm.writeJson(json, vm.envOr("LAUNCH_HOOK_OUT", string("../deployments/mainnet-launch-hook.json")));
    }

    /// Find a salt whose CREATE2 address has exactly the hook's permission bits in its last 14 bits.
    function _mine(bytes32 initCodeHash) internal pure returns (bytes32) {
        for (uint256 i; i < 2_000_000; ++i) {
            bytes32 salt = bytes32(i);
            address a = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), CREATE2_DEPLOYER, salt, initCodeHash))))
            );
            if (uint160(a) & Hooks.ALL_HOOK_MASK == FLAGS) return salt;
        }
        revert("no salt found");
    }
}
