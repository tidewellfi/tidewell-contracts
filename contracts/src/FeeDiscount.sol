// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IFeeDiscount} from "./interfaces/ITidewell.sol";

interface IStakingDiscount {
    function stakingDiscountBps(address user) external view returns (uint256);
}

/// @title FeeDiscount
/// @notice The discount source of the factories: the staking discount of The Well plus the friend discount of the
///         referral registry, capped at 50% (the vaults cap it again). The Well's own discountBps adds the friend
///         discount of the first referral registry, which is fixed in it; this contract uses the current registry
///         instead, so the "new users only" rule of ReferralRegistryV2 also holds for the discount.
/// @dev No owner and no settings. A new registry or staking contract means a new FeeDiscount, set in the factories
///      through the timelock.
contract FeeDiscount is IFeeDiscount {
    uint256 public constant MAX_DISCOUNT_BPS = 5000;

    IStakingDiscount public immutable well;
    IFeeDiscount public immutable referrals;

    error ZeroAddress();

    constructor(address well_, address referrals_) {
        if (well_ == address(0) || referrals_ == address(0)) revert ZeroAddress();
        well = IStakingDiscount(well_);
        referrals = IFeeDiscount(referrals_);
    }

    /// @inheritdoc IFeeDiscount
    function discountBps(address user) external view returns (uint256 d) {
        d = well.stakingDiscountBps(user) + referrals.discountBps(user);
        if (d > MAX_DISCOUNT_BPS) d = MAX_DISCOUNT_BPS;
    }
}
