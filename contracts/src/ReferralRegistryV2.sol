// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IFeeDiscount} from "./interfaces/ITidewell.sol";

interface IVaultLookupV2 {
    function vaultOf(address user, uint8 kind) external view returns (address);
}

/// The first referral registry (ReferralRegistry), whose links and invite codes this one takes over.
interface IPreviousRegistry {
    function referrerOf(address user) external view returns (address);
    function joinedAt(address user) external view returns (uint64);
    function ownerOfCode(bytes8 code) external view returns (address);
    function codeOf(address user) external view returns (bytes8);
}

/// @title ReferralRegistryV2
/// @notice Remembers who invited whom, with the same rules as the first registry: a new user links to the wallet that
///         invited them once, before their first vault, and that link never changes. Invited users pay 10% less
///         protocol fee for their first three months; the inviter's reward is paid by the RevenueRouter.
///         What changed: "new user" now means no vault in ANY Tidewell factory (the first registry only looked at the
///         first factory, so existing users of later factories could still link a second wallet of their own).
///         Links and invite codes of the first registry carry over: every link made there before the switch to this
///         registry (`cutoff`) counts here, and its codes stay taken. Links made there after the switch are ignored.
/// @dev The owner (the 48-hour timelock) can only add a new factory version (kept in step with
///      RevenueRouter.setFactory) and set the switch moment once. It can never change or remove a link or a code.
contract ReferralRegistryV2 is IFeeDiscount, Ownable2Step {
    uint256 public constant FRIEND_DISCOUNT_BPS = 1000; // 10% off the protocol fee
    uint256 public constant FRIEND_PERIOD = 90 days;
    uint256 public constant MAX_FACTORIES = 10;

    /// The first registry (zero: none).
    IPreviousRegistry public immutable previous;
    /// Links made in the first registry up to and including this moment count here. Set once, when the factories
    /// switch to this registry; until then every link there counts.
    uint64 public cutoff = type(uint64).max;
    bool public cutoffSet;

    /// Every Tidewell factory whose vaults make a wallet an existing user.
    address[] public factories;

    mapping(address user => address) internal _referrerOf;
    mapping(address user => uint64) internal _joinedAt;
    mapping(bytes8 code => address) internal _ownerOfCode;
    mapping(address user => bytes8) internal _codeOf;

    event Referred(address indexed user, address indexed referrer);
    event CodeRegistered(address indexed user, bytes8 code);
    event FactoryAdded(address factory);
    event CutoffSet(uint64 cutoff);

    error AlreadyLinked();
    error InvalidReferrer();
    error NotNewUser();
    error BadCode();
    error CodeTaken();
    error HasCode();
    error UnknownCode();
    error NotFactory();
    error ZeroAddress();
    error TooMany();
    error AlreadySet();

    constructor(address owner_, address[] memory factories_, address previous_) Ownable(owner_) {
        previous = IPreviousRegistry(previous_);
        for (uint256 i; i < factories_.length; ++i) {
            _addFactory(factories_[i]);
        }
    }

    // ---------------------------------------------------------------- views

    /// @notice The wallet that invited `user`: a link made here, or one made in the first registry before the switch.
    function referrerOf(address user) public view returns (address) {
        address r = _referrerOf[user];
        if (r != address(0)) return r;
        if (address(previous) == address(0)) return address(0);
        r = previous.referrerOf(user);
        if (r == address(0) || previous.joinedAt(user) > cutoff) return address(0);
        return r;
    }

    function joinedAt(address user) public view returns (uint64) {
        if (_referrerOf[user] != address(0)) return _joinedAt[user];
        if (referrerOf(user) == address(0)) return 0;
        return previous.joinedAt(user);
    }

    function ownerOfCode(bytes8 code) public view returns (address) {
        address o = _ownerOfCode[code];
        if (o != address(0) || address(previous) == address(0)) return o;
        return previous.ownerOfCode(code);
    }

    function codeOf(address user) public view returns (bytes8) {
        bytes8 c = _codeOf[user];
        if (c != bytes8(0) || address(previous) == address(0)) return c;
        return previous.codeOf(user);
    }

    function factoryCount() external view returns (uint256) {
        return factories.length;
    }

    /// @notice True when `user` has a vault in any Tidewell factory.
    function isUser(address user) public view returns (bool) {
        for (uint256 i; i < factories.length; ++i) {
            IVaultLookupV2 f = IVaultLookupV2(factories[i]);
            if (f.vaultOf(user, 0) != address(0) || f.vaultOf(user, 1) != address(0)) return true;
        }
        return false;
    }

    /// @notice The invited user's discount on the protocol fee, in basis points.
    function discountBps(address user) external view returns (uint256) {
        if (referrerOf(user) == address(0)) return 0;
        return block.timestamp < uint256(joinedAt(user)) + FRIEND_PERIOD ? FRIEND_DISCOUNT_BPS : 0;
    }

    // ---------------------------------------------------------------- codes and links

    /// @notice Registers the caller's invite code. One per wallet (a code from the first registry counts), permanent.
    ///         Allowed characters: a-z and 2-9.
    function registerCode(bytes8 code) external {
        if (codeOf(msg.sender) != bytes8(0)) revert HasCode();
        for (uint256 i; i < 8; ++i) {
            bytes1 ch = code[i];
            if (!((ch >= 0x61 && ch <= 0x7a) || (ch >= 0x32 && ch <= 0x39))) revert BadCode();
        }
        if (ownerOfCode(code) != address(0)) revert CodeTaken();
        _ownerOfCode[code] = msg.sender;
        _codeOf[msg.sender] = code;
        emit CodeRegistered(msg.sender, code);
    }

    /// @notice Links the caller to the owner of an invite code. Only possible before the caller's first vault.
    function setReferrerByCode(bytes8 code) external {
        _link(msg.sender, _ownerOf(code));
    }

    /// @notice A factory links a new user's code in the same transaction as their first position. Same rules.
    function setReferrerByCodeFor(address user, bytes8 code) external {
        if (!_isFactory(msg.sender)) revert NotFactory();
        _link(user, _ownerOf(code));
    }

    /// @notice Links the caller to the wallet that invited them. Only possible before the caller's first vault.
    function setReferrer(address referrer) external {
        _link(msg.sender, referrer);
    }

    function _ownerOf(bytes8 code) internal view returns (address referrer) {
        referrer = ownerOfCode(code);
        if (referrer == address(0)) revert UnknownCode();
    }

    function _link(address user, address referrer) internal {
        if (referrerOf(user) != address(0)) revert AlreadyLinked();
        if (referrer == address(0) || referrer == user || referrerOf(referrer) == user) revert InvalidReferrer();
        if (isUser(user)) revert NotNewUser();
        _referrerOf[user] = referrer;
        _joinedAt[user] = uint64(block.timestamp);
        emit Referred(user, referrer);
    }

    // ---------------------------------------------------------------- owner (timelocked)

    /// @notice Adds a new Tidewell factory version (also add it to the RevenueRouter). Factories are never removed.
    function addFactory(address factory_) external onlyOwner {
        _addFactory(factory_);
    }

    /// @notice Marks now as the moment the factories switch to this registry (called in the same timelock batch as
    ///         the switch): later links in the first registry do not count here. Once only.
    function setCutoff() external onlyOwner {
        if (cutoffSet) revert AlreadySet();
        cutoffSet = true;
        cutoff = uint64(block.timestamp);
        emit CutoffSet(cutoff);
    }

    function _addFactory(address f) internal {
        if (f == address(0)) revert ZeroAddress();
        if (_isFactory(f)) return;
        if (factories.length >= MAX_FACTORIES) revert TooMany();
        factories.push(f);
        emit FactoryAdded(f);
    }

    function _isFactory(address f) internal view returns (bool) {
        for (uint256 i; i < factories.length; ++i) {
            if (factories[i] == f) return true;
        }
        return false;
    }
}
