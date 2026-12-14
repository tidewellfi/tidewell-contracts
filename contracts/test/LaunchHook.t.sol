// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {CurrencySettler} from "@uniswap/v4-core/test/utils/CurrencySettler.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TidewellLaunchHook} from "../src/launchpad/TidewellLaunchHook.sol";
import {TidewellHookTestLaunch} from "../src/launchpad/TidewellHookTestLaunch.sol";

/// @dev Plays the launch contract in tests: registers and creates pools, adds and removes liquidity, makes the dev
/// buy, collects and redeems fees.
contract MockLauncher is IUnlockCallback {
    using CurrencySettler for Currency;

    IPoolManager public immutable manager;
    TidewellLaunchHook public hook;

    constructor(IPoolManager _manager) {
        manager = _manager;
    }

    receive() external payable {}

    function setHook(TidewellLaunchHook _hook) external {
        hook = _hook;
    }

    function register(PoolKey memory key, address lp, address collector, uint16 fee, uint16 proto, bool pairIs0)
        external
    {
        hook.registerPool(key, lp, collector, fee, proto, pairIs0);
    }

    function init(PoolKey memory key, uint160 sqrtPrice) external {
        manager.initialize(key, sqrtPrice);
    }

    function modify(PoolKey memory key, int24 lower, int24 upper, int256 liquidity) external {
        manager.unlock(abi.encode(uint8(0), abi.encode(key, lower, upper, liquidity)));
    }

    function swap(PoolKey memory key, bool zeroForOne, int256 amount) external returns (BalanceDelta) {
        return abi.decode(manager.unlock(abi.encode(uint8(1), abi.encode(key, zeroForOne, amount))), (BalanceDelta));
    }

    function collect(PoolKey memory key) external returns (uint256, uint256, uint256) {
        return hook.collect(key);
    }

    function redeem(Currency currency, uint256 amount, address to) external {
        manager.unlock(abi.encode(uint8(2), abi.encode(currency, amount, to)));
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        require(msg.sender == address(manager));
        (uint8 action, bytes memory data) = abi.decode(raw, (uint8, bytes));
        if (action == 0) {
            (PoolKey memory key, int24 lower, int24 upper, int256 liquidity) =
                abi.decode(data, (PoolKey, int24, int24, int256));
            (BalanceDelta d,) = manager.modifyLiquidity(key, ModifyLiquidityParams(lower, upper, liquidity, 0), "");
            _settle(key, d);
            return "";
        }
        if (action == 1) {
            (PoolKey memory key, bool zeroForOne, int256 amount) = abi.decode(data, (PoolKey, bool, int256));
            uint160 limit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
            BalanceDelta d = manager.swap(key, SwapParams(zeroForOne, amount, limit), "");
            _settle(key, d);
            return abi.encode(d);
        }
        (Currency c, uint256 amt, address to) = abi.decode(data, (Currency, uint256, address));
        manager.burn(address(this), c.toId(), amt);
        manager.take(c, to, amt);
        return "";
    }

    function _settle(PoolKey memory key, BalanceDelta d) internal {
        if (d.amount0() < 0) key.currency0.settle(manager, address(this), uint256(uint128(-d.amount0())), false);
        if (d.amount1() < 0) key.currency1.settle(manager, address(this), uint256(uint128(-d.amount1())), false);
        if (d.amount0() > 0) key.currency0.take(manager, address(this), uint256(uint128(d.amount0())), false);
        if (d.amount1() > 0) key.currency1.take(manager, address(this), uint256(uint128(d.amount1())), false);
    }
}

/// @dev An ERC-20 whose issuer can block addresses, like the stock tokens.
contract BlockingERC20 is MockERC20 {
    mapping(address => bool) public blocked;

    constructor() MockERC20("Stock", "STK", 18) {}

    function setBlocked(address a, bool b) external {
        blocked[a] = b;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        require(!blocked[msg.sender] && !blocked[to], "blocked");
        return super.transfer(to, amount);
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        require(!blocked[from] && !blocked[to], "blocked");
        return super.transferFrom(from, to, amount);
    }
}

