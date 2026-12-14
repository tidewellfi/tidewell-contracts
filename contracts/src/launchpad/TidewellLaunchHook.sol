// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";

/// @title Tidewell launch hook
/// @notice Uniswap v4 hook for Tidewell launch pools. It does three things and nothing else:
///  1. Takes the trading fee, always in the pair coin (ETH, USDG, a stock token or TIDE), never in the launched token.
///  2. During the first 30 seconds after a launch, a higher fee (the snipe fee) that falls in a straight line from 50%
///     to the normal fee. It applies to buys and sells. The launch contract's own dev buy in the launch block pays only
///     the normal fee.
///  3. Only the pool's own launch contract may create the pool and only its liquidity contract may add or remove
///     liquidity.
/// Fees are never sent out during a swap: the hook only books them as claims inside the PoolManager (ERC-6909) and
/// keeps a per-pool record. A pool's collector takes them later with collect(). So no token transfer (for example a
/// stock token that blocks an address) can ever stop trading in a pool.
/// Nothing here can be changed for an existing pool: fees, split, collector and liquidity contract are fixed when the
/// pool is registered. The owner (the Tidewell timelock) can only allow or remove launch contracts, which affects new
/// pools only. There is no pause, no upgrade and no way for anyone to take funds.
contract TidewellLaunchHook is IHooks, Ownable2Step {
    using PoolIdLibrary for PoolKey;
    using SafeCast for uint256;

    // ------------------------------------------------------------------ limits (fixed in code)

    /// @notice Highest normal fee a pool can ever have: 0.90%.
    uint16 public constant MAX_FEE_BPS = 90;
    /// @notice Snipe fee at the moment of launch: 50%.
    uint16 public constant SNIPE_START_BPS = 5000;
    /// @notice Seconds over which the snipe fee falls to the normal fee.
    uint32 public constant SNIPE_SECONDS = 30;
    uint256 private constant BPS = 10_000;

    // ------------------------------------------------------------------ storage

    IPoolManager public immutable poolManager;

    /// @notice Launch contracts allowed to register new pools.
    mapping(address => bool) public isLauncher;

    struct PoolConfig {
        address launcher; // registered the pool; may initialize it; its dev buy in the launch block skips the snipe fee
        address liquidityProvider; // the only address that may add or remove liquidity
        address collector; // the only address that may collect this pool's fees
        uint16 feeBps; // normal fee, e.g. 90 = 0.90%
        uint16 protocolBps; // Tidewell's part of feeBps, e.g. 15 = 0.15% (rest of the normal fee is the creator's)
        bool pairIsCurrency0; // true when the pair coin is currency0 (always true for native ETH)
        bool initialized;
        uint40 launchTime; // block timestamp of initialization
        uint64 launchBlock; // block number of initialization
        uint64 lastSwapBlock; // block of the most recent swap (used by the graduation check)
    }

    /// @notice Fees booked for a pool and not yet collected, all in the pair coin.
    struct Accrued {
        uint128 creator; // creator's part of the normal fee
        uint128 protocol; // Tidewell's part of the normal fee plus 1/6 of every snipe extra
        uint128 buyback; // 5/6 of every snipe extra: buys back and burns this pool's own token
    }

    mapping(PoolId => PoolConfig) internal _pools;
    mapping(PoolId => Accrued) internal _accrued;

    // ------------------------------------------------------------------ events

    event LauncherSet(address indexed launcher, bool allowed);
    event PoolRegistered(
        PoolId indexed id,
        address indexed launcher,
        address liquidityProvider,
        address collector,
        uint16 feeBps,
        uint16 protocolBps,
        bool pairIsCurrency0
    );
    event PoolLaunched(PoolId indexed id, uint40 launchTime, uint64 launchBlock);
    event FeeTaken(PoolId indexed id, uint256 creator, uint256 protocol, uint256 buyback);
    event Collected(PoolId indexed id, address indexed collector, uint256 creator, uint256 protocol, uint256 buyback);

    // ------------------------------------------------------------------ errors

    error NotPoolManager();
    error NotLauncher();
    error NotCollector();
    error HookNotImplemented();
    error WrongHook();
    error PoolHasLpFee();
    error BadFee();
    error ZeroAddress();
    error AlreadyRegistered();
    error NotRegistered();
    error NotPoolLauncher();
    error AlreadyInitialized();
    error NotLiquidityProvider();
    error PartialFill();
    error RenounceDisabled();

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        _;
    }

    /// @param _poolManager the Uniswap v4 PoolManager
    /// @param _owner the Tidewell timelock (the only one that can allow or remove launch contracts)
    /// @param _launchers launch contracts allowed from the start
    constructor(IPoolManager _poolManager, address _owner, address[] memory _launchers) Ownable(_owner) {
        if (address(_poolManager) == address(0)) revert ZeroAddress();
        poolManager = _poolManager;
        // The deploy address must carry exactly these permission bits, otherwise the PoolManager would call
        // different functions than the ones below expect. Reverts if the address was mined wrong.
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
        for (uint256 i; i < _launchers.length; ++i) {
            if (_launchers[i] == address(0)) revert ZeroAddress();
            isLauncher[_launchers[i]] = true;
            emit LauncherSet(_launchers[i], true);
        }
    }

    /// @notice The hook functions this contract uses. Encoded in the last bits of its address.
    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------------ owner: launch contracts only

    /// @notice Allow or remove a launch contract. Only affects pools registered afterwards.
    function setLauncher(address launcher, bool allowed) external onlyOwner {
        if (launcher == address(0)) revert ZeroAddress();
        isLauncher[launcher] = allowed;
        emit LauncherSet(launcher, allowed);
    }

    /// @dev Without an owner no launch contract could ever be added or removed again.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ------------------------------------------------------------------ launch contracts

    /// @notice Register a pool before it is created. Everything set here is permanent for that pool.
    /// @param key the pool; must use this hook and have no LP fee
    /// @param liquidityProvider the only address allowed to add or remove liquidity (the launch locker)
    /// @param collector the only address allowed to collect this pool's fees
    /// @param feeBps the normal fee (at most MAX_FEE_BPS)
    /// @param protocolBps Tidewell's part of feeBps
    /// @param pairIsCurrency0 whether the pair coin is currency0
    function registerPool(
        PoolKey calldata key,
        address liquidityProvider,
        address collector,
        uint16 feeBps,
        uint16 protocolBps,
        bool pairIsCurrency0
    ) external {
        if (!isLauncher[msg.sender]) revert NotLauncher();
        if (address(key.hooks) != address(this)) revert WrongHook();
        // fee 0 also rules out the dynamic-fee flag: the hook takes the only fee, liquidity earns nothing.
        if (key.fee != 0) revert PoolHasLpFee();
        if (feeBps == 0 || feeBps > MAX_FEE_BPS || protocolBps > feeBps) revert BadFee();
        if (liquidityProvider == address(0) || collector == address(0)) revert ZeroAddress();
        PoolId id = key.toId();
        PoolConfig storage p = _pools[id];
        if (p.launcher != address(0)) revert AlreadyRegistered();
        p.launcher = msg.sender;
        p.liquidityProvider = liquidityProvider;
        p.collector = collector;
        p.feeBps = feeBps;
        p.protocolBps = protocolBps;
        p.pairIsCurrency0 = pairIsCurrency0;
        emit PoolRegistered(id, msg.sender, liquidityProvider, collector, feeBps, protocolBps, pairIsCurrency0);
    }

    /// @notice Hand a pool's booked fees to its collector as PoolManager claims (ERC-6909) on the pair coin.
    /// @dev The collector redeems the claims itself (PoolManager unlock + burn + take).
    function collect(PoolKey calldata key) external returns (uint256 creator, uint256 protocol, uint256 buyback) {
        PoolId id = key.toId();
        PoolConfig storage p = _pools[id];
        if (p.launcher == address(0)) revert NotRegistered();
        if (msg.sender != p.collector) revert NotCollector();
        Accrued memory a = _accrued[id];
        (creator, protocol, buyback) = (a.creator, a.protocol, a.buyback);
        uint256 total = creator + protocol + buyback;
        if (total == 0) return (0, 0, 0);
        delete _accrued[id];
        Currency pair = p.pairIsCurrency0 ? key.currency0 : key.currency1;
        poolManager.transfer(p.collector, pair.toId(), total);
        emit Collected(id, p.collector, creator, protocol, buyback);
    }

    // ------------------------------------------------------------------ views

    function poolConfig(PoolId id) external view returns (PoolConfig memory) {
        return _pools[id];
    }

    function accrued(PoolId id) external view returns (Accrued memory) {
        return _accrued[id];
    }

    /// @notice The fee (in basis points) a normal swap in this pool would pay right now.
    function currentFeeBps(PoolId id) external view returns (uint256) {
        PoolConfig storage p = _pools[id];
        if (!p.initialized) return 0;
        return _feeBps(p, false);
    }

    // ------------------------------------------------------------------ hook: pool creation and liquidity

    function beforeInitialize(address sender, PoolKey calldata key, uint160)
        external
        onlyPoolManager
        returns (bytes4)
    {
        PoolConfig storage p = _pools[key.toId()];
        if (p.launcher == address(0)) revert NotRegistered();
        if (sender != p.launcher) revert NotPoolLauncher();
        if (p.initialized) revert AlreadyInitialized(); // the PoolManager also refuses a second initialize
        p.initialized = true;
        p.launchTime = uint40(block.timestamp);
        p.launchBlock = uint64(block.number);
        emit PoolLaunched(key.toId(), p.launchTime, p.launchBlock);
        return IHooks.beforeInitialize.selector;
    }

    function beforeAddLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        external
        view
        onlyPoolManager
        returns (bytes4)
    {
        if (sender != _pools[key.toId()].liquidityProvider) revert NotLiquidityProvider();
        return IHooks.beforeAddLiquidity.selector;
    }

    function beforeRemoveLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) external view onlyPoolManager returns (bytes4) {
        if (sender != _pools[key.toId()].liquidityProvider) revert NotLiquidityProvider();
        return IHooks.beforeRemoveLiquidity.selector;
    }

    // ------------------------------------------------------------------ hook: swaps

    /// @dev When the pair coin is the amount the swapper fixed (exact pair in, or exact pair out), the fee is taken here
    /// on that fixed amount: an exact input is reduced by the fee, an exact output is increased by it so the swapper
    /// still receives exactly what was asked.
    function beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        PoolConfig storage p = _pools[id];
        if (!_pairIsSpecified(p.pairIsCurrency0, params)) {
            return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        uint256 amount = _abs(params.amountSpecified);
        uint256 fee = _bookFee(id, p, sender, amount);
        if (fee == 0) return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        // The hook is credited `fee` of the pair coin after the swap; minting the claim now settles that credit.
        poolManager.mint(address(this), _pair(key, p).toId(), fee);
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(fee.toInt128(), 0), 0);
    }

    /// @dev When the pair coin is the amount that follows from the swap (exact token in, or exact token out), the fee is
    /// taken here on the real amount that moved. When the fee was already taken in beforeSwap, this only checks that the
    /// swap was filled completely, so a fee is never charged on an amount that did not trade.
    function afterSwap(address sender, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        PoolConfig storage p = _pools[id];
        p.lastSwapBlock = uint64(block.number);

        int128 pairDelta = p.pairIsCurrency0 ? delta.amount0() : delta.amount1();
        uint256 pairMoved = _abs128(pairDelta);

        if (_pairIsSpecified(p.pairIsCurrency0, params)) {
            // beforeSwap took fee on the fixed amount and changed the amount to swap by that fee. Recompute the amount
            // the pool should have moved and refuse a partial fill (only possible with a price limit or an empty side).
            // Same inputs as in beforeSwap (same block, same sender, same amount), so the same fee.
            uint256 asked = _abs(params.amountSpecified);
            (uint256 feeTaken,,,) = _fee(p, sender, asked);
            uint256 expected = params.amountSpecified < 0 ? asked - feeTaken : asked + feeTaken;
            if (pairMoved != expected) revert PartialFill();
            return (IHooks.afterSwap.selector, 0);
        }

        uint256 fee = _bookFee(id, p, sender, pairMoved);
        if (fee == 0) return (IHooks.afterSwap.selector, 0);
        poolManager.mint(address(this), _pair(key, p).toId(), fee);
        return (IHooks.afterSwap.selector, fee.toInt128());
    }

    // ------------------------------------------------------------------ fee logic

    /// @dev Book the fee on `amount` of the pair coin for the pool. Returns the total fee.
    function _bookFee(PoolId id, PoolConfig storage p, address sender, uint256 amount) private returns (uint256 total) {
        uint256 creator;
        uint256 protocol;
        uint256 buyback;
        (total, creator, protocol, buyback) = _fee(p, sender, amount);
        if (total == 0) return 0;
        Accrued storage a = _accrued[id];
        a.creator += creator.toUint128();
        a.protocol += protocol.toUint128();
        a.buyback += buyback.toUint128();
        emit FeeTaken(id, creator, protocol, buyback);
    }

    /// @dev The fee on `amount` of the pair coin and its split. The normal part is split between the creator and
    /// Tidewell by protocolBps; anything above the normal fee (the snipe extra) goes 1/6 to Tidewell and 5/6 to the
    /// buyback and burn of this pool's own token.
    function _fee(PoolConfig storage p, address sender, uint256 amount)
        private
        view
        returns (uint256 total, uint256 creator, uint256 protocol, uint256 buyback)
    {
        bool devBuy = sender == p.launcher && block.number == p.launchBlock;
        uint256 feeBps = p.feeBps;
        total = amount * _feeBps(p, devBuy) / BPS;
        uint256 normal = amount * feeBps / BPS; // never more than total: the rate is never below feeBps
        uint256 extra = total - normal;
        protocol = normal * p.protocolBps / feeBps;
        creator = normal - protocol;
        uint256 extraProtocol = extra / 6;
        buyback = extra - extraProtocol;
        protocol += extraProtocol;
    }

    /// @dev Fee rate in basis points: the snipe fee falls in a straight line from SNIPE_START_BPS at launch to feeBps
    /// after SNIPE_SECONDS. The launch contract's dev buy in the launch block pays feeBps.
    function _feeBps(PoolConfig storage p, bool devBuy) private view returns (uint256) {
        uint256 elapsed = block.timestamp - p.launchTime;
        if (devBuy || elapsed >= SNIPE_SECONDS) return p.feeBps;
        return SNIPE_START_BPS - (SNIPE_START_BPS - p.feeBps) * elapsed / SNIPE_SECONDS;
    }

    /// @dev True when the pair coin is the currency whose amount the swapper fixed.
    function _pairIsSpecified(bool pairIsCurrency0, SwapParams calldata params) private pure returns (bool) {
        bool specifiedIs0 = (params.amountSpecified < 0) == params.zeroForOne;
        return specifiedIs0 == pairIsCurrency0;
    }

    function _pair(PoolKey calldata key, PoolConfig storage p) private view returns (Currency) {
        return p.pairIsCurrency0 ? key.currency0 : key.currency1;
    }

    function _abs(int256 x) private pure returns (uint256) {
        return x < 0 ? uint256(-x) : uint256(x);
    }

    function _abs128(int128 x) private pure returns (uint256) {
        return x < 0 ? uint256(-int256(x)) : uint256(int256(x));
    }

    // ------------------------------------------------------------------ unused hook functions

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata) external pure returns (bytes4) {
        revert HookNotImplemented();
    }
}
