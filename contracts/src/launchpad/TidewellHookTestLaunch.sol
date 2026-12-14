// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {TidewellLaunchHook} from "./TidewellLaunchHook.sol";

/// @notice Fixed-supply token for the hook's test pool. All supply goes into the pool.
contract TidewellHookTestToken is ERC20 {
    constructor(address to, uint256 supply) ERC20("Tidewell Hook Test", "TWHT") {
        _mint(to, supply);
    }
}

/// @title One test launch for the Tidewell launch hook
/// @notice Creates exactly one ETH pool with the hook, the way a real Tidewell launch does: a new 1,000,000,000 token,
/// all of it as one-sided liquidity from the start price upward, locked here forever (there is no way to remove it).
/// It is the pool's launcher, liquidity contract and fee collector. Its fees can only go to `feeRecipient`.
/// Used to have a live pool on mainnet for Uniswap's hook review; not part of the launchpad.
contract TidewellHookTestLaunch is IUnlockCallback {
    uint256 public constant SUPPLY = 1_000_000_000 ether;
    int24 public constant TICK_SPACING = 200;
    uint16 public constant FEE_BPS = 90; // 0.90%
    uint16 public constant PROTOCOL_BPS = 15; // 0.15%

    IPoolManager public immutable poolManager;
    address public immutable deployer;
    address public immutable feeRecipient;

    TidewellLaunchHook public hook;
    TidewellHookTestToken public token;
    PoolKey internal _key;

    error NotDeployer();
    error AlreadyLaunched();
    error NotLaunched();
    error NotPoolManager();
    error BadTick();

    constructor(IPoolManager _poolManager, address _feeRecipient) {
        poolManager = _poolManager;
        deployer = msg.sender;
        feeRecipient = _feeRecipient;
    }

    function key() external view returns (PoolKey memory) {
        return _key;
    }

    /// @notice Create the token and the pool and add all tokens as liquidity. Can run once.
    /// @param _hook the launch hook (must already allow this contract as a launcher)
    /// @param startTick tick of the start price (tokens per ETH, a multiple of TICK_SPACING)
    function launch(TidewellLaunchHook _hook, int24 startTick) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(token) != address(0)) revert AlreadyLaunched();
        if (startTick % TICK_SPACING != 0 || startTick <= TickMath.minUsableTick(TICK_SPACING)) revert BadTick();
        hook = _hook;
        token = new TidewellHookTestToken(address(this), SUPPLY);
        // Native ETH is address(0), so it is always currency0.
        _key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token)),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(address(_hook))
        });
        _hook.registerPool(_key, address(this), address(this), FEE_BPS, PROTOCOL_BPS, true);
        poolManager.initialize(_key, TickMath.getSqrtPriceAtTick(startTick));
        poolManager.unlock(abi.encode(uint8(0), startTick));
    }

    /// @notice Collect the pool's fees from the hook and send them, in ETH, to feeRecipient. Anyone may call it.
    function collect() external {
        if (address(token) == address(0)) revert NotLaunched();
        (uint256 c, uint256 p, uint256 b) = hook.collect(_key);
        uint256 total = c + p + b;
        if (total != 0) poolManager.unlock(abi.encode(uint8(1), total));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        uint8 action = abi.decode(data[:32], (uint8));
        if (action == 0) {
            (, int24 startTick) = abi.decode(data, (uint8, int24));
            // Tokens are currency1: a range entirely below the current tick holds only currency1. As the token's
            // price in ETH rises, tokens per ETH (the pool price) falls, moving the price down into this range.
            int24 lower = TickMath.minUsableTick(TICK_SPACING);
            uint128 liquidity = LiquidityAmounts.getLiquidityForAmount1(
                TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(startTick), SUPPLY
            );
            (BalanceDelta delta,) = poolManager.modifyLiquidity(
                _key,
                ModifyLiquidityParams({
                    tickLower: lower,
                    tickUpper: startTick,
                    liquidityDelta: int256(uint256(liquidity)),
                    salt: bytes32(0)
                }),
                ""
            );
            uint256 owed = uint256(uint128(-delta.amount1()));
            poolManager.sync(_key.currency1);
            token.transfer(address(poolManager), owed);
            poolManager.settle();
        } else {
            (, uint256 total) = abi.decode(data, (uint8, uint256));
            poolManager.burn(address(this), 0, total);
            poolManager.take(Currency.wrap(address(0)), feeRecipient, total);
        }
        return "";
    }
}