contract LaunchHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;

    uint160 constant FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG
        | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
    int24 constant SPACING = 200;
    uint256 constant BPS = 10_000;

    TidewellLaunchHook hook;
    MockLauncher launcher;
    address owner = makeAddr("timelock");
    address alice = makeAddr("alice");

    MockERC20 pairToken; // stands in for USDG / TIDE / a stock token
    MockERC20 launchToken;

    function setUp() public {
        deployFreshManagerAndRouters();
        launcher = new MockLauncher(manager);
        address[] memory launchers = new address[](1);
        launchers[0] = address(launcher);
        address at = address(uint160(0x1000000000000000000000000000000000000000) | FLAGS);
        deployCodeTo("TidewellLaunchHook.sol:TidewellLaunchHook", abi.encode(manager, owner, launchers), at);
        hook = TidewellLaunchHook(at);
        launcher.setHook(hook);

        pairToken = new MockERC20("Pair", "PAIR", 18);
        launchToken = new MockERC20("Launch", "LNCH", 18);
        _fund(address(launcher));
        _fund(alice);
        vm.deal(address(launcher), 1_000_000 ether);
        vm.deal(alice, 1_000_000 ether);
    }

    // ------------------------------------------------------------------ helpers

    function _fund(address who) internal {
        pairToken.mint(who, 1e40);
        launchToken.mint(who, 1e40);
        vm.startPrank(who);
        pairToken.approve(address(swapRouter), type(uint256).max);
        launchToken.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    struct P {
        PoolKey key;
        bool pairIs0;
        Currency pair;
        Currency token;
    }

    /// Launch a pool: pair coin + launch token, all liquidity one-sided in the token, like the real launch.
    function _launch(Currency pair, Currency token, uint16 fee, uint16 proto) internal returns (P memory p) {
        p.pairIs0 = Currency.unwrap(pair) < Currency.unwrap(token);
        p.pair = pair;
        p.token = token;
        (Currency c0, Currency c1) = p.pairIs0 ? (pair, token) : (token, pair);
        p.key = PoolKey(c0, c1, 0, SPACING, IHooks(address(hook)));
        launcher.register(p.key, address(launcher), address(launcher), fee, proto, p.pairIs0);
        launcher.init(p.key, TickMath.getSqrtPriceAtTick(0));
        if (p.pairIs0) {
            // token is currency1: range below the start tick
            launcher.modify(p.key, TickMath.minUsableTick(SPACING), 0, 1e24);
        } else {
            launcher.modify(p.key, 0, TickMath.maxUsableTick(SPACING), 1e24);
        }
    }

    function _ethPool() internal returns (P memory) {
        return _launch(CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(address(launchToken)), 90, 15);
    }

    /// A pool whose pair coin is currency0 or currency1 as asked, with a fresh token on the other side.
    function _erc20Pool(bool pairIs0, uint16 fee, uint16 proto) internal returns (P memory) {
        MockERC20 t;
        do {
            t = new MockERC20("Launch", "LNCH", 18);
        } while ((address(pairToken) < address(t)) != pairIs0);
        t.mint(address(launcher), 1e40);
        t.mint(alice, 1e40);
        vm.prank(alice);
        t.approve(address(swapRouter), type(uint256).max);
        return _launch(Currency.wrap(address(pairToken)), Currency.wrap(address(t)), fee, proto);
    }

    function _bal(Currency c, address who) internal view returns (uint256) {
        return c.balanceOf(who);
    }

    /// Alice swaps. buy = pair in, token out. exactIn = the given side is fixed as input; otherwise as output.
    function _swap(P memory p, bool buy, bool exactIn, uint256 amount) internal returns (BalanceDelta d) {
        bool zeroForOne = buy == p.pairIs0;
        int256 spec = exactIn ? -int256(amount) : int256(amount);
        uint160 limit = zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        uint256 value = p.pair.isAddressZero() && buy ? (exactIn ? amount : 10_000 ether) : 0;
        vm.prank(alice);
        d = swapRouter.swap{value: value}(
            p.key, SwapParams(zeroForOne, spec, limit), PoolSwapTest.TestSettings(false, false), ""
        );
    }

    function _pairDelta(P memory p, BalanceDelta d) internal pure returns (int256) {
        return p.pairIs0 ? d.amount0() : d.amount1();
    }

    function _tokenDelta(P memory p, BalanceDelta d) internal pure returns (int256) {
        return p.pairIs0 ? d.amount1() : d.amount0();
    }

    function _total(P memory p) internal view returns (uint256) {
        TidewellLaunchHook.Accrued memory a = hook.accrued(p.key.toId());
        return uint256(a.creator) + a.protocol + a.buyback;
    }

    function _claims(Currency c) internal view returns (uint256) {
        return manager.balanceOf(address(hook), c.toId());
    }

    function _pastSnipe(P memory p) internal {
        TidewellLaunchHook.PoolConfig memory c = hook.poolConfig(p.key.toId());
        vm.warp(uint256(c.launchTime) + 30);
        vm.roll(block.number + 1);
    }

    // ------------------------------------------------------------------ deployment

    function test_permissionsMatchAddress() public view {
        TidewellLaunchHook.PoolConfig memory none = hook.poolConfig(PoolId.wrap(0));
        assertEq(none.launcher, address(0));
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, FLAGS);
        assertEq(hook.owner(), owner);
        assertTrue(hook.isLauncher(address(launcher)));
    }

    function test_wrongAddressReverts() public {
        address[] memory l = new address[](0);
        address bad = address(uint160(0x2000000000000000000000000000000000000000) | Hooks.BEFORE_SWAP_FLAG);
        vm.expectRevert();
        deployCodeTo("TidewellLaunchHook.sol:TidewellLaunchHook", abi.encode(manager, owner, l), bad);
    }

    // ------------------------------------------------------------------ registration and creation

    function _key(Currency a, Currency b, uint24 fee, IHooks h) internal pure returns (PoolKey memory) {
        (Currency c0, Currency c1) = Currency.unwrap(a) < Currency.unwrap(b) ? (a, b) : (b, a);
        return PoolKey(c0, c1, fee, SPACING, h);
    }

    function test_registerRules() public {
        Currency e = CurrencyLibrary.ADDRESS_ZERO;
        Currency t = Currency.wrap(address(launchToken));
        PoolKey memory k = _key(e, t, 0, IHooks(address(hook)));

        vm.expectRevert(TidewellLaunchHook.NotLauncher.selector);
        hook.registerPool(k, address(1), address(1), 90, 15, true);

        vm.startPrank(address(launcher));
        vm.expectRevert(TidewellLaunchHook.WrongHook.selector);
        hook.registerPool(_key(e, t, 0, IHooks(address(0xBEEF))), address(1), address(1), 90, 15, true);
        vm.expectRevert(TidewellLaunchHook.PoolHasLpFee.selector);
        hook.registerPool(_key(e, t, 3000, IHooks(address(hook))), address(1), address(1), 90, 15, true);
        vm.expectRevert(TidewellLaunchHook.PoolHasLpFee.selector);
        hook.registerPool(
            _key(e, t, LPFeeLibrary.DYNAMIC_FEE_FLAG, IHooks(address(hook))), address(1), address(1), 90, 15, true
        );
        vm.expectRevert(TidewellLaunchHook.BadFee.selector);
        hook.registerPool(k, address(1), address(1), 91, 15, true);
        vm.expectRevert(TidewellLaunchHook.BadFee.selector);
        hook.registerPool(k, address(1), address(1), 0, 0, true);
        vm.expectRevert(TidewellLaunchHook.BadFee.selector);
        hook.registerPool(k, address(1), address(1), 50, 51, true);
        vm.expectRevert(TidewellLaunchHook.ZeroAddress.selector);
        hook.registerPool(k, address(0), address(1), 90, 15, true);
        vm.expectRevert(TidewellLaunchHook.ZeroAddress.selector);
        hook.registerPool(k, address(1), address(0), 90, 15, true);
        hook.registerPool(k, address(1), address(1), 90, 15, true);
        vm.expectRevert(TidewellLaunchHook.AlreadyRegistered.selector);
        hook.registerPool(k, address(2), address(2), 90, 15, true);
        vm.stopPrank();
    }

    function test_onlyRegisteredPoolsCanBeCreated() public {
        PoolKey memory k =
            _key(CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(address(launchToken)), 0, IHooks(address(hook)));
        // not registered: nobody can create a pool with this hook
        vm.expectRevert();
        manager.initialize(k, SQRT_PRICE_1_1);
        launcher.register(k, address(launcher), address(launcher), 90, 15, true);
        // registered, but only its launcher may create it
        vm.prank(alice);
        vm.expectRevert();
        manager.initialize(k, SQRT_PRICE_1_1);
        launcher.init(k, SQRT_PRICE_1_1);
        TidewellLaunchHook.PoolConfig memory c = hook.poolConfig(k.toId());
        assertTrue(c.initialized);
        assertEq(c.launchTime, block.timestamp);
        assertEq(c.launchBlock, block.number);
        // the PoolManager refuses a second initialize anyway
        vm.expectRevert();
        launcher.init(k, SQRT_PRICE_1_1);
    }

    function test_onlyLiquidityProviderCanAddOrRemove() public {
        P memory p = _ethPool();
        ModifyLiquidityParams memory add = ModifyLiquidityParams(-600, 600, 1e18, 0);
        vm.deal(address(this), 10 ether);
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity{value: 1 ether}(p.key, add, "");
        ModifyLiquidityParams memory rem =
            ModifyLiquidityParams(TickMath.minUsableTick(SPACING), 0, -1e18, 0);
        vm.expectRevert();
        modifyLiquidityRouter.modifyLiquidity(p.key, rem, "");
        // the liquidity contract itself can (the real LaunchLocker has no function that removes)
        launcher.modify(p.key, TickMath.minUsableTick(SPACING), 0, -1e18);
    }

    // ------------------------------------------------------------------ fees after the snipe window

    function _checkAllCases(P memory p, uint256 feeBps) internal {
        _pastSnipe(p);
        uint256 amt = 1 ether;

        // buy, exact pair in: alice pays exactly amt, fee = amt * fee
        uint256 before = _total(p);
        BalanceDelta d = _swap(p, true, true, amt);
        assertEq(_pairDelta(p, d), -int256(amt), "buy exact-in pays the exact input");
        assertGt(_tokenDelta(p, d), 0);
        assertEq(_total(p) - before, amt * feeBps / BPS, "buy exact-in fee");

        // sell, exact pair out: alice receives exactly amt, fee = amt * fee on top (paid in more tokens)
        before = _total(p);
        d = _swap(p, false, false, amt / 2);
        assertEq(_pairDelta(p, d), int256(amt / 2), "sell exact-out receives the exact output");
        assertLt(_tokenDelta(p, d), 0);
        assertEq(_total(p) - before, (amt / 2) * feeBps / BPS, "sell exact-out fee");

        // sell, exact token in: fee on the pair coin that came out
        before = _total(p);
        uint256 tokens = 3e17; // less than the tokens bought above, so the pool has the pair coin to pay out
        d = _swap(p, false, true, tokens);
        assertEq(_tokenDelta(p, d), -int256(tokens));
        uint256 fee = _total(p) - before;
        uint256 got = uint256(_pairDelta(p, d));
        assertEq(fee, (got + fee) * feeBps / BPS, "sell exact-in fee on the pool output");

        // buy, exact token out: fee on the pair coin that went in, paid on top
        before = _total(p);
        d = _swap(p, true, false, tokens);
        assertEq(_tokenDelta(p, d), int256(tokens), "buy exact-out receives the exact tokens");
        fee = _total(p) - before;
        uint256 paid = uint256(-_pairDelta(p, d));
        assertEq(fee, (paid - fee) * feeBps / BPS, "buy exact-out fee on the pool input");

        // the hook holds exactly the booked fees as claims, all in the pair coin, never in the token
        assertEq(_claims(p.pair), _total(p));
        assertEq(_claims(p.token), 0);
    }

    function test_feesEthPool() public {
        _checkAllCases(_ethPool(), 90);
    }

    function test_feesPairIsCurrency0() public {
        _checkAllCases(_erc20Pool(true, 85, 5), 85);
    }

    function test_feesPairIsCurrency1() public {
        _checkAllCases(_erc20Pool(false, 90, 15), 90);
    }

    function test_normalSplit() public {
        P memory p = _ethPool();
        _pastSnipe(p);
        _swap(p, true, true, 10 ether);
        TidewellLaunchHook.Accrued memory a = hook.accrued(p.key.toId());
        uint256 normal = 10 ether * 90 / BPS;
        assertEq(a.protocol, normal * 15 / 90);
        assertEq(a.creator, normal - normal * 15 / 90);
        assertEq(a.buyback, 0);
    }

    // ------------------------------------------------------------------ snipe fee

    function test_snipeCurve() public {
        P memory p = _ethPool();
        PoolId id = p.key.toId();
        uint256 t0 = hook.poolConfig(id).launchTime;
        vm.roll(block.number + 1);
        assertEq(hook.currentFeeBps(id), 5000);
        vm.warp(t0 + 15);
        assertEq(hook.currentFeeBps(id), uint256(5000) - uint256(4910) * 15 / 30);
        vm.warp(t0 + 29);
        assertEq(hook.currentFeeBps(id), uint256(5000) - uint256(4910) * 29 / 30);
        vm.warp(t0 + 30);
        assertEq(hook.currentFeeBps(id), 90);
        vm.warp(t0 + 1 days);
        assertEq(hook.currentFeeBps(id), 90);
    }

    function test_snipeBuyAndSplit() public {
        P memory p = _ethPool();
        vm.roll(block.number + 1); // not the launch block
        uint256 amt = 1 ether;
        BalanceDelta d = _swap(p, true, true, amt);
        assertEq(_pairDelta(p, d), -int256(amt));
        TidewellLaunchHook.Accrued memory a = hook.accrued(p.key.toId());
        uint256 total = amt * 5000 / BPS;
        uint256 normal = amt * 90 / BPS;
        uint256 extra = total - normal;
        assertEq(uint256(a.creator) + a.protocol + a.buyback, total);
        assertEq(a.creator, normal - normal * 15 / 90);
        assertEq(a.protocol, normal * 15 / 90 + extra / 6);
        assertEq(a.buyback, extra - extra / 6);
    }

    function test_snipeAlsoOnSells() public {
        P memory p = _ethPool();
        _pastSnipe(p);
        BalanceDelta b = _swap(p, true, true, 1 ether); // buy after the window to have tokens to sell
        uint256 tokens = uint256(_tokenDelta(p, b));
        // a fresh pool to sell into during its own window
        P memory q = _erc20Pool(false, 90, 15);
        vm.roll(block.number + 1);
        _swap(q, true, true, 10 ether);
        uint256 before = _total(q);
        BalanceDelta d = _swap(q, false, true, 1e18);
        uint256 fee = _total(q) - before;
        uint256 got = uint256(_pairDelta(q, d));
        assertEq(fee, (got + fee) * 5000 / BPS, "50% snipe fee on a sell in the first second");
        tokens; // silence
    }

    function test_devBuyInLaunchBlockPaysNormalFee() public {
        P memory p = _ethPool();
        // same block as the launch: the launcher's own swap pays 0.90%
        launcher.swap(p.key, true, -1 ether);
        assertEq(_total(p), 1 ether * 90 / BPS);
        // anyone else in the same block pays the snipe fee
        uint256 before = _total(p);
        _swap(p, true, true, 1 ether);
        assertEq(_total(p) - before, 1 ether * 5000 / BPS);
        // the launcher in a later block pays it too
        vm.roll(block.number + 1);
        before = _total(p);
        launcher.swap(p.key, true, -1 ether);
        assertEq(_total(p) - before, 1 ether * 5000 / BPS);
    }

    // ------------------------------------------------------------------ partial fills

    function test_partialFillReverts() public {
        P memory p = _ethPool();
        _pastSnipe(p);
        (uint160 price,,,) = manager.getSlot0(p.key.toId());
        // exact pair in with a price limit just past the current price: cannot fill the whole input
        bool zeroForOne = p.pairIs0;
        uint160 limit = zeroForOne ? price - 1e10 : price + 1e10;
        vm.prank(alice);
        vm.expectRevert();
        swapRouter.swap{value: 100 ether}(
            p.key, SwapParams(zeroForOne, -100 ether, limit), PoolSwapTest.TestSettings(false, false), ""
        );
        // exact pair out larger than the pair coin in the pool: cannot fill
        vm.prank(alice);
        vm.expectRevert();
        swapRouter.swap(
            p.key,
            SwapParams(!zeroForOne, 1000 ether, zeroForOne ? TickMath.MAX_SQRT_PRICE - 1 : TickMath.MIN_SQRT_PRICE + 1),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    // ------------------------------------------------------------------ collecting

    function test_collectOnlyCollectorAndIsolated() public {
        P memory p = _ethPool();
        P memory q = _launch(CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(address(_newToken())), 90, 15);
        _pastSnipe(p);
        _swap(p, true, true, 2 ether);
        _swap(q, true, true, 5 ether);
        uint256 tp = _total(p);
        uint256 tq = _total(q);
        assertEq(_claims(CurrencyLibrary.ADDRESS_ZERO), tp + tq);

        vm.prank(alice);
        vm.expectRevert(TidewellLaunchHook.NotCollector.selector);
        hook.collect(p.key);

        (uint256 c, uint256 pr, uint256 b) = launcher.collect(p.key);
        assertEq(c + pr + b, tp);
        assertEq(_total(p), 0);
        assertEq(_total(q), tq, "other pool untouched");
        assertEq(manager.balanceOf(address(launcher), 0), tp);
        assertEq(_claims(CurrencyLibrary.ADDRESS_ZERO), tq);
        // nothing left: a second collect returns zeros
        (c, pr, b) = launcher.collect(p.key);
        assertEq(c + pr + b, 0);
        // redeeming the claims gives real ETH
        address to = makeAddr("feeWallet");
        launcher.redeem(CurrencyLibrary.ADDRESS_ZERO, tp, to);
        assertEq(to.balance, tp);
    }

    function _newToken() internal returns (MockERC20 t) {
        t = new MockERC20("Launch2", "L2", 18);
        t.mint(address(launcher), 1e40);
    }

    function test_collectUnregisteredReverts() public {
        PoolKey memory k =
            _key(CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(address(launchToken)), 0, IHooks(address(hook)));
        vm.expectRevert(TidewellLaunchHook.NotRegistered.selector);
        hook.collect(k);
    }

    /// A stock token that blocks the fee collector cannot stop trading: fees are only booked as claims.
    function test_blockedCollectorDoesNotStopTrading() public {
        BlockingERC20 stock = new BlockingERC20();
        stock.mint(alice, 1e40);
        vm.prank(alice);
        stock.approve(address(swapRouter), type(uint256).max);
        MockERC20 t = _newToken();
        P memory p = _launch(Currency.wrap(address(stock)), Currency.wrap(address(t)), 90, 15);
        t.mint(alice, 1e40);
        vm.prank(alice);
        t.approve(address(swapRouter), type(uint256).max);
        stock.setBlocked(address(launcher), true); // the collector
        stock.setBlocked(address(hook), true); // even the hook itself
        _pastSnipe(p);
        _swap(p, true, true, 1 ether);
        _swap(p, false, true, 1e18);
        assertGt(_total(p), 0);
        // collecting still works (claims, no token transfer); only redeeming to a blocked address fails
        launcher.collect(p.key);
        vm.expectRevert();
        launcher.redeem(Currency.wrap(address(stock)), 1, address(launcher));
    }

    // ------------------------------------------------------------------ owner

    function test_ownerCanOnlyManageLaunchers() public {
        address l2 = makeAddr("launcher2");
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        hook.setLauncher(l2, true);
        vm.prank(owner);
        hook.setLauncher(l2, true);
        assertTrue(hook.isLauncher(l2));
        vm.prank(owner);
        vm.expectRevert(TidewellLaunchHook.RenounceDisabled.selector);
        hook.renounceOwnership();
        vm.prank(owner);
        vm.expectRevert(TidewellLaunchHook.ZeroAddress.selector);
        hook.setLauncher(address(0), true);
    }

    function test_removedLauncherKeepsExistingPoolsWorking() public {
        P memory p = _ethPool();
        vm.prank(owner);
        hook.setLauncher(address(launcher), false);
        _pastSnipe(p);
        _swap(p, true, true, 1 ether);
        assertGt(_total(p), 0);
        launcher.collect(p.key);
        PoolKey memory k = _key(CurrencyLibrary.ADDRESS_ZERO, Currency.wrap(address(_newToken())), 0, IHooks(address(hook)));
        vm.expectRevert(TidewellLaunchHook.NotLauncher.selector);
        launcher.register(k, address(launcher), address(launcher), 90, 15, true);
    }

    function test_ownershipTwoStep() public {
        address next = makeAddr("next");
        vm.prank(owner);
        hook.transferOwnership(next);
        assertEq(hook.owner(), owner);
        vm.prank(next);
        hook.acceptOwnership();
        assertEq(hook.owner(), next);
    }

    // ------------------------------------------------------------------ misc

    function test_lastSwapBlock() public {
        P memory p = _ethPool();
        vm.roll(block.number + 5);
        _swap(p, true, true, 1 ether);
        assertEq(hook.poolConfig(p.key.toId()).lastSwapBlock, block.number);
    }

    function test_directHookCallsRejected() public {
        P memory p = _ethPool();
        vm.expectRevert(TidewellLaunchHook.NotPoolManager.selector);
        hook.beforeSwap(alice, p.key, SwapParams(true, -1, 0), "");
        vm.expectRevert(TidewellLaunchHook.NotPoolManager.selector);
        hook.beforeInitialize(alice, p.key, 0);
    }

    function test_unusedHooksRevert() public {
        P memory p = _ethPool();
        vm.expectRevert(TidewellLaunchHook.HookNotImplemented.selector);
        hook.beforeDonate(alice, p.key, 0, 0, "");
    }

    function test_donateStillWorks() public {
        // donations are not hooked: they simply go to the pool's liquidity (the locked launch position)
        P memory p = _ethPool();
        _pastSnipe(p);
        _swap(p, true, true, 1 ether);
        vm.deal(address(this), 1 ether);
        donateRouter.donate{value: 0.1 ether}(p.key, 0.1 ether, 0, "");
    }

    // ------------------------------------------------------------------ fuzz

    function testFuzz_feeInvariants(uint8 kind, bool buy, bool exactIn, uint96 rawAmount, uint8 secs) public {
        P memory p;
        uint16 fee;
        if (kind % 3 == 0) {
            p = _ethPool();
            fee = 90;
        } else if (kind % 3 == 1) {
            p = _erc20Pool(true, 85, 5);
            fee = 85;
        } else {
            p = _erc20Pool(false, 90, 15);
            fee = 90;
        }
        // seed some pair coin into the pool so sells can fill
        _pastSnipe(p);
        _swap(p, true, true, 50 ether);
        uint256 t0 = hook.poolConfig(p.key.toId()).launchTime;
        vm.warp(t0 + (secs % 45));
        vm.roll(block.number + 1);
        uint256 rate = hook.currentFeeBps(p.key.toId());
        assertGe(rate, fee);
        assertLe(rate, 5000);

        uint256 amount = bound(rawAmount, 1e6, buy ? 10 ether : 1e21);
        if (!exactIn && !buy) amount = bound(rawAmount, 1e6, 10 ether); // exact pair out within what the pool holds
        if (!exactIn && buy) amount = bound(rawAmount, 1e6, 1e20); // exact tokens out
        uint256 before = _total(p);
        BalanceDelta d = _swap(p, buy, exactIn, amount);
        uint256 f = _total(p) - before;
        int256 pd = _pairDelta(p, d);

        // the fee is the rate on the pair amount that traded, rounded down
        uint256 base;
        if (buy && exactIn) base = amount;
        else if (!buy && !exactIn) base = amount;
        else if (!buy && exactIn) base = uint256(pd) + f;
        else base = uint256(-pd) - f;
        assertEq(f, base * rate / BPS);
        // fee never more than half of the pair amount
        assertLe(f * 2, base);
        // claims always equal the books; never any claim on a launch token
        assertEq(_claims(p.pair), _total(p));
        assertEq(_claims(p.token), 0);
    }
}
