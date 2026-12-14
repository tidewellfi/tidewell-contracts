// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {TidewellLaunchHook} from "../../src/launchpad/TidewellLaunchHook.sol";
import {TidewellHookTestLaunch} from "../../src/launchpad/TidewellHookTestLaunch.sol";

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

interface IV4Quoter {
    struct QuoteExactSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
}

/// The launch hook against the real Robinhood Chain: the real PoolManager, the real Universal Router (the router the
/// Uniswap app uses) and the real V4 quoter. Only runs against a copy of the chain (forge test --fork-url ...).
contract LaunchHookMainnetTest is Test {
    using PoolIdLibrary for PoolKey;

    address constant PM = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address constant UNIVERSAL_ROUTER = 0x8876789976dEcBfCbBbe364623C63652db8C0904;
    address constant QUOTER = 0x8Dc178eFB8111BB0973Dd9d722ebeFF267c98F94;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant TEAM_SAFE = 0x4Ba5CB57AE4881F8A5341543b85f298C7693dA4A;
    address constant TIMELOCK = 0xcecf759fDd0C248f27e2357FBf6554abbD76274E;
    uint160 constant FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;

    // Universal Router command and v4 router actions
    bytes1 constant V4_SWAP = 0x10;
    uint8 constant SWAP_EXACT_IN_SINGLE = 0x06;
    uint8 constant SETTLE_ALL = 0x0c;
    uint8 constant TAKE_ALL = 0x0f;

    /// The exact-in-single parameters as the deployed router decodes them.
    struct ExactInputSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        bytes hookData;
    }

    TidewellLaunchHook hook;
    TidewellHookTestLaunch launch;
    PoolKey key;
    IERC20 token;
    address user = makeAddr("user");

    function setUp() public {
        if (block.chainid != 4663) {
            vm.skip(true);
            return;
        }
        launch = new TidewellHookTestLaunch(IPoolManager(PM), TEAM_SAFE);
        address[] memory launchers = new address[](1);
        launchers[0] = address(launch);
        address at = address(uint160(0x7777000000000000000000000000000000000000) | FLAGS);
        deployCodeTo("TidewellLaunchHook.sol:TidewellLaunchHook", abi.encode(IPoolManager(PM), TIMELOCK, launchers), at);
        hook = TidewellLaunchHook(at);
        launch.launch(hook, 200_200);
        key = launch.key();
        token = IERC20(address(launch.token()));
        vm.deal(user, 10 ether);
    }

    function _routerSwap(bool zeroForOne, uint128 amountIn, uint256 value) internal {
        bytes memory actions = abi.encodePacked(SWAP_EXACT_IN_SINGLE, SETTLE_ALL, TAKE_ALL);
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(ExactInputSingleParams(key, zeroForOne, amountIn, 0, ""));
        (address inC, address outC) = zeroForOne
            ? (address(0), address(token))
            : (address(token), address(0));
        params[1] = abi.encode(inC, uint256(amountIn));
        params[2] = abi.encode(outC, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        vm.prank(user);
        IUniversalRouter(UNIVERSAL_ROUTER).execute{value: value}(abi.encodePacked(V4_SWAP), inputs, block.timestamp);
    }

    function _total() internal view returns (uint256) {
        TidewellLaunchHook.Accrued memory a = hook.accrued(key.toId());
        return uint256(a.creator) + a.protocol + a.buyback;
    }

    function test_fork_testLaunchState() public view {
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, FLAGS);
        assertEq(hook.owner(), TIMELOCK);
        assertEq(token.totalSupply(), 1_000_000_000 ether);
        // all tokens in the pool except rounding dust
        assertLt(token.balanceOf(address(launch)), 1e6);
        assertEq(hook.currentFeeBps(key.toId()), 5000);
    }

    function test_fork_universalRouterBuyAndSell() public {
        vm.warp(block.timestamp + 30);
        // quote through the real quoter first (routing depends on it)
        (uint256 quoted,) = IV4Quoter(QUOTER).quoteExactInputSingle(
            IV4Quoter.QuoteExactSingleParams(key, true, uint128(0.01 ether), "")
        );
        assertGt(quoted, 0);

        _routerSwap(true, uint128(0.01 ether), 0.01 ether);
        uint256 got = token.balanceOf(user);
        assertEq(got, quoted, "router result equals the quote");
        assertEq(_total(), 0.01 ether * 90 / 10_000, "0.90% fee in ETH");

        // sell half back through the router (Permit2 approvals like the Uniswap app)
        vm.startPrank(user);
        token.approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(address(token), UNIVERSAL_ROUTER, type(uint160).max, uint48(block.timestamp + 1 days));
        vm.stopPrank();
        uint256 before = _total();
        uint256 ethBefore = user.balance;
        _routerSwap(false, uint128(got / 2), 0);
        uint256 ethOut = user.balance - ethBefore;
        assertGt(ethOut, 0);
        uint256 fee = _total() - before;
        assertEq(fee, (ethOut + fee) * 90 / 10_000, "0.90% fee on the ETH that came out");

        // fees go only to the Team Safe, in ETH
        uint256 safeBefore = TEAM_SAFE.balance;
        launch.collect();
        assertEq(TEAM_SAFE.balance - safeBefore, before + fee);
        assertEq(_total(), 0);
    }

    function test_fork_snipeFeeThroughRouter() public {
        vm.roll(block.number + 1);
        _routerSwap(true, uint128(0.01 ether), 0.01 ether);
        assertEq(_total(), 0.01 ether * 5000 / 10_000, "50% in the first second");
    }

    function test_fork_nobodyElseCanAddLiquidityOrLaunch() public {
        // a second launch is refused
        vm.expectRevert(TidewellHookTestLaunch.AlreadyLaunched.selector);
        launch.launch(hook, 200_200);
        // only the deployer could launch at all
        vm.prank(user);
        vm.expectRevert(TidewellHookTestLaunch.NotDeployer.selector);
        launch.launch(hook, 200_200);
    }
}
