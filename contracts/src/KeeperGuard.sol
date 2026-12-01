// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

interface IGuardFactory {
    function isVault(address a) external view returns (bool);
}

interface IPokeView {
    function pokes(uint256 id) external view returns (int24 tick, uint32 at);
}

/// @title KeeperGuard
/// @notice The keeper of every Tidewell factory. The keeper wallet (the operator) sends all its actions through this
///         contract, which enforces limits on top of what each vault enforces itself, the same for every vault version
///         (the first vaults had none of their own):
///          - compound: at most once per position every COMPOUND_COOLDOWN;
///          - swaps (a compound or range move with a swap): at most SWAPS_PER_DAY per position in 24 hours;
///          - poke (recording a price for the price check): only once the last recorded price was used or expired,
///            so it cannot be repeated for gas refunds.
///         Other contracts that take orders from the keeper (the revenue router, the buyback burner, the liquidity
///         locker, the bundler, the factories' swap pool setting) are reached only when the owner listed them.
///         Gas refunds the vaults pay go straight on to the operator; this contract keeps nothing.
/// @dev Owner: the 48-hour timelock (sets the operator, the factories and the listed contracts). Guardian: the admin
///      Safe, which can take the operator's rights away at once.
contract KeeperGuard is Ownable2Step, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    uint32 public constant COMPOUND_COOLDOWN = 4 hours;
    uint8 public constant SWAPS_PER_DAY = 4;
    uint32 public constant POKE_MAX_AGE = 30 minutes; // as in the vaults

    bytes4 internal constant POKE = bytes4(keccak256("poke(uint256)"));
    bytes4 internal constant COMPOUND = bytes4(keccak256("compound(uint256,bool,uint256,bytes)"));
    bytes4 internal constant REBALANCE = bytes4(keccak256("rebalance(uint256,int24,int24,bool,uint256,bytes)"));

    address public immutable weth;
    address public operator;
    address public guardian;
    address[] public factories;
    mapping(address target => bool) public listed;

    struct PositionLimits {
        uint32 lastCompound;
        uint32 swapWindowStart;
        uint8 swaps;
    }

    mapping(address vault => mapping(uint256 id => PositionLimits)) public limits;

    event OperatorSet(address operator);
    event GuardianSet(address guardian);
    event FactoryAdded(address factory);
    event Listed(address indexed target, bool listed);

    error NotOperator();
    error NotGuardian();
    error NotAllowed();
    error TooSoon();
    error TooManySwaps();
    error BadInput();

    constructor(
        address owner_,
        address operator_,
        address guardian_,
        address weth_,
        address[] memory factories_,
        address[] memory listed_
    ) Ownable(owner_) {
        if (guardian_ == address(0) || weth_ == address(0)) revert BadInput();
        operator = operator_;
        guardian = guardian_;
        weth = weth_;
        for (uint256 i; i < factories_.length; ++i) {
            factories.push(factories_[i]);
            emit FactoryAdded(factories_[i]);
        }
        for (uint256 i; i < listed_.length; ++i) {
            listed[listed_[i]] = true;
            emit Listed(listed_[i], true);
        }
        emit OperatorSet(operator_);
        emit GuardianSet(guardian_);
    }

    /// Gas refunds from the vaults arrive here and are passed on in the same call.
    receive() external payable {}

    // ---------------------------------------------------------------- the keeper's calls

    /// @notice Runs one keeper action on `target`, within the limits. Reverts with the target's own error.
    function exec(address target, bytes calldata data) external nonReentrant returns (bytes memory ret) {
        if (msg.sender != operator) revert NotOperator();
        ret = _exec(target, data);
        _passOnRefunds();
    }

    /// @notice Several keeper actions in one transaction (for example the pokes of many positions). All or nothing.
    function execMany(address[] calldata targets, bytes[] calldata data) external nonReentrant {
        if (msg.sender != operator) revert NotOperator();
        if (targets.length != data.length) revert BadInput();
        for (uint256 i; i < targets.length; ++i) {
            _exec(targets[i], data[i]);
        }
        _passOnRefunds();
    }

    function _exec(address target, bytes calldata data) internal returns (bytes memory ret) {
        if (!listed[target]) {
            if (!_isVault(target)) revert NotAllowed();
            _checkVaultCall(target, data);
        }
        bool ok;
        (ok, ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    // ---------------------------------------------------------------- views

    function factoryCount() external view returns (uint256) {
        return factories.length;
    }

    // ---------------------------------------------------------------- owner and guardian

    function setOperator(address o) external onlyOwner {
        operator = o;
        emit OperatorSet(o);
    }

    function setGuardian(address g) external onlyOwner {
        if (g == address(0)) revert BadInput();
        guardian = g;
        emit GuardianSet(g);
    }

    function addFactory(address f) external onlyOwner {
        if (f == address(0)) revert BadInput();
        factories.push(f);
        emit FactoryAdded(f);
    }

    function setListed(address target, bool on) external onlyOwner {
        listed[target] = on;
        emit Listed(target, on);
    }

    /// @notice The guardian takes the operator's rights away at once (a new operator needs the timelock).
    function revokeOperator() external {
        if (msg.sender != guardian) revert NotGuardian();
        operator = address(0);
        emit OperatorSet(address(0));
    }

    // ---------------------------------------------------------------- internals

    function _isVault(address a) internal view returns (bool) {
        for (uint256 i; i < factories.length; ++i) {
            if (IGuardFactory(factories[i]).isVault(a)) return true;
        }
        return false;
    }

    function _checkVaultCall(address vault, bytes calldata data) internal {
        if (data.length < 36) revert NotAllowed();
        bytes4 sel = bytes4(data[:4]);
        uint256 id = abi.decode(data[4:36], (uint256));
        PositionLimits storage l = limits[vault][id];
        if (sel == POKE) {
            (, uint32 at) = IPokeView(vault).pokes(id);
            if (at != 0 && block.timestamp <= uint256(at) + POKE_MAX_AGE) revert TooSoon();
        } else if (sel == COMPOUND) {
            (,, uint256 amountIn) = abi.decode(data[4:100], (uint256, bool, uint256));
            if (block.timestamp < uint256(l.lastCompound) + COMPOUND_COOLDOWN) revert TooSoon();
            l.lastCompound = uint32(block.timestamp);
            if (amountIn > 0) _countSwap(l);
        } else if (sel == REBALANCE) {
            uint256 amountIn = abi.decode(data[132:164], (uint256));
            if (amountIn > 0) _countSwap(l);
        } else {
            revert NotAllowed();
        }
    }

    function _countSwap(PositionLimits storage l) internal {
        if (block.timestamp >= uint256(l.swapWindowStart) + 1 days) {
            l.swapWindowStart = uint32(block.timestamp);
            l.swaps = 0;
        }
        if (l.swaps >= SWAPS_PER_DAY) revert TooManySwaps();
        ++l.swaps;
    }

    function _passOnRefunds() internal {
        uint256 e = address(this).balance;
        if (e > 0) {
            (bool ok,) = operator.call{value: e}("");
            ok; // an operator that refuses ETH leaves it here for the next call
        }
        uint256 w = IERC20(weth).balanceOf(address(this));
        if (w > 0) IERC20(weth).safeTransfer(operator, w);
    }
}
